// Paints the last used theme and accent before the page loads, so the window never flashes the wrong colours.
try {
  document.documentElement.dataset.theme = localStorage.getItem("sayzen:theme") === "light" ? "light" : "dark";
  document.documentElement.dataset.accent = localStorage.getItem("sayzen:accent") || "graphite";
  // The system's glass look as it was last seen (app/glass.ts); native sends the current one right after.
  const look = JSON.parse(localStorage.getItem("sayzen:glass-look") || "null");
  if (look && typeof look === "object") {
    const root = document.documentElement, unit = (value, max) => Math.min(max, Math.max(0, Number(value) || 0));
    for (const name of ["fill", "panel", "wash"]) if (name in look) root.style.setProperty(`--sz-glass-${name}`, `${unit(look[name], 1) * 100}%`);
    if ("blur" in look) root.style.setProperty("--sz-glass-blur", `${unit(look.blur, 60)}px`);
    if ("saturate" in look) root.style.setProperty("--sz-glass-saturate", String(unit(look.saturate, 3)));
    if ("rim" in look) root.style.setProperty("--sz-glass-rim", String(unit(look.rim, 1)));
    root.dataset.transparency = look.solid === true ? "reduced" : "full";
    root.dataset.contrast = look.contrast === true ? "more" : "normal";
  }
} catch (_) {}
