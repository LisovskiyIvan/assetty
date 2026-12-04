import { app } from "../app";
import { buildOptimizeForm, closeFieldHelp } from "../optimizeForm";
import { bindI18n, onLang, t } from "../i18n";
import {
  applySettingsText,
  getSettings,
  languageMode,
  onSettingsChange,
  onSettingsStatus,
  reloadSettings,
  saveSettings,
  setLanguage,
  settingsToJson,
  setTheme,
  themeMode,
  updateSettings,
} from "../settings";
import type { Language, SettingsStatus, ThemeMode } from "../settings";
import { clear, el } from "../ui";
import type { PresetEntry } from "../bridge";
import type { TabHandle } from "./types";
import { errMessage } from "../guards";

/**
 * Settings tab: a UI-first editor for `assetty.settings.json`.
 *
 * - theme / language and the optimize step defaults apply in-app on every
 *   change and are debounce-saved (500 ms) through `settingsSave(text)`;
 * - the JSON textarea is the escape hatch: "Apply JSON" parses the whole file,
 *   clamps numbers to their UI ranges and reports errors inline;
 * - "Reload from file" re-reads `settingsLoad()` and replaces the live state.
 *
 * The schema itself is documented at the top of `src/settings.ts`.
 */

const THEME_LABELS: Array<[ThemeMode, string]> = [
  ["dark", "dark"],
  ["light", "light"],
];

const LANG_LABELS: Array<[Language, string]> = [
  ["en", "EN"],
  ["ru", "RU"],
];

function schemaSample(): string {
  return `{
  "theme": "dark",
  "language": "en",
  "recent_dirs": ["/models", "/downloads"],
  "viewer": { "inspector_open": false },
  "optimize": {
    "steps": {
      "prune":    { "enabled": true, "unused_nodes": true,
                    "unused_materials": true, "unused_textures": true,
                    "animations": true },
      "dedup":    { "enabled": true, "accessors": true,
                    "meshes": true, "materials": true },
      "weld":     { "enabled": true, "tolerance": 0 },
      "join":     { "enabled": true },
      "textures": { "enabled": true, "format": "auto",
                    "quality": 128, "max_size": 0, "generate_mips": true,
                    "supercompression": "none",
                    "apply_rules": false, "reencode_ktx2": false, "rules": [] },
      "quantize": { "enabled": true, "position_bits": 14,
                    "uv_bits": 12, "normal_oct": true },
      "simplify": { "enabled": false, "target_ratio": 0.5,
                    "error_tolerance": 0.001, "aggressive": false,
                    "lock_borders": true, "use_attributes": false,
                    "weight_normal": 1, "weight_uv": 1 },
      "compress": { "enabled": false },
      "animops":  { "enabled": false, "remove_constant_tracks": true,
                    "epsilon": 0.00001 }
    },
    "per_model": {
      "<sourcePath>": { "textures": { "overrides": [
        { "image": 2, "format": "uastc", "quality": 200,
          "max_size": 512, "generate_mips": true },
        { "image": 5, "skip": true }
      ] } }
    }
  }
}
`;
}

function statusText(status: SettingsStatus): string {
  switch (status.state) {
    case "loading":
      return t("set.stLoading");
    case "saving":
      return t("set.stSaving");
    case "saved":
      if (status.message === "reloaded from file") return t("set.stReloaded");
      if (status.message === "up-to-date") return t("set.stUpToDate");
      return t("set.stSaved");
    case "error":
      return t("set.stError", { message: status.message ?? t("set.stSaveFail") });
    default:
      return "";
  }
}

export function mountSettings(): TabHandle {
  const root = el("div", { class: "tab-body wide-side" });
  const main = el("div", { class: "tab-main" });
  const scroll = el("div", { class: "settings-scroll" });

  const headLabel = el("span", { i18n: "set.title" });
  const headFile = el("span", { class: "muted mono", i18n: "set.file" });
  const head = el("div", { class: "panel-head" }, headLabel, headFile);
  const infoText = el("span", { i18n: "set.info" });
  const infoSchema = el("span", {
    class: "mono",
    text: "{ theme, language, recent_dirs, viewer: { inspector_open }, optimize: { steps: { prune, dedup, weld, join, textures, quantize, simplify, compress, animops }, per_model: { <sourcePath>: { textures: { overrides } } } } }",
  });
  const info = el("div", { class: "hint settings-info" }, infoText, infoSchema);

  /* ---------------------------------------------------------------- update */

  type UpdView =
    | { kind: "idle" }
    | { kind: "checking" }
    | { kind: "uptodate"; version: string }
    | { kind: "available"; version: string }
    | { kind: "updating" }
    | { kind: "restarting"; manual: boolean; version: string }
    | { kind: "error"; message: string };

  const updHead = el("span", { i18n: "upd.title" });
  const updVersion = el("div", { class: "hint" });
  const updStatus = el("div", { class: "hint", role: "status" });
  const updNotes = el("div", { class: "hint mono", style: { overflowWrap: "anywhere" } });
  const updCheckBtn = el("button", { class: "small" });
  const updApplyBtn = el("button", { class: "small primary" });

  let updView: UpdView = { kind: "idle" };
  let updInfo: { version: string; platform: string; arch: string } | null = null;
  let updNotesUrl: string | null = null;
  let updBusy = false;
  /** Stale token for check/apply (busy-guarded ops). */
  let updSeq = 0;
  /** Separate token for the version load: it must never strand `updBusy`. */
  let updInfoSeq = 0;

  /** Re-renders the panel from state (static labels + dynamic status). */
  function renderUpd(): void {
    updVersion.textContent = updInfo
      ? t("upd.current", {
          version: updInfo.version,
          platform: updInfo.platform,
          arch: updInfo.arch,
        })
      : "…";
    updCheckBtn.textContent = updView.kind === "checking" ? t("upd.checking") : t("upd.check");
    updCheckBtn.disabled = updBusy;
    updApplyBtn.hidden = !(
      updView.kind === "available" ||
      updView.kind === "updating" ||
      updView.kind === "restarting"
    );
    updApplyBtn.textContent =
      updView.kind === "updating"
        ? t("upd.updating")
        : updView.kind === "restarting"
          ? t("upd.restarting")
          : t("upd.updateRestart");
    updApplyBtn.disabled = updBusy;
    updStatus.className = "hint";
    updStatus.style.color = "";
    switch (updView.kind) {
      case "idle":
        updStatus.textContent = "";
        break;
      case "checking":
        updStatus.textContent = t("upd.checking");
        break;
      case "uptodate":
        updStatus.textContent = t("upd.upToDate", { version: updView.version });
        break;
      case "available":
        updStatus.textContent = t("upd.available", { version: updView.version });
        updStatus.style.color = "var(--accent)";
        break;
      case "updating":
        updStatus.textContent = t("upd.updating");
        break;
      case "restarting":
        updStatus.textContent = updView.manual
          ? t("upd.installedManual", { version: updView.version })
          : t("upd.restarting");
        break;
      case "error":
        updStatus.textContent = updView.message;
        updStatus.className = "hint settings-bad";
        break;
    }
    const showNotes = updView.kind === "available" && !!updNotesUrl;
    updNotes.hidden = !showNotes;
    if (showNotes) updNotes.textContent = t("upd.notes", { url: updNotesUrl ?? "" });
  }

  async function loadUpdInfo(): Promise<void> {
    const seq = ++updInfoSeq;
    try {
      const info = await app.bridge.appInfo();
      if (seq !== updInfoSeq) return;
      updInfo = { version: info.version, platform: info.platform, arch: info.arch };
    } catch (err) {
      if (seq !== updInfoSeq) return;
      updInfo = null;
      updView = { kind: "error", message: t("upd.loadFail", { message: errMessage(err) }) };
    }
    renderUpd();
  }

  async function checkUpdates(): Promise<void> {
    if (updBusy) return;
    updBusy = true;
    const seq = ++updSeq;
    updView = { kind: "checking" };
    renderUpd();
    try {
      const res = await app.bridge.updateCheck();
      if (seq !== updSeq) return;
      updNotesUrl = res.available && res.notes_url ? res.notes_url : null;
      updView = res.available
        ? { kind: "available", version: res.version }
        : { kind: "uptodate", version: res.version };
    } catch (err) {
      if (seq !== updSeq) return;
      if (!app.bridge.live) {
        app.toast(t("upd.demo"), "error");
        updView = { kind: "error", message: t("upd.demo") };
      } else {
        const message = errMessage(err);
        app.toast(t("upd.checkFail", { message }), "error");
        updView = { kind: "error", message: t("upd.checkFail", { message }) };
      }
    } finally {
      if (seq === updSeq) updBusy = false;
      renderUpd();
    }
  }

  async function applyUpdates(): Promise<void> {
    if (updBusy || updView.kind !== "available") return;
    updBusy = true;
    const seq = ++updSeq;
    updView = { kind: "updating" };
    renderUpd();
    try {
      const res = await app.bridge.updateApply();
      if (seq !== updSeq) return;
      // The host quits itself on success — "Restarting…" is the last thing
      // this page shows; on `restarted: false` the install still stands and
      // the user relaunches by hand.
      updView = res.installed
        ? { kind: "restarting", manual: !res.restarted, version: res.version }
        : { kind: "uptodate", version: res.version };
    } catch (err) {
      if (seq !== updSeq) return;
      if (!app.bridge.live) {
        app.toast(t("upd.demo"), "error");
        updView = { kind: "error", message: t("upd.demo") };
      } else {
        const message = errMessage(err);
        app.toast(t("upd.applyFail", { message }), "error");
        updView = { kind: "error", message: t("upd.applyFail", { message }) };
      }
    } finally {
      if (seq === updSeq) updBusy = false;
      renderUpd();
    }
  }

  updCheckBtn.addEventListener("click", () => void checkUpdates());
  updApplyBtn.addEventListener("click", () => void applyUpdates());

  /* ---------------------------------------------------------------- theme */

  const themeHead = el("span", { i18n: "set.theme" });
  const themeRow = el("div", { class: "segmented" });
  const themeButtons: Array<{ mode: ThemeMode; button: HTMLButtonElement }> = [];
  for (const [mode, label] of THEME_LABELS) {
    const button = el("button", { class: "small", text: label, onclick: () => setTheme(mode) });
    themeButtons.push({ mode, button });
    themeRow.append(button);
  }
  function syncTheme(): void {
    const active = themeMode();
    for (const entry of themeButtons)
      entry.button.classList.toggle("active", entry.mode === active);
  }

  /* --------------------------------------------------------------- language */

  const langHead = el("span", { i18n: "set.language" });
  const langRow = el("div", { class: "segmented" });
  const langButtons: Array<{ lang: Language; button: HTMLButtonElement }> = [];
  for (const [lang, label] of LANG_LABELS) {
    const button = el("button", { class: "small", text: label, onclick: () => setLanguage(lang) });
    langButtons.push({ lang, button });
    langRow.append(button);
  }
  const langHint = el("div", { class: "hint", i18n: "set.languageHint" });
  function syncLangButtons(): void {
    const active = languageMode();
    for (const entry of langButtons) entry.button.classList.toggle("active", entry.lang === active);
  }

  /* ---------------------------------------------------- optimize defaults */

  const defaultsHead = el("span", { i18n: "set.defaults" });
  const defaultsHint = el("div", { class: "hint", i18n: "set.defaultsHint" });
  const defaultsBody = el("div", { class: "form" });
  let defaultsForm = buildOptimizeForm(defaultsBody, {
    get: () => getSettings().optimize.steps,
    edit: (mutate) =>
      updateSettings((settings) => {
        mutate(settings.optimize.steps);
      }),
  });
  function buildDefaultsForm(): void {
    clear(defaultsBody);
    defaultsForm = buildOptimizeForm(defaultsBody, {
      get: () => getSettings().optimize.steps,
      edit: (mutate) =>
        updateSettings((settings) => {
          mutate(settings.optimize.steps);
        }),
    });
  }

  /* ----------------------------------------------------------- JSON editor */

  const jsonHead = el("span", { i18n: "set.jsonTitle" });
  const jsonHint = el("div", { class: "hint", i18n: "set.jsonHint" });
  const json = el("textarea", {
    class: "settings-json",
    spellcheck: false,
    i18nTitle: "set.jsonTitle",
  });
  json.value = settingsToJson();
  const jsonError = el("div", { class: "settings-error" });
  const applyBtn = el("button", { class: "primary", disabled: true, i18n: "set.applyJson" });
  const saveBtn = el("button", { i18n: "set.saveNow" });
  const reloadBtn = el("button", { i18n: "set.reloadFile" });
  const statusLine = el("span", { class: "hint muted", text: "" });

  /** Last persisted status (re-rendered on language switch). */
  let lastStatus: SettingsStatus = { state: "idle" };
  /** Last explicit save outcome (null = untouched since mount). */
  let saveOk: boolean | null = null;

  let dirty = false;

  const markDirty = (): void => {
    dirty = true;
    applyBtn.disabled = false;
    jsonError.textContent = "";
  };
  json.addEventListener("input", markDirty);

  const resetEditor = (): void => {
    json.value = settingsToJson();
    dirty = false;
    applyBtn.disabled = true;
    jsonError.textContent = "";
  };

  applyBtn.addEventListener("click", () => {
    try {
      const next = applySettingsText(json.value);
      json.value = settingsToJson(next);
      dirty = false;
      applyBtn.disabled = true;
      jsonError.textContent = "";
      defaultsForm.sync();
    } catch (err) {
      jsonError.textContent = errMessage(err);
    }
  });

  saveBtn.addEventListener("click", async () => {
    const ok = await saveSettings();
    saveOk = ok;
    statusLine.textContent = ok ? t("set.savedNow") : t("set.saveFail");
  });

  reloadBtn.addEventListener("click", async () => {
    const ok = await reloadSettings();
    if (ok) {
      defaultsForm.sync();
      syncLangButtons();
    }
    resetEditor();
  });

  const themeHint = el("div", { class: "hint", i18n: "set.themeHint" });
  const updPanel = el(
    "div",
    { class: "panel" },
    el("div", { class: "panel-head" }, updHead),
    el(
      "div",
      { class: "panel-body" },
      updVersion,
      updStatus,
      updNotes,
      el("div", { class: "row" }, updCheckBtn, updApplyBtn),
    ),
  );
  const themePanel = el(
    "div",
    { class: "panel" },
    el("div", { class: "panel-head" }, themeHead),
    el("div", { class: "panel-body" }, themeRow, themeHint),
  );
  const langPanel = el(
    "div",
    { class: "panel" },
    el("div", { class: "panel-head" }, langHead),
    el("div", { class: "panel-body" }, langRow, langHint),
  );
  const defaultsPanel = el(
    "div",
    { class: "panel" },
    el("div", { class: "panel-head" }, defaultsHead),
    el("div", { class: "panel-body" }, defaultsHint, defaultsBody),
  );
  const jsonPanel = el(
    "div",
    { class: "panel" },
    el("div", { class: "panel-head" }, jsonHead),
    el(
      "div",
      { class: "panel-body" },
      jsonHint,
      json,
      jsonError,
      el(
        "div",
        { class: "row spread" },
        el("div", { class: "row" }, applyBtn, saveBtn, reloadBtn),
        statusLine,
      ),
    ),
  );
  scroll.append(updPanel, themePanel, langPanel, defaultsPanel, jsonPanel);

  main.append(head, info, scroll);

  /* ------------------------------------------------------- presets (zon) */

  const presetsHead = el("span", { i18n: "set.presets" });
  const side = el("div", { class: "tab-side" });
  const listHost = el("div", { class: "panel-body" });
  const presetZon = el("textarea", {
    spellcheck: false,
    style: { minHeight: "140px" },
  });
  presetZon.value = t("set.presetPick");
  presetZon.disabled = true;
  const presetSaveBtn = el("button", { class: "small", disabled: true, i18n: "set.savePreset" });
  const presetReloadBtn = el("button", {
    class: "small",
    disabled: true,
    i18n: "set.reloadPreset",
  });
  const presetStatus = el("span", { class: "hint muted", text: "" });

  const schemaHead = el("span", { i18n: "set.schema" });
  const schemaHint = el("div", { class: "hint", i18n: "set.schemaHint" });
  const schemaPre = el("pre", { class: "mono settings-schema", text: schemaSample() });

  const presetsPanel = el(
    "div",
    { class: "panel" },
    el("div", { class: "panel-head" }, presetsHead),
    listHost,
    presetZon,
    el("div", { class: "row" }, presetSaveBtn, presetReloadBtn, presetStatus),
  );
  const schemaPanel = el(
    "div",
    { class: "panel" },
    el("div", { class: "panel-head" }, schemaHead),
    el("div", { class: "panel-body" }, schemaHint, schemaPre),
  );
  side.append(presetsPanel, schemaPanel);

  root.append(main, side);

  // Preset listing/selection lives on App (single owner); busy stays local.
  const entries = (): PresetEntry[] => app.presets;
  let presetBusy = false;

  function setPresetStatus(text: string, warn = false): void {
    presetStatus.textContent = text;
    presetStatus.className = warn ? "hint settings-bad" : "hint muted";
  }

  function renderList(): void {
    clear(listHost);
    if (entries().length === 0) {
      listHost.append(el("div", { class: "muted", text: t("set.noPresets") }));
    }
    for (const entry of entries()) {
      listHost.append(
        el(
          "div",
          {
            class: `item preset-item ${entry.name === app.activePreset ? "selected" : ""}`,
            onclick: () => void selectPreset(entry.name),
          },
          el("span", { class: "kind", text: entry.kind }),
          el("span", { text: entry.name }),
        ),
      );
    }
  }

  async function loadNames(): Promise<void> {
    try {
      app.presets = await app.bridge.presets();
    } catch (err) {
      app.toast(t("set.presetsFail", { message: errMessage(err) }), "error");
      app.presets = [];
    }
    app.activePreset = null;
    renderList();
  }

  async function selectPreset(name: string): Promise<void> {
    app.activePreset = name;
    app.activePresetKind = entries().find((e) => e.name === name)?.kind ?? "builtin";
    renderList();
    presetZon.disabled = true;
    presetZon.value = t("set.presetLoading");
    try {
      presetZon.value = await app.bridge.presetLoad(name);
    } catch (err) {
      presetZon.value = t("set.presetLoadFail", { message: errMessage(err) });
    } finally {
      presetZon.disabled = false;
      presetSaveBtn.disabled = !app.bridge.live || presetBusy;
      presetReloadBtn.disabled = !app.bridge.live || presetBusy;
    }
  }

  presetSaveBtn.addEventListener("click", async () => {
    const active = app.activePreset;
    if (!active || presetBusy) return;
    presetBusy = true;
    presetSaveBtn.disabled = true;
    try {
      // User presets are JSON: validate + write the `.json` file like the
      // Optimize tab does; built-ins keep the legacy `.zon` write.
      if (app.activePresetKind === "user") {
        await app.bridge.presetSaveJson(active, presetZon.value);
      } else {
        await app.bridge.presetSave(active, presetZon.value);
      }
      setPresetStatus(t("set.presetSaved", { name: active }));
    } catch (err) {
      setPresetStatus(t("set.presetSaveFail", { message: errMessage(err) }), true);
    } finally {
      presetBusy = false;
      presetSaveBtn.disabled = !app.bridge.live;
    }
  });

  presetReloadBtn.addEventListener("click", () => {
    if (app.activePreset) void selectPreset(app.activePreset);
  });

  /* -------------------------------------------------------------- wiring */

  /** Dynamic strings (status, preset text) the declarative binder cannot cover. */
  function syncDynamic(): void {
    if (presetZon.disabled && presetZon.value.startsWith("//")) {
      presetZon.value = app.activePreset ? t("set.presetLoading") : t("set.presetPick");
    }
    statusLine.textContent =
      saveOk === null ? statusText(lastStatus) : saveOk ? t("set.savedNow") : t("set.saveFail");
    statusLine.className = lastStatus.state === "error" ? "hint settings-bad" : "hint muted";
    renderList();
    renderUpd();
  }

  function syncAll(): void {
    bindI18n(root);
    syncTheme();
    syncLangButtons();
    syncDynamic();
  }

  const offChange = onSettingsChange(() => {
    syncTheme();
    syncLangButtons();
    // Keep the textarea in sync unless the user is editing it right now.
    if (!dirty && document.activeElement !== json) json.value = settingsToJson();
  });
  const offStatus = onSettingsStatus((status) => {
    lastStatus = status;
    saveOk = null;
    statusLine.textContent = statusText(status);
    statusLine.className = status.state === "error" ? "hint settings-bad" : "hint muted";
  });
  // Instant language switch: rebuild the shared step form, then re-render.
  const offLang = onLang(() => {
    buildDefaultsForm();
    syncAll();
    if (!dirty) json.value = settingsToJson();
    if (entries().length === 0) void loadNames();
  });

  syncAll();
  void loadUpdInfo();

  return {
    el: root,
    activate: () => {
      syncAll();
      defaultsForm.sync();
      if (!updInfo && !updBusy) void loadUpdInfo();
      if (!dirty) json.value = settingsToJson();
      if (entries().length === 0) void loadNames();
    },
    deactivate: () => {
      closeFieldHelp();
    },
    dispose: () => {
      updSeq++;
      updInfoSeq++;
      offChange();
      offStatus();
      offLang();
    },
  };
}
