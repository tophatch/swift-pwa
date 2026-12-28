// swift-pwa bridge runtime, injected at document start.
//
// Exposes globalThis.__SWIFT_PWA__ with:
//   .invoke(cmd, args)             -> Promise<result>
//   .subscribe(cmd, args, onChunk) -> () => void  (unsubscribe)
//   .session(cmd, openArgs, {onChunk,onError,onEnd})
//                                  -> { push(frame), close() }  (duplex session)
//   .on(channel, cb)               -> () => void  (server-push subscribe)
//   .emit(channel, payload)        -> Promise<void>  (publish to a channel)
//
// Wire envelope (matches Sources/SwiftPWACore/Bridge/Invocation.swift).
// Every frame carries `ep`, the epoch of the document that owns it:
//   in : {v:1, ep, kind:"hello", id:0}   (this document is taking over the window)
//      | {v:1, ep, kind:"invoke"|"subscribe"|"unsubscribe", id, cmd?, payload?}
//      | {v:1, ep, kind:"push", id, payload}   (client frame into an open session)
//   out: {v:1, ep, kind:"reply", id, ok?, err?}
//      | {v:1, ep, kind:"event", id, chunk}
//      | {v:1, ep, kind:"end",   id}
(function () {
    if (globalThis.__SWIFT_PWA__) return;

    const VERSION = 1;
    let nextId = 1;
    const invokes = new Map();      // id -> {resolve, reject}
    const subscribes = new Map();   // id -> {onChunk, onError, onEnd}

    // Per-document epoch. This file is injected at document *start*, so a fresh
    // document mints a fresh one — which is the only signal the native side
    // needs to notice that a window navigated, and it arrives identically on
    // all five backends without any of them observing navigation themselves.
    //
    // It does two jobs. The `hello` frame below hands it over before the page's
    // own scripts run, and the runtime tears down everything the previous
    // document subscribed. And every frame carries it in both directions, so a
    // native stream that outlives its document can never bind to a live
    // subscription: correlation ids restart at 1 in each document, so without
    // this a leaked stream's frames resolve against whatever the *new* document
    // has since put in that slot — reproducibly, not as a race.
    //
    // Only the top frame takes part. This script is injected into subframes
    // too, and a subframe minting its own epoch would announce itself as the
    // window's new document and tear the *parent's* subscriptions down. A
    // subframe therefore sends unstamped frames, which the runtime accepts
    // as-is — the same (id-colliding, main-frame-delivered) behaviour subframes
    // have always had here; fixing that needs per-frame delivery, which is a
    // different change.
    const IS_TOP = (function () {
        try { return window.top === window; } catch (e) { return false; }
    })();
    const EPOCH = IS_TOP ? mintEpoch() : null;

    function mintEpoch() {
        const c = globalThis.crypto;
        if (c && typeof c.randomUUID === "function") return c.randomUUID();
        if (c && typeof c.getRandomValues === "function") {
            return Array.from(c.getRandomValues(new Uint8Array(16)), (b) =>
                b.toString(16).padStart(2, "0")).join("");
        }
        return Date.now().toString(36) + "-" + Math.random().toString(36).slice(2);
    }

    function post(frame) {
        if (EPOCH) frame.ep = EPOCH;
        // Four native message channels, picked by what the platform
        // exposes:
        //   - WKWebView (macOS/iOS):
        //     window.webkit.messageHandlers.__SwiftPWA__post.postMessage(json)
        //   - WebKitGTK (Linux):
        //     window.webkit.messageHandlers.__SwiftPWA__post.postMessage(json)
        //     (registered via webkit_user_content_manager_register_script_message_handler)
        //   - WebView2 (Windows):
        //     window.chrome.webview.postMessage(json)
        //     (the inbound side of WebView2's host<->web message channel)
        //   - android.webkit.WebView (Android):
        //     window.__SwiftPWA__post.postMessage(json)
        //     (an `@JavascriptInterface`-annotated object the Kotlin
        //     SwiftPWABridge registers via addJavascriptInterface).
        const json = JSON.stringify(frame);
        const mh = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.__SwiftPWA__post;
        if (mh) { mh.postMessage(json); return; }
        if (window.chrome && window.chrome.webview && typeof window.chrome.webview.postMessage === "function") {
            window.chrome.webview.postMessage(json);
            return;
        }
        if (window.__SwiftPWA__post && typeof window.__SwiftPWA__post.postMessage === "function") {
            window.__SwiftPWA__post.postMessage(json);
            return;
        }
        throw new Error("swift-pwa bridge: native message handler unavailable");
    }

    function deliver(jsonText) {
        let frame;
        try { frame = JSON.parse(jsonText); }
        catch (e) { console.error("swift-pwa bridge: malformed frame", e, jsonText); return; }
        if (frame.v !== VERSION) {
            console.error("swift-pwa bridge: unsupported version", frame.v);
            return;
        }
        // A frame the native side stamped with a previous document's epoch: a
        // stream that outlived the document that opened it. Its correlation id
        // means nothing here, so resolving it would fire *this* document's
        // handler for whatever now holds that id.
        if (frame.ep && frame.ep !== EPOCH) return;
        const id = frame.id;
        switch (frame.kind) {
            case "reply": {
                const inv = invokes.get(id);
                if (!inv) {
                    // May be a one-shot subscribe reply: forward error if present.
                    const sub = subscribes.get(id);
                    if (sub && frame.err) { sub.onError(frame.err); subscribes.delete(id); }
                    return;
                }
                invokes.delete(id);
                if (frame.err) inv.reject(Object.assign(new Error(frame.err.message), frame.err));
                else inv.resolve(frame.ok);
                return;
            }
            case "event": {
                const sub = subscribes.get(id);
                if (sub) sub.onChunk(frame.chunk);
                return;
            }
            case "end": {
                const sub = subscribes.get(id);
                if (sub) { sub.onEnd(); subscribes.delete(id); }
                return;
            }
            default:
                console.warn("swift-pwa bridge: unknown frame kind", frame.kind);
        }
    }

    function invoke(cmd, args) {
        const id = nextId++;
        return new Promise((resolve, reject) => {
            invokes.set(id, { resolve, reject });
            try {
                post({ v: VERSION, kind: "invoke", id, cmd, payload: args === undefined ? null : args });
            } catch (e) {
                invokes.delete(id);
                reject(e);
            }
        });
    }

    function subscribe(cmd, args, onChunk, onError, onEnd) {
        const id = nextId++;
        subscribes.set(id, {
            onChunk: onChunk || (() => {}),
            onError: onError || ((e) => console.error("swift-pwa subscribe error:", e)),
            onEnd: onEnd || (() => {}),
        });
        try {
            post({ v: VERSION, kind: "subscribe", id, cmd, payload: args === undefined ? null : args });
        } catch (e) {
            subscribes.delete(id);
            throw e;
        }
        return function unsubscribe() {
            if (!subscribes.has(id)) return;
            subscribes.delete(id);
            try { post({ v: VERSION, kind: "unsubscribe", id }); } catch (_) {}
        };
    }

    // Duplex session: open a `subscribe`, then push client frames *into* it
    // while receiving downstream events on the same correlated channel. The
    // server side is a `registerSession` command. Returns { push, close }:
    //   push(frame)  posts a `push` frame into the open session (fire-and-forget;
    //                a no-op once the session has ended or been closed).
    //   close()      ends the session (posts `unsubscribe`).
    function session(cmd, openArgs, handlers) {
        handlers = handlers || {};
        const id = nextId++;
        subscribes.set(id, {
            onChunk: handlers.onChunk || (() => {}),
            onError: handlers.onError || ((e) => console.error("swift-pwa session error:", e)),
            onEnd: handlers.onEnd || (() => {}),
        });
        try {
            post({ v: VERSION, kind: "subscribe", id, cmd, payload: openArgs === undefined ? null : openArgs });
        } catch (e) {
            subscribes.delete(id);
            throw e;
        }
        return {
            push(frame) {
                if (!subscribes.has(id)) return;   // ended or closed
                post({ v: VERSION, kind: "push", id, payload: frame === undefined ? null : frame });
            },
            close() {
                if (!subscribes.has(id)) return;
                subscribes.delete(id);
                try { post({ v: VERSION, kind: "unsubscribe", id }); } catch (_) {}
            },
        };
    }

    // Server-push sugar over the `events.*` command set (EventsPlugin).
    //
    //   on(channel, cb)      -> () => void  (off)   subscribe to a channel;
    //                                               `cb` gets each payload.
    //   emit(channel, payload[, {retain}])          publish to a channel; fans
    //                                               out to every subscriber in
    //                                               every window.
    //
    // A named event bus lives on the Swift `AppContext`, so Swift can push
    // (`ctx.emit(channel, payload)`) without the client having asked, and a
    // retained channel replays its latest value to late subscribers.
    function on(channel, cb, onError) {
        return subscribe(
            "events.subscribe",
            { channel },
            (payload) => { if (cb) cb(payload); },
            onError,
            undefined,
        );
    }

    function emit(channel, payload, opts) {
        return invoke("events.emit", {
            channel,
            payload: payload === undefined ? null : payload,
            retain: !!(opts && opts.retain),
        });
    }

    // WebView2's host-to-web channel surfaces native frames as
    // `message` events on `window.chrome.webview` rather than
    // `evaluateJavaScript("...__deliver(json)")` calls. Subscribe so
    // PostWebMessageAsString-delivered frames flow through `deliver`
    // the same way the WK / WebKitGTK paths do.
    if (window.chrome && window.chrome.webview && typeof window.chrome.webview.addEventListener === "function") {
        window.chrome.webview.addEventListener("message", (event) => {
            if (typeof event.data === "string") {
                deliver(event.data);
            }
        });
    }

    // --- Bar regions and corner radii (#359) --------------------------------
    //
    // Where the page's own bars can sit clear of system UI, as custom
    // properties on the root. Per edge: the bar's offset from that edge, its
    // insets at either end along it (`-left`/`-right` for the top and bottom
    // bars, `-top`/`-bottom` for the side ones), and the system's bar extent
    // there (`-height`, or `-width` for a side bar).
    // `env(safe-area-inset-*)` is one band per edge; when system UI covers
    // only part of an edge (the iPhone Duo's rail, with the status cluster in
    // one corner) a bar can sit beside it, inside the band. The backend that
    // knows that region sends it through `__setGeometry`; everywhere else
    // the offset and insets hold the matching `env()` token and the extent is
    // 0px, so a page reads one set of names on every platform and the engine
    // keeps the fallback current itself. A page centres a thinner bar in the
    // region with `max(0px, (extent - bar) / 2)`, which is nothing where the
    // extent is 0px.
    //
    // Beside them, the radius of the screen or window corner that rounds each
    // of the page's corners, so a bar in a corner can follow it; 0px where
    // the corner is square or the backend can't tell.
    //
    // An adopted sheet rather than an inline style on <html>: the page owns
    // that attribute, and a page that sets its root's `style` would wipe the
    // properties with it.

    // Per edge: the names of its start inset, end inset and extent.
    const BAR_EDGES = {
        top: ["left", "right", "height"],
        bottom: ["left", "right", "height"],
        left: ["top", "bottom", "width"],
        right: ["top", "bottom", "width"],
    };
    // Per corner: its name in the custom properties.
    const CORNERS = { topLeft: "top-left", topRight: "top-right", bottomRight: "bottom-right", bottomLeft: "bottom-left" };
    let barSheet = null;
    if (IS_TOP && typeof CSSStyleSheet === "function" && "adoptedStyleSheets" in document) {
        barSheet = new CSSStyleSheet();
        barSheet.replaceSync(geometryCSS(null, null));
        document.adoptedStyleSheets = [...document.adoptedStyleSheets, barSheet];
    }

    function geometryCSS(regions, corners) {
        const rules = [];
        for (const [edge, [start, end, extent]] of Object.entries(BAR_EDGES)) {
            const region = regions && regions[edge];
            const inset = (key, side) => region ? region[key] + "px" : "env(safe-area-inset-" + side + ")";
            const prefix = "--swiftpwa-bar-" + edge + "-";
            rules.push(prefix + "offset:" + inset("offset", edge));
            rules.push(prefix + start + ":" + inset("start", start));
            rules.push(prefix + end + ":" + inset("end", end));
            rules.push(prefix + extent + ":" + (region ? region.extent + "px" : "0px"));
            // The split bar: two halves either side of a cutout in the middle
            // of the edge, at the edge itself. With no such cutout it is the
            // whole bar above, cut by a zero-width gap at the middle.
            const split = region && region.split;
            rules.push(prefix + "split-offset:" + (split ? split.offset + "px" : inset("offset", edge)));
            rules.push(prefix + "split-" + extent + ":" + (split ? split.extent : region ? region.extent : 0) + "px");
            rules.push(prefix + "gap-" + start + ":" + (split ? split.gapStart + "px" : "50%"));
            rules.push(prefix + "gap-" + end + ":" + (split ? split.gapEnd + "px" : "50%"));
        }
        for (const [key, name] of Object.entries(CORNERS)) {
            rules.push("--swiftpwa-corner-" + name + "-radius:" + ((corners && corners[key]) || 0) + "px");
        }
        return ":root{" + rules.join(";") + "}";
    }

    // What a backend knows of the window's shape, all in CSS px, any part
    // null where it doesn't know it; or null for nothing at all:
    //   bars     `{top, bottom, left, right}`, each `{offset, start, end, extent}`
    //            and optionally `split: {offset, extent, gapStart, gapEnd}`
    //   cutouts  the display cutouts, for a backend with no bar regions of its
    //            own (`barRegionsFromCutouts`)
    //   corners  `{topLeft, topRight, bottomRight, bottomLeft}`: the radius of
    //            the screen or window corner that rounds each corner of the page
    // Unknown bars keep the `env()` defaults; unknown corners are 0px.
    function setGeometry(geometry) {
        if (!barSheet) return;
        const g = geometry || {};
        const regions = g.bars || (g.cutouts ? barRegionsFromCutouts(g.cutouts) : null);
        barSheet.replaceSync(geometryCSS(regions, g.corners || null));
        // A page that assigns `document.adoptedStyleSheets` outright drops
        // this sheet with it; the next update puts it back.
        if (!document.adoptedStyleSheets.includes(barSheet)) {
            document.adoptedStyleSheets = [...document.adoptedStyleSheets, barSheet];
        }
    }

    // The display cutouts the page draws under, from a backend that knows them
    // but has no bar regions of its own (Android, while immersive), turned
    // into bar regions. `c` is `{width, height, top, bottom, left, right}` in
    // CSS px, each side the bounding box of that edge's cutout as
    // `[x0, y0, x1, y1]` or null.
    //
    // Per edge, a cutout in the outer quarter of the edge leaves the bar
    // beside it, along the rest of the edge and centred on the cutout's line,
    // as UIKit places a bar beside the iPhone Duo's status cluster. One
    // further in leaves too little either side for a whole bar, so the whole
    // bar goes below it, and the split bar stays at the edge with the cutout
    // as its gap. The bounding boxes already carry the platform's own
    // clearance around the hole, so nothing is added to them.
    const CUTOUT_CORNER = 64;   // a cutout this close to a neighbouring edge is in that bar's way too
    function barRegionsFromCutouts(c) {
        const W = c.width, H = c.height;
        // Per edge: the cutout's span along the edge, its depth from the edge,
        // the edge's length, and how far it sits from each neighbouring edge.
        const measure = {
            top: (r) => ({ a0: r[0], a1: r[2], depth: r[3], length: W, near: { left: r[0], right: W - r[2] } }),
            bottom: (r) => ({ a0: r[0], a1: r[2], depth: H - r[1], length: W, near: { left: r[0], right: W - r[2] } }),
            left: (r) => ({ a0: r[1], a1: r[3], depth: r[2], length: H, near: { top: r[1], bottom: H - r[3] } }),
            right: (r) => ({ a0: r[1], a1: r[3], depth: W - r[0], length: H, near: { top: r[1], bottom: H - r[3] } }),
        };
        // Which end of a neighbouring edge's bar an edge's cutout sits at.
        const endOf = { top: "start", left: "start", bottom: "end", right: "end" };
        const regions = {};
        for (const edge of Object.keys(BAR_EDGES)) regions[edge] = { offset: 0, start: 0, end: 0, extent: 0 };
        for (const edge of Object.keys(BAR_EDGES)) {
            if (!c[edge]) continue;
            const m = measure[edge](c[edge]);
            const region = regions[edge];
            if (m.a1 <= m.length / 4) {
                region.start = m.a1;
                region.extent = m.depth;
            } else if (m.a0 >= m.length * 3 / 4) {
                region.end = m.length - m.a0;
                region.extent = m.depth;
            } else {
                // Below it for a bar that has to be whole, and split around it,
                // at the edge, for a page that can lay its bar out in two.
                region.offset = m.depth;
                region.split = { offset: 0, extent: m.depth, gapStart: m.a0, gapEnd: m.length - m.a1 };
            }
            for (const [neighbour, distance] of Object.entries(m.near)) {
                if (distance >= CUTOUT_CORNER) continue;
                const side = endOf[edge];
                regions[neighbour][side] = Math.max(regions[neighbour][side], m.depth);
            }
        }
        return regions;
    }

    Object.defineProperty(globalThis, "__SWIFT_PWA__", {
        value: Object.freeze({
            invoke,
            subscribe,
            session,
            on,
            emit,
            __deliver: deliver,    // called by the native side via evaluateJavaScript (WK / WebKitGTK)
            __setGeometry: setGeometry,    // called by a backend that knows the bar regions, cutouts or corners
            __version: VERSION,
        }),
        writable: false,
        configurable: false,
        enumerable: false,
    });

    // --- Selection gestures the page can see --------------------------------
    //
    // `selection.subscribe` reports when a text-selection gesture begins and
    // ends. Where the platform hides the finger from the page — iOS and
    // Android take a touch for selection and send no touchend — the backend
    // reports it from native code and ignores these reports for touch. A
    // mouse press, and a touch or pen press on the desktop engines, stays
    // visible as pointerdown / pointerup, so it is reported from here, into
    // the same per-window native stream: a page gets one source whatever the
    // input, and no platform branch.
    if (IS_TOP) {
        let pressed = null;   // pointerType of the press in progress
        let began = false;
        // A selection that changes with no press the page can see: on
        // WebView2 a selection handle takes the finger before the page does.
        // The backend decides whether a finger is really down; reported at
        // most every 250 ms, since a drag changes the selection on every move.
        let unseenAt = 0;
        const report = (phase, pointerType) => {
            invoke("__selection.pointerGesture", { phase, pointerType }).catch((e) => {
                console.warn("swift-pwa: couldn't report a selection gesture:", e);
            });
        };
        document.addEventListener("pointerdown", (event) => {
            if (!event.isPrimary || (event.pointerType === "mouse" && event.button !== 0)) return;
            pressed = event.pointerType;
            began = false;
        }, { capture: true, passive: true });
        // Began when the press first makes a selection — a tap or click that
        // only places the caret, or clears a selection, isn't a selection
        // gesture.
        document.addEventListener("selectionchange", () => {
            if (!pressed) {
                const selection = document.getSelection();
                const now = performance.now();
                if (selection && !selection.isCollapsed && now - unseenAt > 250) {
                    unseenAt = now;
                    report("began", "none");
                }
                return;
            }
            if (began) return;
            const selection = document.getSelection();
            if (!selection || selection.isCollapsed) return;
            began = true;
            report("began", pressed);
        });
        const release = (event) => {
            if (!event.isPrimary || event.pointerType !== pressed) return;
            const pointerType = pressed;
            pressed = null;
            if (!began) return;
            began = false;
            report("ended", pointerType);
        };
        document.addEventListener("pointerup", release, { capture: true, passive: true });
        document.addEventListener("pointercancel", release, { capture: true, passive: true });
    }

    // --- navigator.audioSession polyfill ---------------------------------
    //
    // The W3C Audio Session API decides what this app's audio *means* against
    // everything else on the device: whether it ducks the user's music or mixes
    // with it, whether it keeps playing in the background, and on iOS whether
    // the page keeps running at all once it isn't in front.
    //
    // Apple's WebKit ships it. Measured on all five engines, nothing else does
    // — not Android's WebView, not WebKitGTK 4.1 or 6.0, not WebView2. Rather
    // than add a swift-pwa-shaped API beside the standard one (which would make
    // every app carry a branch, and the branch would break on the platform its
    // author can't test), fill the standard one where it's missing.
    //
    // Deliberately *not* installed when the engine has its own: a real
    // implementation always wins, and this never wraps it.
    if (IS_TOP && !("audioSession" in navigator)) {
        // The web API is a property assignment, which can't await. So assign
        // optimistically, send, and reconcile from the reply: `type` reads back
        // what the page last asked for until the platform answers, then reads
        // what the platform actually did — which differ when an OS coerces or
        // refuses a type.
        let requested = "auto";
        // The platform's answer for the *latest* request, or null while one is
        // in flight — so `type` reads back optimistically until the platform
        // has spoken, then reads what it actually did.
        let reported = "auto";
        let state = "inactive";
        let inFlight = null;

        const apply = (value) => {
            requested = value;
            reported = null;
            const call = invoke("__audio.session.set", { type: value })
                .then((status) => {
                    if (inFlight !== call) return;   // superseded by a later assignment
                    reported = status.type;
                    state = status.state;
                })
                .catch((e) => {
                    // A backend without an implementation must not look like a
                    // page that never set a type: say so once, loudly, rather
                    // than leaving `type` reading back a value nothing honoured.
                    console.warn(
                        "swift-pwa: navigator.audioSession.type = '" + value +
                        "' was not applied by this platform:", e && e.message ? e.message : e
                    );
                });
            inFlight = call;
        };

        // WebIDL enum semantics, checked against WebKit's real implementation
        // rather than assumed: an unrecognised value is **ignored** — no throw,
        // no change — and a non-string is stringified first and then ignored if
        // it isn't a member. Measured on macOS: assigning "nonsense", 42 or
        // null after "playback" leaves `type` reading "playback" every time.
        // Getting this wrong is the exact divergence this polyfill exists to
        // prevent, so it is validated here rather than round-tripped.
        const TYPES = new Set([
            "auto", "playback", "ambient",
            "transient", "transient-solo", "play-and-record",
        ]);

        const audioSession = {
            get type() { return reported === null ? requested : reported; },
            set type(value) {
                const name = String(value);
                if (!TYPES.has(name)) return;
                apply(name);
            },
            get state() { return state; },
        };

        // On the prototype, where the real one lives, so a page that reflects
        // over `Navigator.prototype` sees the same shape it would on Apple.
        const target = (typeof Navigator === "function" && Navigator.prototype) || navigator;
        Object.defineProperty(target, "audioSession", {
            get() { return audioSession; },
            configurable: true,   // configurable: a real implementation arriving in a
            enumerable: true,     // future engine update should be able to replace this.
        });
    }

    // --- navigator.vibrate fill ------------------------------------------
    //
    // The W3C Vibration API. Chromium ships it, so Android and Windows have it;
    // WebKit doesn't, so an iPhone app has no haptics and an unguarded
    // `navigator.vibrate(10)` throws on Apple and Linux.
    //
    // The return values follow Chromium, so a page behaves the same on both:
    // false when the page is hidden or the user hasn't touched it yet, true
    // otherwise — including on a device with nothing to vibrate.
    if (IS_TOP && !("vibrate" in navigator)) {
        let mayBePlaying = false;
        let warnedAboutActivation = false;

        // One at a time: the host runs invokes concurrently, so a stop sent
        // right behind a start could be handled first and leave it running.
        let last = Promise.resolve();
        const send = (pattern) => {
            mayBePlaying = pattern.length > 0;
            last = last.then(() => invoke("__haptics.vibrate", { pattern })).catch((e) => {
                console.warn("swift-pwa: navigator.vibrate failed:", e && e.message ? e.message : e);
            });
        };

        const vibrate = function vibrate(pattern) {
            if (arguments.length === 0) {
                throw new TypeError("navigator.vibrate needs a pattern: milliseconds, or an array of them");
            }
            // WebIDL: a sequence if it's iterable, otherwise one number. `>>> 0`
            // is the unsigned long conversion.
            const isList = typeof pattern === "object" && pattern !== null && Symbol.iterator in pattern;
            const entries = Array.from(isList ? pattern : [pattern], (value) => value >>> 0);

            if (document.visibilityState !== "visible") return false;
            const activation = navigator.userActivation;
            if (activation && !activation.hasBeenActive) {
                if (!warnedAboutActivation) {
                    warnedAboutActivation = true;
                    console.warn(
                        "swift-pwa: navigator.vibrate did nothing because the user hasn't " +
                        "touched this page yet. Every platform waits for that."
                    );
                }
                return false;
            }
            send(entries);
            return true;
        };

        // The spec stops a pattern when the page is hidden.
        document.addEventListener("visibilitychange", () => {
            if (mayBePlaying && document.visibilityState !== "visible") send([]);
        });

        const target = (typeof Navigator === "function" && Navigator.prototype) || navigator;
        Object.defineProperty(target, "vibrate", {
            value: vibrate,
            configurable: true,
            enumerable: true,
            writable: true,
        });
    }

    // --- audio policy diagnostic -----------------------------------------
    //
    // The trap: a page that plays audio without ever setting
    // `navigator.audioSession.type` works perfectly on the developer's machine
    // and goes silent the moment the app is backgrounded on iOS. Nothing
    // reports it — no console error, no rejected promise — and an adopter who
    // doesn't own an iPhone cannot discover it at all, which is exactly the
    // class of gap this project exists to close.
    //
    // It fires only when audio is *actually* sounding and the type is still
    // the default. That pairing is what keeps it from crying wolf: a page with
    // an unused `<audio>` element never sees it, nor does one that has already
    // declared its policy, nor an `OfflineAudioContext` rendering silently.
    if (IS_TOP) {
        let audioPolicyReported = false;
        // A page may reasonably set the type in the same handler that starts
        // the sound, in either order; without this the warning is a race.
        const AUDIO_POLICY_GRACE_MS = 1000;

        const reportAudioPolicy = () => {
            if (audioPolicyReported) return;
            audioPolicyReported = true;
            setTimeout(() => {
                let type;
                try {
                    type = navigator.audioSession && navigator.audioSession.type;
                } catch (e) {
                    return;
                }
                if (type !== "auto") return;
                console.warn(
                    "swift-pwa: this page is playing audio with navigator.audioSession.type " +
                    "still 'auto'. On iOS that audio stops when the app goes to the " +
                    "background; on Android 'auto' requests no audio focus, so the user's " +
                    "own music keeps playing over it. Set the type to what the audio is " +
                    "for — 'playback' for something the user chose to listen to, 'ambient' " +
                    "for game or UI sound that should mix, 'transient' to duck others. " +
                    "See docs/javascript-api.md, 'audioSession'."
                );
            }, AUDIO_POLICY_GRACE_MS);
        };

        // Media elements need no patching: `play` doesn't bubble, but a
        // capturing listener on the document still sees it on every element.
        document.addEventListener("play", reportAudioPolicy, true);

        // Web Audio has no equivalent hook — nothing fires when a context
        // starts — so the constructor is subclassed. Subclassing rather than
        // wrapping keeps `instanceof`, the prototype chain and a page's own
        // `extends AudioContext` all working; the only added behaviour is the
        // check. Keyed on the context actually *running*, since a suspended
        // one makes no sound, and `OfflineAudioContext` is deliberately not
        // touched — rendering to a buffer isn't playback.
        for (const name of ["AudioContext", "webkitAudioContext"]) {
            const Original = globalThis[name];
            if (typeof Original !== "function") continue;
            const Observed = class extends Original {
                constructor(...args) {
                    super(...args);
                    const check = () => {
                        if (this.state === "running") reportAudioPolicy();
                    };
                    check();
                    this.addEventListener("statechange", check);
                }
            };
            Object.defineProperty(Observed, "name", { value: name });
            globalThis[name] = Observed;
        }
    }

    // --- navigator.mediaSession polyfill ---------------------------------
    //
    // Everything the OS shows for the audio you're playing: the lock-screen
    // entry, the media notification, what the headset button does.
    //
    // Four of the five engines already route this to the OS — verified by
    // driving the real control, not by checking for the property: a hardware
    // media key on macOS and Windows, the lock screen on iOS, an MPRIS Pause
    // over D-Bus on both GTK backends. Android's WebView doesn't expose the API
    // at all, so an Android app playing audio is invisible to the system.
    if (IS_TOP && !("mediaSession" in navigator)) {
        // MediaMetadata is missing wherever mediaSession is, so the constructor
        // a page calls has to exist too.
        if (typeof globalThis.MediaMetadata !== "function") {
            globalThis.MediaMetadata = class MediaMetadata {
                constructor(init) {
                    init = init || {};
                    this.title = init.title === undefined ? "" : String(init.title);
                    this.artist = init.artist === undefined ? "" : String(init.artist);
                    this.album = init.album === undefined ? "" : String(init.album);
                    this.artwork = init.artwork === undefined ? [] : init.artwork;
                }
            };
        }

        const STATES = new Set(["none", "paused", "playing"]);
        const handlers = new Map();   // action -> callback
        let metadata = null;
        let playbackState = "none";

        // Roughly what a lock screen draws cover art at on a high-density
        // phone. Picking by size rather than taking artwork[0] matters: a page
        // that offers 96px and 512px versions gets the sharp one, and a page
        // that offers a 2048px master doesn't push 4 MB through the bridge for
        // a thumbnail.
        const ARTWORK_TARGET_PX = 512;
        // A ceiling rather than a resize, because re-encoding the page's own
        // artwork would be a surprise. Over this it's skipped with a warning —
        // the track still shows, just without the image.
        const ARTWORK_MAX_BYTES = 4 * 1024 * 1024;
        // Bumped on every assignment, so a slow fetch for the previous track
        // can't land its cover on the current one.
        let metadataGeneration = 0;

        // `sizes` is a space-separated list ("96x96 128x128") or "any"; 0 means
        // "no usable size given", not "zero pixels".
        const artworkMaxDimension = (sizes) => {
            let max = 0;
            for (const token of String(sizes === undefined ? "" : sizes).split(/\s+/)) {
                const parsed = /^(\d+)x(\d+)$/i.exec(token);
                if (parsed) max = Math.max(max, Number(parsed[1]), Number(parsed[2]));
            }
            return max;
        };

        // Smallest entry that still covers the target; an entry with no usable
        // size ("any", an SVG) is preferred over one known to be too small,
        // since upscaling a thumbnail looks worse than whatever "any" turns
        // out to be.
        const pickArtwork = (list) => {
            let best = null;
            let bestScore = Infinity;
            for (const entry of Array.isArray(list) ? list : []) {
                if (!entry || !entry.src) continue;
                const max = artworkMaxDimension(entry.sizes);
                const score = max === 0
                    ? 1e4
                    : max >= ARTWORK_TARGET_PX ? max - ARTWORK_TARGET_PX
                        : 1e5 + (ARTWORK_TARGET_PX - max);
                if (score < bestScore) {
                    bestScore = score;
                    best = entry;
                }
            }
            return best;
        };

        // Fetched here, in the document, because that is the only place the
        // page's own artwork URL means anything — a bundle asset sits on a
        // virtual origin, and a `blob:` handle exists nowhere else at all.
        const readArtwork = async (entry) => {
            const response = await fetch(entry.src);
            if (!response.ok) throw new Error("HTTP " + response.status);
            const blob = await response.blob();
            if (blob.size > ARTWORK_MAX_BYTES) {
                throw new Error(blob.size + " bytes exceeds the " + ARTWORK_MAX_BYTES + "-byte limit");
            }
            const dataURL = await new Promise((resolve, reject) => {
                const reader = new FileReader();
                reader.onload = () => resolve(String(reader.result));
                reader.onerror = () => reject(reader.error || new Error("unreadable"));
                reader.readAsDataURL(blob);
            });
            return {
                data: dataURL.slice(dataURL.indexOf(",") + 1),
                mimeType: blob.type || null,
            };
        };

        const publishActions = () => {
            invoke("__audio.nowPlaying.setActions", { actions: [...handlers.keys()] })
                .catch(() => {});
        };

        // The user pressed something on the lock screen, a headset, or a media
        // key. The runtime pushes it here; dispatch to whatever the page
        // registered. Subscribed once, up front, because the user can press
        // pause before the page has set anything.
        on("__audio.action", (payload) => {
            const handler = handlers.get(payload && payload.action);
            if (!handler) return;
            try {
                handler({ action: payload.action });
            } catch (e) {
                console.error("swift-pwa: a mediaSession action handler threw", e);
            }
        });

        const mediaSession = {
            get metadata() { return metadata; },
            set metadata(value) {
                metadata = value || null;
                const generation = ++metadataGeneration;
                const published = metadata && {
                    title: metadata.title || null,
                    artist: metadata.artist || null,
                    album: metadata.album || null,
                };
                invoke("__audio.nowPlaying.setMetadata", { metadata: published }).catch(() => {});

                // Artwork follows the text rather than gating it, so the track
                // appears on the lock screen straight away and gains its image
                // when the bytes arrive. A page that sets metadata from a
                // network response would otherwise show nothing until the
                // image downloaded.
                const chosen = metadata && pickArtwork(metadata.artwork);
                if (!chosen) return;
                readArtwork(chosen).then((artwork) => {
                    if (generation !== metadataGeneration) return;
                    invoke("__audio.nowPlaying.setMetadata", {
                        metadata: { ...published, artwork },
                    }).catch(() => {});
                }, (error) => {
                    // Warned rather than swallowed: the track still shows, so
                    // the only symptom is a missing image, and a page author
                    // needs to be told which URL didn't load.
                    console.warn("swift-pwa: mediaSession artwork could not be loaded", chosen.src, error);
                });
            },

            get playbackState() { return playbackState; },
            set playbackState(value) {
                const name = String(value);
                // WebIDL enum semantics, as with audioSession: an unrecognised
                // value is ignored rather than throwing.
                if (!STATES.has(name)) return;
                playbackState = name;
                invoke("__audio.nowPlaying.setPlaybackState", { state: name }).catch(() => {});
            },

            setActionHandler(action, handler) {
                const name = String(action);
                if (handler === null || handler === undefined) handlers.delete(name);
                else handlers.set(name, handler);
                publishActions();
            },

            setPositionState(state) {
                if (!state) {
                    invoke("__audio.nowPlaying.setPosition", { position: null }).catch(() => {});
                    return;
                }
                const duration = Number(state.duration);
                const position = Number(state.position === undefined ? 0 : state.position);
                const rate = Number(state.playbackRate === undefined ? 1 : state.playbackRate);
                // The spec throws for these, and a page relying on that to
                // validate its own numbers should get the same answer here.
                if (!(duration >= 0)) throw new TypeError("duration must be >= 0");
                if (!(position >= 0) || position > duration) {
                    throw new TypeError("position must be between 0 and duration");
                }
                invoke("__audio.nowPlaying.setPosition", {
                    position: { duration, position, playbackRate: rate },
                }).catch(() => {});
            },
        };

        Object.defineProperty(Navigator.prototype, "mediaSession", {
            get() { return mediaSession; },
            configurable: true,
            enumerable: true,
        });
    }

    // --- Media from the app's own origin, on WebKitGTK (#349) ---------------
    //
    // WebKitGTK plays <video> and <audio> through GStreamer, whose WebKit
    // source accepts http, https and blob only — so a clip the app serves from
    // its own scheme fails with MEDIA_ERR_SRC_NOT_SUPPORTED, while fetch and
    // <img> of the same URL work. The GTK backends therefore serve the same
    // files on a loopback port (LoopbackMediaServer), and fill in
    // MEDIA_ROUTE below; every other backend leaves it null and none of this
    // runs.
    //
    // A media URL on the app's origin is pointed at that server however the
    // page sets it: the src property of a media or <source> element,
    // setAttribute, markup the parser or innerHTML inserts, and new Audio(url).
    // Reads map back — src, currentSrc and getAttribute("src") report the
    // app's own URL — so the page sees what it would see on any other
    // platform. Only the top frame is routed; bridge.js isn't injected into
    // subframes.
    const MEDIA_ROUTE = /*__SWIFT_PWA_MEDIA_ROUTE__*/null;
    if (IS_TOP && MEDIA_ROUTE && location.origin === MEDIA_ROUTE.origin) {
        const appRoot = MEDIA_ROUTE.origin + "/";
        const serverRoot = MEDIA_ROUTE.base;
        const toServer = (value) => {
            let absolute;
            try { absolute = new URL(value, document.baseURI).href; } catch (e) { return value; }
            return absolute.startsWith(appRoot) ? serverRoot + absolute.slice(appRoot.length) : value;
        };
        const toPage = (value) =>
            typeof value === "string" && value.startsWith(serverRoot)
                ? appRoot + value.slice(serverRoot.length) : value;
        const isMedia = (el) => el instanceof HTMLMediaElement || el instanceof HTMLSourceElement;
        const nativeSetAttribute = Element.prototype.setAttribute;
        const nativeGetAttribute = Element.prototype.getAttribute;
        // element -> [what the page wrote, what the element was given], so
        // getAttribute("src") hands back a relative URL as the page wrote it.
        const written = new WeakMap();
        const route = (el, pageValue) => {
            const routed = toServer(pageValue);
            if (routed === pageValue) written.delete(el); else written.set(el, [pageValue, routed]);
            return routed;
        };

        for (const proto of [HTMLMediaElement.prototype, HTMLSourceElement.prototype]) {
            const src = Object.getOwnPropertyDescriptor(proto, "src");
            Object.defineProperty(proto, "src", {
                configurable: true,
                enumerable: src.enumerable,
                get() { return toPage(src.get.call(this)); },
                set(value) { src.set.call(this, route(this, String(value))); },
            });
        }
        const currentSrc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, "currentSrc");
        Object.defineProperty(HTMLMediaElement.prototype, "currentSrc", {
            configurable: true,
            enumerable: currentSrc.enumerable,
            get() { return toPage(currentSrc.get.call(this)); },
        });
        Element.prototype.setAttribute = function setAttribute(name, value) {
            if (isMedia(this) && String(name).toLowerCase() === "src") {
                return nativeSetAttribute.call(this, name, route(this, String(value)));
            }
            return nativeSetAttribute.call(this, name, value);
        };
        Element.prototype.getAttribute = function getAttribute(name) {
            const value = nativeGetAttribute.call(this, name);
            if (value !== null && isMedia(this) && String(name).toLowerCase() === "src") {
                const pair = written.get(this);
                if (pair && pair[1] === value) return pair[0];
                return toPage(value);
            }
            return value;
        };

        // Markup sets the attribute without any of the above. The media load
        // algorithm waits for a stable state before it looks at src, and this
        // observer's microtask runs first, so the element never tries the
        // app's scheme.
        const routeAttribute = (el) => {
            const value = nativeGetAttribute.call(el, "src");
            if (value === null) return;
            const routed = toServer(value);
            if (routed === value) return;
            written.set(el, [value, routed]);
            nativeSetAttribute.call(el, "src", routed);
        };
        const routeTree = (node) => {
            if (node.nodeType !== 1) return;
            if (isMedia(node)) routeAttribute(node);
            for (const el of node.querySelectorAll("video, audio, source")) routeAttribute(el);
        };
        new MutationObserver((records) => {
            for (const record of records) {
                if (record.type === "attributes") {
                    if (isMedia(record.target)) routeAttribute(record.target);
                } else {
                    for (const node of record.addedNodes) routeTree(node);
                }
            }
        }).observe(document, { childList: true, subtree: true, attributes: true, attributeFilter: ["src"] });

        // new Audio(url) sets the attribute natively, on an element that is in
        // no document for the observer to see.
        const NativeAudio = globalThis.Audio;
        if (typeof NativeAudio === "function") {
            const Audio = function Audio(src) {
                const audio = new NativeAudio();
                if (src !== undefined) audio.src = src;
                return audio;
            };
            Audio.prototype = NativeAudio.prototype;
            globalThis.Audio = Audio;
        }
    }

    // Tell the runtime this document owns the window now. First frame on the
    // channel, and it runs before the page's own scripts, so the previous
    // document's subscriptions are cancelled before this one opens any.
    if (IS_TOP) {
        try { post({ v: VERSION, kind: "hello", id: 0 }); } catch (e) {
            console.error("swift-pwa bridge: could not announce document", e);
        }
    }
})();
