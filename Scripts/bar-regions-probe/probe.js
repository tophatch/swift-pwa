// Reports what the page sees: the bar-region properties as the root holds
// them, where the bars actually landed, and the safe-area insets, which are
// the control — a device with no inset has nothing for a bar region to beat.
window.barProbe = () => {
    const root = getComputedStyle(document.documentElement);
    const props = {};
    const edges = {
        top: ["offset", "left", "right", "height", "split-offset", "split-height", "gap-left", "gap-right"],
        bottom: ["offset", "left", "right", "height", "split-offset", "split-height", "gap-left", "gap-right"],
        left: ["offset", "top", "bottom", "width", "split-offset", "split-width", "gap-top", "gap-bottom"],
        right: ["offset", "top", "bottom", "width", "split-offset", "split-width", "gap-top", "gap-bottom"],
    };
    for (const [edge, sides] of Object.entries(edges)) {
        for (const side of sides) {
            props[edge + "-" + side] = root.getPropertyValue("--swiftpwa-bar-" + edge + "-" + side).trim();
        }
    }
    const corners = ["top-left", "top-right", "bottom-right", "bottom-left"].map((c) =>
        root.getPropertyValue("--swiftpwa-corner-" + c + "-radius").trim());
    const probe = document.createElement("div");
    probe.style.cssText = "position:fixed;visibility:hidden;padding:env(safe-area-inset-top) " +
        "env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left)";
    document.body.appendChild(probe);
    const s = getComputedStyle(probe);
    const safe = [s.paddingTop, s.paddingRight, s.paddingBottom, s.paddingLeft].map(parseFloat);
    probe.remove();
    const rect = (id) => {
        const r = document.getElementById(id).getBoundingClientRect();
        return [r.x, r.y, r.width, r.height].map((v) => Math.round(v * 10) / 10);
    };
    return {
        corners, viewport: [innerWidth, innerHeight], props, safe, top: rect("top"), bottom: rect("bottom"), left: rect("left"), right: rect("right"),
        split: [rect("splitFirst"), rect("splitSecond")],
    };
};
// The same readings around `window.setFullscreen`, each taken once the change
// has had time to reach the page.
window.fullscreenProbe = async () => {
    const read = async () => {
        const { value } = await __SWIFT_PWA__.invoke("window.isFullscreen");
        const { props, safe, viewport } = window.barProbe();
        return { isFullscreen: value, safe, viewport, props };
    };
    const set = async (on, ms) => {
        await __SWIFT_PWA__.invoke("window.setFullscreen", { on });
        await new Promise((resolve) => setTimeout(resolve, ms));
    };
    const before = await read();
    await set(true, 5000);
    const during = await read();
    await set(false, 2000);
    return JSON.stringify({ before, during, after: await read() });
};
const render = () => {
    document.getElementById("out").textContent = JSON.stringify(window.barProbe(), null, 1);
};
addEventListener("resize", () => requestAnimationFrame(render));
requestAnimationFrame(render);
setInterval(render, 1000);
