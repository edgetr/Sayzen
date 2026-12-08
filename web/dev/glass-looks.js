// Development only: the system's glass settings as native sends them to the pages (SystemGlass.look and .payload in
// Sources/Sayzen/SystemGlass.swift), at the ends of System Settings' Liquid Glass slider, under Reduce Transparency and
// under Increase Contrast. The one copy for the simulated engine and every scene script: a plain script, so a page
// loads it with <script src> and a Node script or a module with `import "./glass-looks.js"`.
//   fill 0.42 + 0.4·t   panel 0.8 + 0.2·t   wash 0.1 + 0.45·t   blur 12 + 20·t   saturate 1.9 − 0.6·t   rim 1 − 0.4·t
//   (t is the slider, 0 clear … 1 tinted; Increase Contrast adds 0.12 to fill, panel and wash and keeps the rim at 1)
globalThis.SAYZEN_GLASS_LOOKS = Object.freeze({
  clear: { solid: false, contrast: false, tint: 0, fill: 0.42, panel: 0.8, wash: 0.1, blur: 12, saturate: 1.9, rim: 1 },
  tinted: { solid: false, contrast: false, tint: 1, fill: 0.82, panel: 1, wash: 0.55, blur: 32, saturate: 1.3, rim: 0.6 },
  solid: { solid: true, contrast: false, tint: 0, fill: 1, panel: 1, wash: 1, blur: 0, saturate: 1, rim: 0.5 },
  contrast: { solid: false, contrast: true, tint: 0, fill: 0.54, panel: 0.92, wash: 0.22, blur: 12, saturate: 1.9, rim: 1 },
});
