import "./style.css";
import { app } from "./app";
import { checkKtx2Assets, configureKtx2, reportDecoderFailure } from "./ktx2";
import { checkMeshoptAssets, configureMeshopt, reportMeshoptFailure } from "./meshopt";
import { logHistory, notify, onLog } from "./notify";
import { createInspectorDock } from "./inspector";
import { Logger } from "@babylonjs/core/Misc/logger";
import {
  applySettingsText,
  loadSettings,
  onSettingsChange,
  saveSettings,
  setLanguage,
  settingsToJson,
  getRecentDirs,
  inspectorOpenPref,
  setInspectorOpenPref,
  themeMode,
  toggleTheme,
} from "./settings";
import { lang, onLang, setLang, t } from "./i18n";
import { clear, el, fmtBytes, fmtCompact, statChip, basename } from "./ui";
import type { StatChip } from "./ui";
import { mountViewer } from "./tabs/viewer";
import { mountOptimize } from "./tabs/optimize";
import { mountTextures } from "./tabs/textures";
import { mountSettings } from "./tabs/settings";
import type { TabHandle } from "./tabs/types";
import { errMessage } from "./guards";

configureKtx2();
configureMeshopt();
surfaceDecoderFailures();

/**
 * Babylon reports texture/environment decode failures through `Logger` only —
 * the material then renders with its factor colour and nothing tells the user.
 * Mirror those entries into the toast + status bar.
 */
function surfaceDecoderFailures(): void {
  const previous = Logger.OnNewCacheEntry;
  Logger.OnNewCacheEntry = (entry: string) => {
    previous?.(entry);
    if (
      !/failed to load ktx2|missing ktx identifier|failed to load texture|unable to load (?:image|texture|environment)|not found in the scene|error while trying to load/i.test(
        entry,
      )
    ) {
      return;
    }
    const text = entry
      .replace(/<[^>]*>/g, " ")
      .replace(/\s+/g, " ")
      .trim();
    reportDecoderFailure(text.slice(0, 240));
  };
}

type TabId = "viewer" | "optimize" | "textures" | "settings";

const TAB_DEFS: Array<{ id: TabId; key: string; mount: () => TabHandle }> = [
  { id: "viewer", key: "topbar.viewer", mount: mountViewer },
  { id: "optimize", key: "topbar.optimize", mount: mountOptimize },
  { id: "textures", key: "topbar.textures", mount: mountTextures },
  { id: "settings", key: "topbar.settings", mount: mountSettings },
];

/* ---------------------------------------------------------------- shell DOM */

const tabBar = el("nav", { class: "tabs" });
const content = el("main", { class: "content" });
const banner = el("div", { class: "banner" });
const modePill = el("span", { class: "pill" });

const openBtn = el("button", {
  class: "primary",
  text: t("topbar.open"),
  title: t("topbar.openTitle"),
  onclick: () => void app.pickAndOpen(),
});

/* Split affordance: main button opens at the most recent dir, ▾ lists recents. */
const caretBtn = el("button", {
  class: "primary caret",
  text: "▾",
  title: t("topbar.openCaret"),
  ["aria-label"]: t("topbar.openCaret"),
  onclick: (ev: Event) => {
    ev.stopPropagation();
    void toggleRecentMenu();
  },
});
const openSplit = el("div", { class: "open-split" }, openBtn, caretBtn);
const recentMenu = el("div", { class: "recent-menu" });
recentMenu.hidden = true;

function closeRecentMenu(): void {
  recentMenu.hidden = true;
  clear(recentMenu);
}

/** Bumped on every renderRecentMenu: stale listDir replies drop out. */
let recentMenuGen = 0;

async function toggleRecentMenu(): Promise<void> {
  if (!recentMenu.hidden) {
    closeRecentMenu();
    return;
  }
  await renderRecentMenu();
  recentMenu.hidden = false;
}

async function renderRecentMenu(): Promise<void> {
  clear(recentMenu);
  const openFolderBtn = el("button", {
    class: "recent-dir font-bold",
    text: `📁 ${t("topbar.openFolder")}`,
    onclick: (ev: Event) => {
      ev.stopPropagation();
      closeRecentMenu();
      void app.pickFolderAndOpen();
    },
  });
  recentMenu.append(openFolderBtn);

  // Generation counter: a re-render replaces every row, so a late listDir
  // reply from a previous generation must not append to a detached node.
  const gen = ++recentMenuGen;
  const dirs = getRecentDirs();
  if (dirs.length === 0) {
    recentMenu.append(el("div", { class: "recent-empty", text: t("topbar.noRecentDirs") }));
    return;
  }
  for (const dir of dirs) {
    const row = el("button", {
      class: "recent-dir",
      text: basename(dir),
      title: dir,
    });
    const filesHost = el("div", { class: "recent-files" });
    filesHost.hidden = true;
    let loaded = false;
    let loading = false;
    row.addEventListener("click", (ev) => {
      ev.stopPropagation();
      if (!filesHost.hidden) {
        filesHost.hidden = true;
        return;
      }
      // Collapse the other dirs' lists.
      for (const other of Array.from(recentMenu.querySelectorAll(".recent-files"))) {
        (other as HTMLElement).hidden = true;
      }
      filesHost.hidden = false;
      if (loaded || loading) return;
      loading = true;
      clear(filesHost);
      filesHost.append(el("div", { class: "recent-loading", text: t("topbar.recentLoading") }));
      void app.bridge
        .listDir(dir)
        .then((entries) => {
          if (gen !== recentMenuGen || !filesHost.isConnected) return; // stale render
          loading = false;
          loaded = true;
          clear(filesHost);
          const models = entries
            .filter((p) => /\.(glb|gltf)$/i.test(p))
            .sort((a, b) => a.localeCompare(b))
            .slice(0, 12);
          if (models.length === 0) {
            filesHost.append(el("div", { class: "recent-empty", text: t("topbar.noModelsInDir") }));
            return;
          }
          for (const file of models) {
            filesHost.append(
              el("button", {
                class: "recent-file",
                text: basename(file),
                title: file,
                onclick: (ev2: Event) => {
                  ev2.stopPropagation();
                  closeRecentMenu();
                  app.openSource(file);
                },
              }),
            );
          }
        })
        .catch((err) => {
          if (gen !== recentMenuGen || !filesHost.isConnected) return; // stale render
          loading = false;
          loaded = false;
          clear(filesHost);
          filesHost.append(el("div", { class: "recent-empty", text: t("topbar.noModelsInDir") }));
          console.error("listDir failed:", err);
          notify(t("toast.openFailed", { message: errMessage(err) }), "error");
        });
    });
    recentMenu.append(el("div", { class: "recent-group" }, row, filesHost));
  }
}

document.addEventListener("click", (ev) => {
  if (recentMenu.hidden) return;
  const target = ev.target as Node | null;
  if (target && (recentMenu.contains(target) || caretBtn.contains(target))) return;
  closeRecentMenu();
});
document.addEventListener("keydown", (ev) => {
  if (ev.key === "Escape" && !recentMenu.hidden) closeRecentMenu();
});

/* -------------------------------------------------- drag & drop to open */

function isModelName(name: string): boolean {
  return /\.(glb|gltf)$/i.test(name);
}

function isImageName(name: string): boolean {
  return /\.(png|jpg|jpeg|webp|ktx2)$/i.test(name);
}

function bytesToB64(bytes: Uint8Array): string {
  let bin = "";
  const CHUNK = 0x8000;
  for (let i = 0; i < bytes.length; i += CHUNK) {
    bin += String.fromCharCode(...bytes.subarray(i, i + CHUNK));
  }
  return btoa(bin);
}

const dropOverlay = el(
  "div",
  { class: "drop-overlay" },
  el("span", { text: t("drop.dropToOpen") }),
);
dropOverlay.hidden = true;
let dragDepth = 0;

function hasFilesTransfer(ev: DragEvent): boolean {
  const types = ev.dataTransfer?.types;
  if (!types) return false;
  for (let i = 0; i < types.length; i++) {
    if (types[i] === "Files") return true;
  }
  return false;
}

window.addEventListener("dragenter", (ev) => {
  if (!hasFilesTransfer(ev)) return;
  ev.preventDefault();
  dragDepth++;
  dropOverlay.hidden = false;
  const label = dropOverlay.querySelector("span");
  if (label) label.textContent = t("drop.dropToOpen");
});
window.addEventListener("dragover", (ev) => {
  if (!hasFilesTransfer(ev)) return;
  ev.preventDefault();
  if (ev.dataTransfer) ev.dataTransfer.dropEffect = "copy";
});
window.addEventListener("dragleave", (ev) => {
  if (!hasFilesTransfer(ev)) return;
  dragDepth = Math.max(0, dragDepth - 1);
  if (dragDepth === 0) dropOverlay.hidden = true;
});

async function scanEntry(entry: any, outFiles: File[]): Promise<void> {
  if (entry.isFile) {
    const file = await new Promise<File>((resolve, reject) => entry.file(resolve, reject));
    if (isModelName(file.name) || isImageName(file.name)) {
      outFiles.push(file);
    }
  } else if (entry.isDirectory) {
    const reader = entry.createReader();
    const readBatch = (): Promise<any[]> =>
      new Promise((resolve, reject) => reader.readEntries(resolve, reject));
    let batch: any[];
    do {
      batch = await readBatch();
      for (const child of batch) {
        await scanEntry(child, outFiles);
      }
    } while (batch && batch.length > 0);
  }
}

window.addEventListener("drop", async (ev) => {
  if (!hasFilesTransfer(ev)) {
    dragDepth = 0;
    dropOverlay.hidden = true;
    return;
  }
  ev.preventDefault();
  dragDepth = 0;
  dropOverlay.hidden = true;

  const items = ev.dataTransfer?.items;
  const filesList = ev.dataTransfer?.files;
  const collected: File[] = [];

  if (items && items.length > 0) {
    const entries: any[] = [];
    for (let i = 0; i < items.length; i++) {
      const entry = (items[i] as any).webkitGetAsEntry?.();
      if (entry) entries.push(entry);
    }
    if (entries.length > 0) {
      for (const entry of entries) {
        await scanEntry(entry, collected);
      }
    }
  }

  if (collected.length === 0 && filesList && filesList.length > 0) {
    for (let i = 0; i < filesList.length; i++) {
      const f = filesList[i];
      if (isModelName(f.name) || isImageName(f.name)) {
        collected.push(f);
      }
    }
  }

  if (collected.length === 0) {
    if (filesList && filesList.length > 0) {
      notify(t("drop.badExt", { name: filesList[0].name }), "error");
    }
    return;
  }

  const modelFile = collected.find((f) => isModelName(f.name));
  const imageFiles = collected.filter((f) => isImageName(f.name));

  if (modelFile && imageFiles.length === 0) {
    void handleDroppedFile(modelFile);
    return;
  }

  if (imageFiles.length > 0) {
    void handleDroppedImages(imageFiles);
    return;
  }

  if (modelFile) {
    void handleDroppedFile(modelFile);
  }
});

async function handleDroppedImages(files: File[]): Promise<void> {
  const count = files.length;
  notify(t("drop.openingTextures", { count: String(count) }), "info");

  try {
    let totalSize = 0;
    for (const f of files) totalSize += f.size;
    if (totalSize > 128 * 1024 * 1024) {
      notify(t("drop.failed", { message: `Total size too large (${fmtBytes(totalSize)})` }), "error");
      return;
    }

    const payload: Array<{ name: string; b64: string }> = [];
    for (const f of files) {
      const buf = await f.arrayBuffer();
      payload.push({
        name: f.name,
        b64: bytesToB64(new Uint8Array(buf)),
      });
    }

    const res = await app.bridge.dropTextures(payload);
    if (!res.path) return;
    app.openSource(res.path);
    selectTab("textures");
  } catch (err) {
    notify(t("drop.failed", { message: errMessage(err) }), "error");
  }
}

async function handleDroppedFile(file: File): Promise<void> {
  if (!isModelName(file.name)) {
    notify(t("drop.badExt", { name: file.name }), "error");
    return;
  }
  // The whole file is base64-encoded into one host string: refuse absurdly
  // large drops instead of ballooning the message (~4/3 of the file).
  if (file.size > 64 * 1024 * 1024) {
    notify(t("drop.failed", { message: `${file.name} (${fmtBytes(file.size)})` }), "error");
    return;
  }
  let slowTimer: ReturnType<typeof setTimeout> | null = setTimeout(() => {
    slowTimer = null;
    notify(t("drop.opening", { name: file.name }), "info");
  }, 300);
  try {
    const buf = await file.arrayBuffer();
    const b64 = bytesToB64(new Uint8Array(buf));
    const res = await app.bridge.dropFile(file.name, b64);
    if (!res.path) return; // cancel-ish
    app.openSource(res.path);
  } catch (err) {
    notify(t("drop.failed", { message: errMessage(err) }), "error");
  } finally {
    if (slowTimer) {
      clearTimeout(slowTimer);
      slowTimer = null;
    }
  }
}

/**
 * The inspector belongs to the Viewer scene and renders inline in its canvas
 * pane (explorer LEFT, canvas CENTER, properties RIGHT — one container, one
 * shared selection).
 *
 * Session policy: closed by default; leaving the Viewer tab hides it but
 * remembers that it was open, and returning re-opens it. Leaving it closed
 * stays closed. The persisted `viewer.inspector_open` preference (default
 * false) decides whether a fresh model load auto-opens it; every manual ⌘I
 * toggle rewrites the preference.
 */
const inspectorDock = createInspectorDock(() => syncInspectorChrome());
/** The inspector was open when the user left the Viewer tab (session-only). */
let leftWithOpen = false;
/** A tab return is waiting for the scene/load to re-open against. */
let pendingReopen = false;

const inspectorBtn = el("button", {
  class: "small",
  text: t("topbar.inspector"),
  title: t("topbar.inspectorTitle"),
  onclick: () => void toggleInspector(),
});

const themeBtn = el("button", {
  class: "small theme-toggle",
  text: "☾",
  title: t("topbar.themeToLight"),
  onclick: () => toggleTheme(),
});

/** Segmented EN | RU switch, sitting next to the theme quick-toggle. */
const langEnBtn = el("button", {
  class: "small",
  text: "EN",
  title: "English",
  onclick: () => switchLanguage("en"),
});
const langRuBtn = el("button", {
  class: "small",
  text: "RU",
  title: "Русский",
  onclick: () => switchLanguage("ru"),
});
const langSwitch = el("div", { class: "segmented lang-switch" }, langEnBtn, langRuBtn);

function switchLanguage(next: "en" | "ru"): void {
  if (lang() === next) return;
  setLang(next);
  setLanguage(next);
}

function syncLangSwitch(): void {
  const active = lang();
  langEnBtn.classList.toggle("active", active === "en");
  langRuBtn.classList.toggle("active", active === "ru");
}

function syncThemeButton(): void {
  const light = themeMode() === "light";
  themeBtn.textContent = light ? "☀" : "☾";
  themeBtn.title = light ? t("topbar.themeToDark") : t("topbar.themeToLight");
  themeBtn.setAttribute("aria-label", themeBtn.title);
}

onSettingsChange(syncThemeButton);
onLang(() => {
  syncThemeButton();
  syncLangSwitch();
  openBtn.textContent = t("topbar.open");
  openBtn.title = t("topbar.openTitle");
  caretBtn.title = t("topbar.openCaret");
  caretBtn.setAttribute("aria-label", t("topbar.openCaret"));
  if (!recentMenu.hidden) void renderRecentMenu();
  inspectorBtn.textContent = t("topbar.inspector");
  inspectorBtn.title = t("topbar.inspectorTitle");
  infoBtn.title = t("topbar.recent");
  popoverTitle.textContent = t("topbar.recent");
  popoverCount.textContent = t("topbar.last20");
  for (const btn of Array.from(tabBar.children)) {
    const def = TAB_DEFS.find((d) => d.id === (btn as HTMLElement).dataset.tab);
    if (def) btn.textContent = t(def.key);
  }
  renderBanner();
  renderLog();
});
syncThemeButton();
syncLangSwitch();

function syncInspectorChrome(): void {
  const open = inspectorDock.isOpen;
  inspectorBtn.classList.toggle("active", open);
  appRoot?.classList.toggle("inspector-open", open);
}

async function toggleInspector(): Promise<void> {
  if (!app.viewer?.scene) {
    // Nothing rendered yet: point at the Viewer tab; the toggle below then
    // reports that a model is needed.
    selectTab("viewer");
  }
  const scene = app.viewer?.scene ?? null;
  // The inspector lazy-loads its bundle: show the busy state so a second
  // click during the import isn't silently swallowed.
  inspectorBtn.disabled = true;
  inspectorBtn.setAttribute("aria-busy", "true");
  try {
    await inspectorDock.toggle(scene);
    // A manual toggle is an explicit preference: persist it (a no-scene toggle
    // only reports the missing model and must not clobber the stored value).
    if (scene) setInspectorOpenPref(inspectorDock.isOpen);
  } finally {
    inspectorBtn.disabled = false;
    inspectorBtn.removeAttribute("aria-busy");
    syncInspectorChrome();
  }
}

const status = {
  fps: statChip("FPS"),
  tris: statChip("TRIS"),
  draws: statChip("DRAWS"),
  meshes: statChip("MESH"),
  materials: statChip("MAT"),
  textures: statChip("TEX"),
  vram: statChip("VRAM"),
  disk: statChip("DISK"),
};

const statusMetrics = el(
  "div",
  { class: "status-metrics" },
  status.fps.el,
  status.tris.el,
  status.draws.el,
  status.meshes.el,
  status.materials.el,
  status.textures.el,
  status.vram.el,
  status.disk.el,
);

status.vram.el.dataset.chip = "vram";
status.disk.el.dataset.chip = "disk";

/* ------------------------------------------------ statusbar: log popover */

const logList = el("div", { class: "log-list" });
const popoverTitle = el("span", { text: t("topbar.recent") });
const popoverCount = el("span", { class: "muted mono", text: t("topbar.last20") });
const logPopover = el(
  "div",
  { class: "status-popover", title: t("topbar.recent") },
  el("div", { class: "popover-head" }, popoverTitle, popoverCount),
  logList,
);
logPopover.hidden = true;

function renderLog(): void {
  clear(logList);
  const entries = logHistory();
  if (entries.length === 0) {
    logList.append(el("div", { class: "empty", text: t("topbar.noMessages") }));
    return;
  }
  logList.append(
    ...entries
      .slice()
      .reverse()
      .map((entry) =>
        el(
          "div",
          { class: `log-entry ${entry.kind}` },
          el("span", {
            class: "ts mono",
            text: new Date(entry.at).toLocaleTimeString("en-GB", { hour12: false }),
          }),
          el("span", { class: "msg", text: entry.message }),
        ),
      ),
  );
}
renderLog();

const infoBtn = el("button", {
  class: "status-info",
  text: "ⓘ",
  title: t("topbar.recent"),
  onclick: (ev: Event) => {
    ev.stopPropagation();
    logPopover.hidden = !logPopover.hidden;
    if (!logPopover.hidden) renderLog();
  },
});

document.addEventListener("click", (ev) => {
  if (logPopover.hidden) return;
  const target = ev.target as Node | null;
  if (target && (logPopover.contains(target) || infoBtn.contains(target))) return;
  logPopover.hidden = true;
});

onLog((message, kind) => {
  infoBtn.classList.toggle("has-error", kind === "error");
  infoBtn.title =
    kind === "error" ? t("topbar.errorMsg", { message }) : t("topbar.lastMsg", { message });
  if (!logPopover.hidden) renderLog();
});

const appRoot = el("div", { id: "app" });
appRoot.append(
  el(
    "header",
    { class: "topbar" },
    el("span", { class: "brand", text: "assetty" }),
    tabBar,
    el("div", { class: "topbar-actions" }, modePill, langSwitch, themeBtn, inspectorBtn, openSplit),
  ),
  banner,
  content,
  el(
    "footer",
    { class: "statusbar" },
    statusMetrics,
    el("span", { class: "status-spacer" }),
    infoBtn,
    logPopover,
  ),
);
document.body.append(appRoot);
appRoot.append(recentMenu);
document.body.append(dropOverlay);

/* ------------------------------------------------------------------ banner */

function renderBanner(): void {
  clear(banner);
  banner.classList.toggle("show", !app.bridge.live);
  if (!app.bridge.live) {
    banner.append(
      el("strong", { text: t("topbar.demoTitle") }),
      el("span", { text: t("topbar.demoBody1") }),
      el("code", { text: "assetty-app" }),
      el("span", { text: t("topbar.demoBody2") }),
      el("code", { text: "zig build run" }),
      el("span", { text: t("topbar.demoBody3") }),
    );
    modePill.classList.add("demo");
    modePill.textContent = t("topbar.demoPill");
  } else {
    modePill.textContent = app.bridge.source;
  }
}

renderBanner();

/* -------------------------------------------------------------------- tabs */

const handles = new Map<TabId, TabHandle>();
let activeTab: TabId | null = null;

function selectTab(id: TabId): void {
  if (activeTab === id) return;
  const def = TAB_DEFS.find((t) => t.id === id);
  if (!def) return;
  activeTab = id;
  for (const btn of Array.from(tabBar.children)) {
    btn.classList.toggle("active", (btn as HTMLElement).dataset.tab === id);
  }
  let handle = handles.get(id);
  if (!handle) {
    try {
      handle = def.mount();
      handles.set(id, handle);
      content.append(handle.el);
    } catch (err) {
      content.append(
        el("div", {
          class: "empty",
          text: t("topbar.mountFailed", { id, message: errMessage(err) }),
        }),
      );
      return;
    }
  }
  for (const [tid, other] of handles) {
    if (tid !== id) {
      other.el.style.display = "none";
      other.deactivate?.();
    }
  }
  handle.el.style.display = "";
  handle.activate();
  if (id !== "viewer") {
    pendingReopen = false;
    if (inspectorDock.isOpen) {
      // The inspector belongs to the Viewer scene: leaving the tab hides it,
      // but returning re-opens the same config (tracked by `leftWithOpen`).
      leftWithOpen = true;
      void inspectorDock.hide().then(() => syncInspectorChrome());
    }
  } else if (leftWithOpen) {
    // Back on the Viewer tab with the inspector left open: re-open now when
    // the scene is already there, else wait for the load to finish (the
    // viewer-loaded hook below consumes `pendingReopen`).
    leftWithOpen = false;
    pendingReopen = true;
    const scene = app.viewer?.scene ?? null;
    if (scene) {
      pendingReopen = false;
      void inspectorDock.show(scene).then(() => syncInspectorChrome());
    }
  }
}

for (const def of TAB_DEFS) {
  tabBar.append(
    el("button", {
      class: "tab",
      dataset: { tab: def.id },
      text: t(def.key),
      onclick: () => selectTab(def.id),
    }),
  );
}

// Cross-tab navigation (e.g. Optimize → "Edit in Textures tab").
window.addEventListener("assetty:select-tab", (ev) => {
  const id = (ev as CustomEvent).detail as TabId;
  if (TAB_DEFS.some((t) => t.id === id)) selectTab(id);
});

// A ViewerScene is going away (Viewer tab dispose, Optimize pane teardown):
// drop the inspector binding first so its token never keeps a disposed scene
// alive. The event carries the scene; only the bound one detaches.
window.addEventListener("assetty:scene-disposing", (ev) => {
  const scene = (ev as CustomEvent).detail?.scene ?? null;
  if (scene && inspectorDock.boundScene === scene) {
    void inspectorDock.detach().then(() => syncInspectorChrome());
  }
});

// The Viewer tab dispatches this after a model loads successfully (failed
// and demo loads don't). A fresh load opens the inspector only when the
// stored preference says so — or when a tab return is waiting for the scene.
// (An already-open inspector, e.g. across a discard reload on the same
// scene, simply stays bound and refreshes.)
window.addEventListener("assetty:viewer-loaded", () => {
  if (activeTab !== "viewer" || inspectorDock.isOpen) {
    pendingReopen = false;
    return;
  }
  const scene = app.viewer?.scene ?? null;
  if (!scene) return;
  if (pendingReopen || inspectorOpenPref()) {
    pendingReopen = false;
    void inspectorDock.show(scene).then(() => syncInspectorChrome());
  }
});

/* ---------------------------------------------------------------- status bar */

const updateStatusBar = (): void => {
  const set = (chip: StatChip, value: string): void => {
    if (chip.value.textContent !== value) chip.value.textContent = value;
  };
  const viewer = app.viewer;
  if (!viewer || !viewer.hasModel) {
    // Empty scene: engine-only numbers (0 FPS, phantom BRDF-LUT textures
    // kept across clearScene) would read as garbage — show placeholders.
    set(status.fps, "—");
    set(status.tris, "—");
    set(status.draws, "—");
    set(status.meshes, "—");
    set(status.materials, "—");
    set(status.textures, "—");
  } else {
    const s = viewer.getStats();
    set(status.fps, s.fps.toFixed(0));
    set(status.tris, fmtCompact(s.triangles));
    set(status.draws, fmtCompact(s.drawCalls));
    set(status.meshes, fmtCompact(s.meshes));
    set(status.materials, fmtCompact(s.materials));
    set(status.textures, fmtCompact(s.textures));
  }
  const info = app.info;
  set(status.vram, info ? fmtBytes(info.vram.total_est) : "—");
  set(status.disk, info ? fmtBytes(info.disk.total) : "—");
};

setInterval(() => {
  // A hidden page produces no frames; skip the stat sweep so the JS thread
  // can sleep (status bar repaints on the next visible tick anyway).
  if (document.hidden) return;
  updateStatusBar();
}, 500);
updateStatusBar();

app.on("source", () => updateStatusBar());
app.on("view", () => updateStatusBar());
app.on("path", () => updateStatusBar());
app.on("context", () => updateStatusBar());

/* ------------------------------------------------------------------- boot */

// Apply the persisted theme + optimize defaults before the first tab mounts.
const settingsReady = loadSettings();
// i18n sets <html lang> on setLang, but the first paint happens before the
// settings round-trip resolves: pin it now so RU users get `ru` immediately.
document.documentElement.lang = lang();

selectTab("viewer");

// Queueing on the host preserves cold-start Finder requests until settings
// and the page are ready. Polls never overlap; hidden apps still accept Dock
// opens. Only the final document of a multi-selection is shown in this viewer.
if (app.bridge.live) {
  let readingOpenFiles = false;
  const readOpenFiles = async (): Promise<void> => {
    if (readingOpenFiles) return;
    readingOpenFiles = true;
    try {
      await settingsReady;
      const paths = await app.bridge.pendingOpenFiles();
      const path = paths.at(-1);
      if (path) {
        app.openSource(path);
        selectTab("viewer");
      }
    } catch {
      // Older hosts may not expose native document opens; Open… still works.
    } finally {
      readingOpenFiles = false;
    }
  };
  void readOpenFiles();
  const openFilesTimer = window.setInterval(() => {
    // Dock/menu opens queue on the host; no need to poll while hidden — the
    // visibility listener below drains the queue as soon as we show again.
    if (document.hidden) return;
    void readOpenFiles();
  }, 750);
  document.addEventListener("visibilitychange", () => {
    if (!document.hidden) void readOpenFiles();
  });
  window.addEventListener("pagehide", () => window.clearInterval(openFilesTimer), { once: true });
}

window.addEventListener("keydown", (ev) => {
  if ((ev.metaKey || ev.ctrlKey) && ev.key.toLowerCase() === "o") {
    ev.preventDefault();
    void app.pickAndOpen();
  }
  if ((ev.metaKey || ev.ctrlKey) && ev.key.toLowerCase() === "i") {
    ev.preventDefault();
    void toggleInspector();
  }
});

/* ------------------------------------------------------- diagnostics boot */

void checkKtx2Assets().then((missing) => {
  if (missing.length > 0) {
    notify(t("topbar.ktx2Missing", { list: missing.join(", ") }), "error", 9000);
  }
});

void checkMeshoptAssets().then((missing) => {
  if (missing.length > 0) {
    reportMeshoptFailure(`meshopt decoder missing: ${missing.join(", ")}`);
  }
});

/** Debug hook: lets the host (and headless checks) inspect the live scene. */
(window as unknown as Record<string, unknown>)["__assetty"] = {
  app,
  toggleInspector,
  inspectorDock,
  scene: () => app.viewer?.scene ?? null,
  textures: () => app.viewer?.textureDiagnostics() ?? [],
  environmentReady: () => app.viewer?.environmentReady ?? false,
  // Settings surface for headless checks (theme + JSON round-trip).
  selectTab,
  theme: () => themeMode(),
  toggleTheme,
  lang: () => lang(),
  setLang: (next: "en" | "ru") => switchLanguage(next),
  inspectorPref: () => inspectorOpenPref(),
  inspectorWasOpenOnLeave: () => leftWithOpen,
  settings: () => settingsToJson(),
  applySettingsText,
  saveSettings,
  loadSettings,
};
