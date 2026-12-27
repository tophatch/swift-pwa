/// Tells the Android host whether the page declares `viewport-fit=cover`, so
/// the page gets the whole window or stays between the system bars, as on iOS,
/// and whether its `theme-color` is light, so the status bar's icons can be read
/// over a page that has the whole window.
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
/// Staged next to bridge.js. Unlike it, this goes to a page of any origin, so a
/// hosted web app (`WindowContent.remote`) is laid out by the same rules: all it
/// can say is how to place itself and shade the icons over it. Top frame only.
enum AndroidViewportFit {
    static let assetPath = "swift_pwa/viewport-fit.js"

    static let script = #"""
    (() => {
      if (window.top !== window || !window.__SwiftPWA__viewport) return;
      let reported = null;
      // Drawn, so any CSS colour works, over white in case it's see-through.
      // The host picks icons for the app's own colour by the same measure.
      const isLight = (color) => {
        const context = new OffscreenCanvas(1, 1).getContext('2d');
        for (const fill of ['white', color]) {
          context.fillStyle = fill;
          context.fillRect(0, 0, 1, 1);
        }
        const [red, green, blue] = [...context.getImageData(0, 0, 1, 1).data].map((byte) => {
          const channel = byte / 255;
          return channel <= 0.04045 ? channel / 12.92 : ((channel + 0.055) / 1.055) ** 2.4;
        });
        const luminance = 0.2126 * red + 0.7152 * green + 0.0722 * blue;
        return (luminance + 0.05) / 0.05 > 1.05 / (luminance + 0.05);
      };
      // Each query a tag has asked, kept so its answer changing is heard.
      const queries = new Map();
      const applies = (media) => {
        if (!media) return true;
        if (!queries.has(media)) {
          const query = matchMedia(media);
          query.addEventListener('change', () => report(document.readyState !== 'loading'));
          queries.set(media, query);
        }
        return queries.get(media).matches;
      };
      // The first one that applies, unlike viewport.
      const themeColor = () => [...document.querySelectorAll('meta[name="theme-color" i]')]
        .find((meta) => applies(meta.media) && CSS.supports('color', meta.content))
        ?.content;
      const report = (parsed) => {
        // With several, the last one applies.
        const meta = [...document.querySelectorAll('meta[name="viewport" i]')].pop();
        if (!meta && !parsed) return;
        const color = themeColor();
        const page = JSON.stringify({
          cover: /(^|[\s,;])viewport-fit\s*=\s*cover($|[\s,;])/i.test(meta?.content ?? ''),
          light: color === undefined ? null : isLight(color),
        });
        if (page === reported) return;
        reported = page;
        window.__SwiftPWA__viewport.postMessage(page);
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
          childList: true, subtree: true, attributes: true, attributeFilter: ['content', 'media', 'name'],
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
