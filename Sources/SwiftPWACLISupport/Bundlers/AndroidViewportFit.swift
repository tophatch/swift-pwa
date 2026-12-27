/// Tells the Android host whether the page declares `viewport-fit=cover`, so
/// the page gets the whole window or stays between the system bars, as on iOS.
///
/// A WebView doesn't act on `viewport-fit` or report it: it lays the page out in
/// whatever size its app gives it. From target API 35 Android draws every app
/// behind the system bars, so without this a page that knows nothing of
/// `env(safe-area-inset-*)` would have its header under the clock.
///
/// Reported once the document has a viewport meta, or once it's parsed without
/// one, and not before: a page that covers, navigating to another that does,
/// would otherwise shrink and grow again on the way.
///
/// Staged next to bridge.js and injected the same way, top frame only.
enum AndroidViewportFit {
    static let assetPath = "swift_pwa/viewport-fit.js"

    static let script = #"""
    (() => {
      if (window.top !== window || !window.__SwiftPWA__viewport) return;
      let reported = null;
      const report = (parsed) => {
        // With several, the last one applies.
        const meta = [...document.querySelectorAll('meta[name="viewport" i]')].pop();
        if (!meta && !parsed) return;
        const fit = /(^|[\s,;])viewport-fit\s*=\s*cover($|[\s,;])/i.test(meta?.content ?? '') ? 'cover' : 'auto';
        if (fit === reported) return;
        reported = fit;
        window.__SwiftPWA__viewport.postMessage(fit);
      };
      // Only the head is watched in depth: a busy page changes its body far too
      // often to look through each time.
      const changes = new MutationObserver(() => {
        watch();
        report(document.readyState !== 'loading');
      });
      let watched = null;
      const watch = () => {
        if (!document.head || document.head === watched) return;
        watched = document.head;
        changes.observe(watched, {
          childList: true, subtree: true, attributes: true, attributeFilter: ['content', 'name'],
        });
      };
      changes.observe(document, { childList: true });
      if (document.documentElement) changes.observe(document.documentElement, { childList: true });
      watch();
      addEventListener('DOMContentLoaded', () => {
        changes.observe(document.documentElement, { childList: true });
        watch();
        report(true);
      });
    })();
    """#
}
