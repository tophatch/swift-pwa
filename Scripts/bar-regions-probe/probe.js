// Reports what the page sees: the bar-region properties as the root holds
// them, where the bars actually landed, and the safe-area insets, which are
// the control — a device with no inset has nothing for a bar region to beat.
window.barProbe = () => {
    const root = getComputedStyle(document.documentElement);
    const props = {};
    for (const edge of ["top", "bottom"]) {
        for (const side of ["offset", "left", "right", "height"]) {
            props[edge + "-" + side] = root.getPropertyValue("--swiftpwa-bar-" + edge + "-" + side).trim();
        }
    }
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
        props, safe, top: rect("top"), bottom: rect("bottom"),
        viewport: [innerWidth, innerHeight],
    };
};
const render = () => {
    document.getElementById("out").textContent = JSON.stringify(window.barProbe(), null, 1);
};
addEventListener("resize", () => requestAnimationFrame(render));
requestAnimationFrame(render);
setInterval(render, 1000);
