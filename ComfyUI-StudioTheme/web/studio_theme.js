import { app } from "../../scripts/app.js";
import { api } from "../../scripts/api.js";

const PRESETS = {
  glass_dark: {
    label: "磨砂暗夜",
    surfaceRgb: "16, 19, 28",
    accentColor: "#7c8cff",
    canvasBg: "#10131c",
    panelOpacity: 0.72,
    blurPx: 18,
    textPrimary: "#f1f5f9",
    textSecondary: "#cbd5e1",
  },
  anime_glass: {
    label: "樱花透视玻璃",
    surfaceRgb: "24, 16, 28",
    accentColor: "#f472b6",
    canvasBg: "#150f1a",
    panelOpacity: 0.64,
    blurPx: 20,
    textPrimary: "#fdf2f8",
    textSecondary: "#e2c8db",
  },
  apple_minimal: {
    label: "极简苹果风",
    surfaceRgb: "28, 31, 38",
    accentColor: "#38bdf8",
    canvasBg: "#161920",
    panelOpacity: 0.78,
    blurPx: 22,
    textPrimary: "#f8fafc",
    textSecondary: "#cbd5e1",
  },
  cyber_neon: {
    label: "赛博霓虹",
    surfaceRgb: "8, 13, 24",
    accentColor: "#22d3ee",
    canvasBg: "#070b14",
    panelOpacity: 0.72,
    blurPx: 16,
    textPrimary: "#ecfeff",
    textSecondary: "#a5f3fc",
  },
  warm_studio: {
    label: "暖茶工作室",
    surfaceRgb: "28, 23, 20",
    accentColor: "#f59e0b",
    canvasBg: "#181411",
    panelOpacity: 0.76,
    blurPx: 18,
    textPrimary: "#fef3c7",
    textSecondary: "#d6c7b2",
  },
  deep_ocean: {
    label: "深海幽蓝",
    surfaceRgb: "12, 22, 34",
    accentColor: "#60a5fa",
    canvasBg: "#0b1420",
    panelOpacity: 0.74,
    blurPx: 18,
    textPrimary: "#eff6ff",
    textSecondary: "#bfdbfe",
  },
};

const FONTS = {
  default: "inherit",
  yahei: "'Microsoft YaHei UI', 'PingFang SC', sans-serif",
  modern: "'Segoe UI Variable', 'Inter', 'Microsoft YaHei UI', sans-serif",
  mono: "'Cascadia Code', 'JetBrains Mono', Consolas, monospace",
};

let state = {
  enabled: true,
  preset: "anime_glass",
  accentColor: "#f472b6",
  panelOpacity: 0.72,
  blurPx: 18,
  bgDim: 0.58,
  bgBlurPx: 4,
  hasCustomBg: false,
  bgExt: "",
  originalWallpaper: false,
  fontFamily: "default",
  showStats: true,
};

let bgVersion = 0;
let styleEl = null;
let bgLayer = null;
let statsPill = null;
let statsTimer = null;

function clamp(n, lo, hi) {
  return Math.max(lo, Math.min(hi, n));
}

function ensureStyleTag() {
  if (!styleEl) {
    styleEl = document.createElement("style");
    styleEl.id = "comfyui-studio-theme-css";
    document.head.appendChild(styleEl);
  }
  return styleEl;
}

function ensureBgLayer() {
  if (!bgLayer) {
    bgLayer = document.createElement("div");
    bgLayer.id = "comfyui-studio-bg-layer";
    bgLayer.style.cssText = [
      "position:fixed",
      "inset:0",
      "z-index:-1",
      "pointer-events:none",
      "background-size:cover",
      "background-position:center",
      "transition:opacity 0.25s ease, filter 0.25s ease",
      "display:none",
    ].join(";");
    document.body.prepend(bgLayer);
  }
  return bgLayer;
}

function applyCanvasTransparency() {
  const canvas = app?.canvas;
  if (!canvas) return;
  const p = PRESETS[state.preset] || PRESETS.glass_dark;
  if (state.enabled && state.hasCustomBg) {
    canvas.clear_background = true;
    canvas.clear_background_color = `rgba(${p.surfaceRgb}, ${state.bgDim})`;
  } else {
    canvas.clear_background = true;
    canvas.clear_background_color = state.enabled ? p.canvasBg : "#222";
  }
  canvas.setDirty(true, true);
}

function applyTheme() {
  const tag = ensureStyleTag();
  const bg = ensureBgLayer();
  document.documentElement.toggleAttribute("data-studio-theme", state.enabled);

  if (!state.enabled) {
    tag.textContent = "";
    bg.style.display = "none";
    applyCanvasTransparency();
    updateStatsVisibility();
    return;
  }

  const p = PRESETS[state.preset] || PRESETS.glass_dark;
  const rgb = p.surfaceRgb;
  const accent = state.accentColor || p.accentColor;

  // 3-tier surface opacity hierarchy to protect legibility over busy wallpapers
  const panelAlpha = clamp(Number(state.panelOpacity) || 0.72, 0.42, 0.96);
  const chromeAlpha = clamp(panelAlpha + 0.06, 0.50, 0.97).toFixed(2);
  const elevatedAlpha = clamp(panelAlpha + 0.14, 0.72, 0.96).toFixed(2);
  const inputAlpha = clamp(panelAlpha - 0.14, 0.35, 0.85).toFixed(2);

  const blur = `${state.blurPx}px`;
  const font = FONTS[state.fontFamily] || "inherit";

  if (state.hasCustomBg) {
    bg.style.display = "block";
    const preview = state.originalWallpaper ? 0 : 1;
    bg.style.backgroundImage = `url("/studio_theme/bg?preview=${preview}&v=${bgVersion}")`;
    bg.style.filter = state.bgBlurPx ? `blur(${state.bgBlurPx}px)` : "none";
    bg.style.transform = state.bgBlurPx ? "scale(1.06)" : "none";
  } else {
    bg.style.display = "none";
  }

  tag.textContent = `
    :root, html, body, .dark-theme, .comfy-theme-dark {
      --studio-accent: ${accent};
      --studio-chrome-bg: color-mix(in srgb, rgba(${rgb}, ${chromeAlpha}) 92%, ${accent} 8%);
      --studio-panel-bg: color-mix(in srgb, rgba(${rgb}, ${panelAlpha.toFixed(2)}) 90%, ${accent} 10%);
      --studio-elevated-bg: color-mix(in srgb, rgba(${rgb}, ${elevatedAlpha}) 90%, ${accent} 10%);
      --studio-input-bg: rgba(${rgb}, ${inputAlpha});
      --studio-hover-bg: color-mix(in srgb, ${accent} 16%, rgba(${rgb}, 0.55));
      --studio-selected-bg: color-mix(in srgb, ${accent} 26%, rgba(${rgb}, 0.65));
      --studio-border: color-mix(in srgb, ${accent} 24%, rgba(255, 255, 255, 0.14));
      --studio-border-strong: color-mix(in srgb, ${accent} 48%, rgba(255, 255, 255, 0.22));
      --studio-text-primary: ${p.textPrimary};
      --studio-text-secondary: ${p.textSecondary};
      --studio-blur: ${blur};
      --studio-glow: 0 10px 34px color-mix(in srgb, ${accent} 16%, rgba(0, 0, 0, 0.55));

      /* ComfyUI v0.48.0 core theme variables */
      --bg-color: transparent;
      --base-background: var(--studio-chrome-bg);
      --comfy-menu-bg: var(--studio-panel-bg);
      --comfy-menu-secondary-bg: var(--studio-chrome-bg);
      --interface-panel-surface: var(--studio-panel-bg);
      --interface-panel-hover-surface: var(--studio-hover-bg);
      --interface-panel-selected-surface: var(--studio-selected-bg);
      --interface-button-hover-surface: var(--studio-hover-bg);
      --interface-stroke: var(--studio-border);
      --secondary-background: var(--studio-input-bg);
      --secondary-background-hover: var(--studio-hover-bg);
      --comfy-input-bg: var(--studio-input-bg);
      --border-color: var(--studio-border);
      --base-foreground: var(--studio-text-primary);
      --fg-color: var(--studio-text-primary);
      --input-text: var(--studio-text-primary);
      --descrip-text: var(--studio-text-secondary);
      --interface-panel-box-shadow: var(--studio-glow);
      --interface-floating-panel-shadow: var(--studio-glow);
    }

    html, body, #vue-app {
      font-family: ${font};
      color: var(--studio-text-primary);
      ${state.hasCustomBg ? "background: transparent !important;" : `background: ${p.canvasBg} !important;`}
    }

    /* Keep structural wrappers transparent so wallpaper spans edge-to-edge without obscuring Vue Nodes 2.0 */
    .p-splitter,
    .p-splitterpanel,
    .graph-canvas-container,
    #graph-canvas {
      background: transparent !important;
    }

    /* Tier 1: Outer chrome, top tabs, left tool rail */
    .comfyui-body-top,
    .comfyui-body-left,
    .comfyui-body-right,
    .comfyui-body-bottom,
    .side-tool-bar-container,
    .workflow-tabs-container {
      background: var(--studio-chrome-bg) !important;
      backdrop-filter: blur(var(--studio-blur)) saturate(160%) !important;
      -webkit-backdrop-filter: blur(var(--studio-blur)) saturate(160%) !important;
      border-color: var(--studio-border) !important;
      color: var(--studio-text-primary) !important;
      text-shadow: 0 1px 2px rgba(0, 0, 0, 0.45);
    }

    /* Tier 2: Sidebars, floating action bar, panel cards */
    .sidebar-content-container,
    .comfyui-menu,
    .comfyui-menu-bar,
    .bg-interface-panel-surface,
    .bg-comfy-menu-bg {
      background: var(--studio-panel-bg) !important;
      backdrop-filter: blur(var(--studio-blur)) saturate(160%) !important;
      -webkit-backdrop-filter: blur(var(--studio-blur)) saturate(160%) !important;
      border-color: var(--studio-border) !important;
      color: var(--studio-text-primary) !important;
      text-shadow: 0 1px 2px rgba(0, 0, 0, 0.45);
    }

    /* Tier 3: Elevated dialogs, popovers, dropdown menus, queue cards */
    .p-dialog,
    .p-popover,
    .p-menu,
    .p-menubar,
    .p-drawer,
    .p-select-overlay,
    .p-contextmenu,
    .p-card,
    .comfy-modal {
      background: var(--studio-elevated-bg) !important;
      backdrop-filter: blur(calc(var(--studio-blur) + 4px)) saturate(170%) !important;
      -webkit-backdrop-filter: blur(calc(var(--studio-blur) + 4px)) saturate(170%) !important;
      border: 1px solid var(--studio-border-strong) !important;
      box-shadow: var(--studio-glow) !important;
      border-radius: 12px !important;
      color: var(--studio-text-primary) !important;
    }

    /* Inputs & search bars */
    input, textarea, select,
    .p-inputtext,
    .p-select,
    [class*="bg-secondary-background"] {
      background-color: var(--studio-input-bg) !important;
      border-color: var(--studio-border) !important;
      color: var(--studio-text-primary) !important;
    }

    input:focus, textarea:focus, select:focus,
    .p-inputtext:focus {
      border-color: var(--studio-accent) !important;
      box-shadow: 0 0 0 2px color-mix(in srgb, var(--studio-accent) 40%, transparent) !important;
      outline: none !important;
    }

    /* Active tabs & accent buttons */
    .p-button.p-button-primary,
    .comfyui-queue-button,
    button[aria-label="Run"],
    button[aria-label="运行"] {
      background: linear-gradient(135deg, var(--studio-accent), color-mix(in srgb, var(--studio-accent) 68%, #000)) !important;
      border-color: transparent !important;
      color: #ffffff !important;
      text-shadow: 0 1px 2px rgba(0, 0, 0, 0.35);
      box-shadow: 0 4px 14px color-mix(in srgb, var(--studio-accent) 42%, transparent) !important;
      border-radius: 8px !important;
    }

    .workflow-tab.active,
    [aria-selected="true"],
    .p-highlight {
      border-color: var(--studio-accent) !important;
      background: var(--studio-selected-bg) !important;
    }

    /* Secondary text readability */
    .text-muted,
    .p-text-secondary,
    [class*="text-muted"] {
      color: var(--studio-text-secondary) !important;
    }

    /* Sleek theme-tinted scrollbars */
    ::-webkit-scrollbar {
      width: 6px;
      height: 6px;
    }
    ::-webkit-scrollbar-thumb {
      background: color-mix(in srgb, var(--studio-accent) 50%, rgba(255, 255, 255, 0.2));
      border-radius: 999px;
    }
    ::-webkit-scrollbar-track {
      background: transparent;
    }
  `;

  applyCanvasTransparency();
  updateStatsVisibility();
}

let saveTimer;
function saveTheme(partial) {
  state = { ...state, ...partial };
  applyTheme();
  clearTimeout(saveTimer);
  saveTimer = setTimeout(persistTheme, 180);
}

async function persistTheme() {
  try {
    await api.fetchApi("/studio_theme/config", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(state),
    });
  } catch (e) {
    console.warn("[StudioTheme] Save failed:", e);
  }
}

function updateStatsVisibility() {
  if (!statsPill) return;
  if (state.enabled && state.showStats) {
    statsPill.style.display = "flex";
    if (!statsTimer) {
      refreshStats();
      statsTimer = setInterval(refreshStats, 3000);
    }
  } else {
    statsPill.style.display = "none";
    if (statsTimer) {
      clearInterval(statsTimer);
      statsTimer = null;
    }
  }
}

async function refreshStats() {
  if (document.hidden || !statsPill || statsPill.style.display === "none") return;
  try {
    const r = await api.fetchApi("/studio_theme/stats");
    if (!r.ok) return;
    const s = await r.json();
    for (const name of ["vram", "ram"]) {
      const meter = statsPill.querySelector("." + name);
      const used = s[name + "_used"], total = s[name + "_total"];
      meter.hidden = !total;
      if (!total) continue;
      meter.querySelector("b").textContent = used.toFixed(1) + " G";
      meter.title = name.toUpperCase() + "  " + used + " / " + total + " GB";
      meter.style.setProperty("--used", clamp(100 * used / total, 0, 100) + "%");
      meter.classList.toggle("high", used > total * 0.92);
    }
  } catch {}
}

function buildFloatingUI() {
  const style = document.createElement("link");
  style.rel = "stylesheet";
  style.href = new URL("./studio.css", import.meta.url).href;
  document.head.append(style);
  const dock = document.createElement("div");
  dock.id = "comfyui-studio-dock";
  dock.className = "no-drag";

  statsPill = document.createElement("div");
  statsPill.innerHTML = '<span class="vram" hidden>VRAM <b></b></span><span class="ram" hidden>RAM <b></b></span>';

  const toggleBtn = document.createElement("button");
  toggleBtn.type = "button";
  toggleBtn.title = "工作台外观";
  toggleBtn.setAttribute("aria-expanded", "false");
  toggleBtn.setAttribute("aria-controls", "comfyui-studio-drawer");
  const blossom = `<svg width="18" height="18" viewBox="-12 -12 24 24" fill="currentColor" aria-hidden="true">
    ${[0,72,144,216,288].map(a => `<path transform="rotate(${a})" d="M0 -2Q-6 -7 -2 -11L0 -9L2 -11Q6 -7 0 -2"/>`).join("")}
    <circle r="1.4"/></svg>`;
  toggleBtn.innerHTML = blossom + "主题";

  dock.appendChild(statsPill);
  dock.appendChild(toggleBtn);
  const tabObserver = new MutationObserver(() => {
    if (!dock.isConnected || dock.parentElement === document.body) attachDock();
  });
  function attachDock() {
    const host = document.querySelector('[data-testid="integrated-tab-bar-actions"]');
    tabObserver.disconnect();
    if (host) {
      host.prepend(dock);
      // Only watch the tab strip's ancestors, never individual graph updates.
      for (let el = host; el; el = el.parentElement) tabObserver.observe(el, { childList: true });
    } else {
      if (!dock.isConnected) document.body.append(dock);
      tabObserver.observe(document.getElementById("vue-app") || document.body, { childList: true, subtree: true });
    }
  }
  attachDock();

  const drawer = document.createElement("div");
  drawer.id = "comfyui-studio-drawer";
  drawer.style.cssText = [
    "position:fixed",
    "right:14px",
    "top:60px",
    "width:min(340px, 94vw)",
    "max-height:calc(100vh - 80px)",
    "overflow-y:auto",
    "z-index:10000",
    "padding:14px",
    "border-radius:14px",
    "background:var(--studio-elevated-bg, rgba(18,21,30,0.9))",
    "backdrop-filter:blur(calc(var(--studio-blur, 18px) + 4px)) saturate(170%)",
    "-webkit-backdrop-filter:blur(calc(var(--studio-blur, 18px) + 4px)) saturate(170%)",
    "border:1px solid var(--studio-border-strong, rgba(255,255,255,0.18))",
    "box-shadow:var(--studio-glow, 0 12px 40px rgba(0,0,0,0.55))",
    "color:var(--studio-text-primary, #e2e8f0)",
    "font-size:12px",
    "font-family:'Microsoft YaHei UI',sans-serif",
    "display:none",
  ].join(";");

  const row = (label, el) => {
    const wrap = document.createElement("div");
    wrap.style.cssText = "display:flex;align-items:center;justify-content:space-between;margin:8px 0;gap:8px;";
    const lb = document.createElement("span");
    lb.textContent = label;
    lb.style.color = "var(--studio-text-secondary, #cbd5e1)";
    wrap.appendChild(lb);
    wrap.appendChild(el);
    return wrap;
  };

  const title = document.createElement("div");
  title.style.cssText = "font-size:14px;font-weight:700;margin-bottom:10px;display:flex;justify-content:space-between;align-items:center;";
  title.innerHTML = `<span>${blossom}工作台外观</span>`;
  const closeX = document.createElement("button");
  closeX.textContent = "✕";
  closeX.style.cssText = "background:none;border:none;color:var(--studio-text-secondary, #94a3b8);cursor:pointer;font-size:14px;";
  closeX.setAttribute("aria-label", "关闭外观设置");
  closeX.onclick = () => setDrawer(false);
  title.appendChild(closeX);
  drawer.appendChild(title);

  const enableChk = document.createElement("input");
  enableChk.type = "checkbox";
  enableChk.checked = state.enabled;
  enableChk.onchange = () => saveTheme({ enabled: enableChk.checked });
  drawer.appendChild(row("启用美化主题", enableChk));

  const presetSel = document.createElement("select");
  presetSel.style.cssText = "background:var(--studio-input-bg, #1e2230);color:var(--studio-text-primary, #fff);border:1px solid var(--studio-border, #3f4654);border-radius:6px;padding:3px 6px;font-size:12px;";
  for (const [k, v] of Object.entries(PRESETS)) {
    const opt = document.createElement("option");
    opt.value = k;
    opt.textContent = v.label;
    presetSel.appendChild(opt);
  }
  presetSel.value = state.preset;
  presetSel.onchange = () => {
    const p = PRESETS[presetSel.value];
    accentInput.value = p.accentColor;
    opacityRange.value = p.panelOpacity;
    blurRange.value = p.blurPx;
    saveTheme({
      preset: presetSel.value,
      accentColor: p.accentColor,
      panelOpacity: p.panelOpacity,
      blurPx: p.blurPx,
    });
  };
  drawer.appendChild(row("预设皮肤", presetSel));

  const accentInput = document.createElement("input");
  accentInput.type = "color";
  accentInput.value = state.accentColor;
  accentInput.style.cssText = "width:42px;height:24px;border:none;background:none;cursor:pointer;";
  accentInput.oninput = () => saveTheme({ accentColor: accentInput.value });
  drawer.appendChild(row("主题强调色", accentInput));

  const opacityRange = document.createElement("input");
  opacityRange.type = "range";
  opacityRange.min = "0.42";
  opacityRange.max = "0.96";
  opacityRange.step = "0.02";
  opacityRange.value = state.panelOpacity;
  opacityRange.style.width = "120px";
  opacityRange.oninput = () => saveTheme({ panelOpacity: parseFloat(opacityRange.value) });
  drawer.appendChild(row("面板不透明度", opacityRange));

  const blurRange = document.createElement("input");
  blurRange.type = "range";
  blurRange.min = "0";
  blurRange.max = "28";
  blurRange.step = "1";
  blurRange.value = state.blurPx;
  blurRange.style.width = "120px";
  blurRange.oninput = () => saveTheme({ blurPx: parseInt(blurRange.value, 10) });
  drawer.appendChild(row("毛玻璃模糊度", blurRange));

  const fontSel = document.createElement("select");
  fontSel.style.cssText = "background:var(--studio-input-bg, #1e2230);color:var(--studio-text-primary, #fff);border:1px solid var(--studio-border, #3f4654);border-radius:6px;padding:3px 6px;font-size:12px;";
  [
    ["default", "默认字体"],
    ["yahei", "微软雅黑"],
    ["modern", "现代无衬线"],
    ["mono", "等宽极客风"],
  ].forEach(([k, lb]) => {
    const o = document.createElement("option");
    o.value = k;
    o.textContent = lb;
    fontSel.appendChild(o);
  });
  fontSel.value = state.fontFamily;
  fontSel.onchange = () => saveTheme({ fontFamily: fontSel.value });
  drawer.appendChild(row("界面字体", fontSel));

  const bgHr = document.createElement("hr");
  bgHr.style.cssText = "border:none;border-top:1px solid var(--studio-border, rgba(255,255,255,0.1));margin:10px 0;";
  drawer.appendChild(bgHr);

  const bgBtns = document.createElement("div");
  bgBtns.style.cssText = "display:flex;gap:6px;margin-bottom:8px;";
  const fileInput = document.createElement("input");
  fileInput.type = "file";
  fileInput.accept = "image/png,image/jpeg,image/webp";
  fileInput.style.display = "none";
  fileInput.onchange = async () => {
    const file = fileInput.files?.[0];
    if (!file) return;
    const fd = new FormData();
    fd.append("file", file);
    const r = await api.fetchApi("/studio_theme/upload_bg", { method: "POST", body: fd });
    const d = await r.json();
    if (d?.ok) {
      state = { ...state, ...d.config };
      bgVersion = Date.now();
      applyTheme();
    }
    fileInput.value = "";
  };

  const uploadBtn = document.createElement("button");
  uploadBtn.textContent = "更换画布壁纸";
  uploadBtn.style.cssText = "flex:1;padding:6px;border-radius:6px;border:1px solid var(--studio-border-strong, #3f4654);background:var(--studio-selected-bg, #2b4c7e);color:var(--studio-text-primary, #fff);cursor:pointer;font-size:12px;";
  uploadBtn.onclick = () => fileInput.click();

  const clearBgBtn = document.createElement("button");
  clearBgBtn.textContent = "清除";
  clearBgBtn.style.cssText = "padding:6px 10px;border-radius:6px;border:1px solid rgba(248,113,113,0.35);background:rgba(127,29,29,0.55);color:#fecaca;cursor:pointer;font-size:12px;";
  clearBgBtn.onclick = async () => {
    const r = await api.fetchApi("/studio_theme/bg", { method: "DELETE" });
    const d = await r.json();
    if (d?.ok) {
      state = { ...state, ...d.config };
      applyTheme();
    }
  };
  bgBtns.appendChild(fileInput);
  bgBtns.appendChild(uploadBtn);
  bgBtns.appendChild(clearBgBtn);
  drawer.appendChild(bgBtns);

  const originalChk = document.createElement("input");
  originalChk.type = "checkbox";
  originalChk.checked = state.originalWallpaper;
  originalChk.onchange = () => saveTheme({ originalWallpaper: originalChk.checked });
  drawer.appendChild(row("使用原图壁纸（加载较慢）", originalChk));

  const dimRange = document.createElement("input");
  dimRange.type = "range";
  dimRange.min = "0.15";
  dimRange.max = "0.92";
  dimRange.step = "0.03";
  dimRange.value = state.bgDim;
  dimRange.style.width = "120px";
  dimRange.oninput = () => saveTheme({ bgDim: parseFloat(dimRange.value) });
  drawer.appendChild(row("壁纸压暗程度", dimRange));

  const bgBlurRange = document.createElement("input");
  bgBlurRange.type = "range";
  bgBlurRange.min = "0";
  bgBlurRange.max = "20";
  bgBlurRange.step = "1";
  bgBlurRange.value = state.bgBlurPx;
  bgBlurRange.style.width = "120px";
  bgBlurRange.oninput = () => saveTheme({ bgBlurPx: parseInt(bgBlurRange.value, 10) });
  drawer.appendChild(row("壁纸模糊度", bgBlurRange));

  const statsChk = document.createElement("input");
  statsChk.type = "checkbox";
  statsChk.checked = state.showStats;
  statsChk.onchange = () => saveTheme({ showStats: statsChk.checked });
  drawer.appendChild(row("显示显存/内存状态", statsChk));

  const clientRow = document.createElement("div");
  clientRow.style.cssText = "display:flex;gap:6px;margin-top:10px;padding-top:10px;border-top:1px solid var(--studio-border, rgba(255,255,255,0.1));";

  const openOutBtn = document.createElement("button");
  openOutBtn.textContent = "打开输出目录";
  openOutBtn.title = "打开 output 输出目录";
  openOutBtn.style.cssText = "flex:1;padding:6px;border-radius:6px;border:1px solid var(--studio-border, #3f4654);background:var(--studio-input-bg, #262b38);color:var(--studio-text-primary, #e2e8f0);cursor:pointer;font-size:12px;";
  openOutBtn.onclick = () => {
    if (window.pywebview?.api?.open_output_folder) {
      window.pywebview.api.open_output_folder();
    } else {
      alert("提示：通过桌面「Sakura Studio」客户端启动后可一键打开本地目录。");
    }
  };

  const reloadBtn = document.createElement("button");
  reloadBtn.textContent = "刷新";
  reloadBtn.title = "刷新客户端界面";
  reloadBtn.style.cssText = "padding:6px 10px;border-radius:6px;border:1px solid var(--studio-border, #3f4654);background:var(--studio-input-bg, #262b38);color:var(--studio-text-primary, #e2e8f0);cursor:pointer;font-size:12px;";
  reloadBtn.onclick = () => window.location.reload();

  const resetBtn = document.createElement("button");
  resetBtn.textContent = "默认";
  resetBtn.style.cssText = "padding:6px 10px;border-radius:6px;border:1px solid var(--studio-border, #3f4654);background:var(--studio-input-bg, #262b38);color:var(--studio-text-secondary, #cbd5e1);cursor:pointer;font-size:12px;";
  resetBtn.onclick = () => {
    const def = {
      enabled: true,
      preset: "anime_glass",
      accentColor: "#f472b6",
      panelOpacity: 0.72,
      blurPx: 18,
      bgDim: 0.58,
      bgBlurPx: 4,
      originalWallpaper: false,
      fontFamily: "default",
      showStats: true,
    };
    enableChk.checked = true;
    presetSel.value = def.preset;
    accentInput.value = def.accentColor;
    opacityRange.value = def.panelOpacity;
    blurRange.value = def.blurPx;
    dimRange.value = def.bgDim;
    originalChk.checked = def.originalWallpaper;
    bgBlurRange.value = def.bgBlurPx;
    fontSel.value = def.fontFamily;
    statsChk.checked = true;
    saveTheme(def);
  };
  clientRow.appendChild(openOutBtn);
  clientRow.appendChild(reloadBtn);
  clientRow.appendChild(resetBtn);
  drawer.appendChild(clientRow);

  document.body.appendChild(drawer);

  function setDrawer(open) {
    drawer.style.display = open ? "block" : "none";
    toggleBtn.setAttribute("aria-expanded", String(open));
  }
  toggleBtn.onclick = () => setDrawer(drawer.style.display === "none");
  document.addEventListener("pointerdown", e => {
    if (drawer.style.display !== "none" && !drawer.contains(e.target) && !dock.contains(e.target)) setDrawer(false);
  }, true);
  document.addEventListener("keydown", e => {
    if (e.key === "Escape" && drawer.style.display !== "none") setDrawer(false);
  });
  for (const input of drawer.querySelectorAll('input[type="range"]')) {
    const value = document.createElement("output");
    input.setAttribute("aria-label", input.previousElementSibling.textContent);
    const render = () => value.textContent = Number(input.max) <= 1 ? Math.round(input.value * 100) + "%" : input.value + " px";
    input.after(value);
    input.addEventListener("input", render);
    presetSel.addEventListener("change", render);
    resetBtn.addEventListener("click", render);
    render();
  }
}

app.registerExtension({
  name: "ComfyUI.StudioTheme",

  async setup() {
    try {
      const r = await api.fetchApi("/studio_theme/config");
      if (r.ok) {
        const cfg = await r.json();
        state = { ...state, ...cfg };
      }
    } catch {}

    buildFloatingUI();
    applyTheme();
    document.addEventListener("visibilitychange", refreshStats);

    setTimeout(applyCanvasTransparency, 800);
    setTimeout(applyCanvasTransparency, 2500);
  },
});
