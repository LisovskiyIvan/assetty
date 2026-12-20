/**
 * Per-binding wrappers over the nanoui host (sync/async tolerant).
 *
 * Discovery lives in ./host, event subscriptions + payload normalization in
 * ./events, wire types in ./types. This module keeps the public Bridge class.
 */
import * as demo from "../demo";
import { isMissingMethodError, notify } from "../notify";
import { t } from "../i18n";
import { toast } from "../ui";
import { findNative, rawCall, rawCallParsed } from "./host";
import {
  asRecord,
  cleanEncodeArgs,
  isRecord,
  isStartedAck,
  normalizeEncodeDone,
  normalizeEncodeResult,
  normalizeExportDone,
  normalizeImages,
  normalizeLodsDone,
  normalizeOptimize,
  normalizeOptimizeDone,
  normalizePreviewDone,
  normalizeUpdateApplyDone,
  normalizeUpdateCheckDone,
  parseMaybeJson,
  subscribeBridge,
  watchProgress,
} from "./events";
import type {
  EncodeInvocation,
  ExportDoneEvent,
  LodsDoneEvent,
  LodsInvocation,
  NativeBackend,
  OpenDialogResult,
  OptimizeDoneEvent,
  OptimizeInvocation,
  PreviewInvocation,
  PresetEntry,
  ProgressEvent,
  TextureEncodeDoneEvent,
  TexturePreviewDoneEvent,
  UpdateApplyDoneEvent,
  UpdateCheckDoneEvent,
} from "./types";
import type {
  AppInfo,
  EncodeSettings,
  Info,
  TexturesResult,
  UpdateApply,
  UpdateCheck,
} from "../types";
import {
  errMessage,
  assertAppInfo,
  assertInfo,
  assertUpdateApply,
  assertUpdateCheck,
} from "../guards";

export class Bridge {
  readonly native: NativeBackend | null;
  readonly demo = new demo.DemoBackend();
  /** True when a real nanoui backend was found. */
  readonly live: boolean;
  readonly source: string;

  constructor() {
    this.native = findNative();
    this.live = this.native !== null;
    this.source = this.native?.source ?? "demo";
  }

  get modeLabel(): string {
    return this.live ? `nanoui: ${this.source}` : "demo (no nanoui)";
  }

  private async raw(method: string, args: unknown[]): Promise<unknown> {
    if (!this.native) throw new Error("no nanoui backend");
    // The host reports failures as `{"error":"..."}` payloads instead of
    // rejecting; surface them so callers can react (fallback, toast, retry).
    return rawCall(this.native, method, args);
  }

  /** Like `raw`, but keeps the parsed reply so large payloads parse once. */
  private async rawParsed(method: string, args: unknown[]): Promise<unknown> {
    if (!this.native) throw new Error("no nanoui backend");
    return rawCallParsed(this.native, method, args);
  }

  /**
   * Invokes an update binding and resolves with the same canonical payload the
   * synchronous host used to return. On a started-ack host the subscription is
   * opened BEFORE the call so a fast worker cannot fire the done event between
   * the reply and the listener; a legacy host's direct reply resolves at once.
   */
  private async awaitUpdate<T>(
    event: string,
    method: string,
    normalize: (raw: unknown) => { ok: true; result: T } | { ok: false; error: string },
    assert: (value: unknown) => T,
    timeoutMs: number,
  ): Promise<T> {
    type Outcome = { ok: true; result: T } | { ok: false; error: string };
    let settle!: (outcome: Outcome) => void;
    const finished = new Promise<Outcome>((resolve) => {
      settle = resolve;
    });
    const off = this.on(event, (payload) => settle(normalize(payload)));
    const timer = setTimeout(() => settle({ ok: false, error: `${method} timed out` }), timeoutMs);
    try {
      const res = parseMaybeJson(await this.raw(method, []));
      if (isStartedAck(res)) {
        const outcome = await finished;
        if (!outcome.ok) throw new Error(outcome.error);
        return assert(outcome.result);
      }
      // Older host: the canonical payload came back with the call itself.
      return assert(res);
    } finally {
      clearTimeout(timer);
      off();
    }
  }

  /**
   * One picker/path call. The canonical wire reply is `{ path: string | null }`;
   * bare strings and `file` aliases are deliberately not tolerated. Demo mode
   * and missing-method behavior are the only per-caller variations.
   */
  private async callPath(
    method: string,
    args: unknown[],
    options: { demoPath?: string | null; missingKey?: string; missingThrows?: boolean } = {},
  ): Promise<OpenDialogResult> {
    if (!this.live) {
      toast(t("toast.runViaBinary"), "error");
      return { path: options.demoPath ?? null };
    }
    if (!this.native?.methods.includes(method)) {
      if (options.missingThrows) throw new Error(`backend has no ${method}()`);
      toast(t(options.missingKey ?? "toast.noOpenDialog"), "error");
      return { path: null };
    }
    const res = asRecord(parseMaybeJson(await this.raw(method, args)));
    const value = res.path;
    return {
      path: typeof value === "string" && value.trim() ? value : null,
    };
  }

  async info(path: string): Promise<Info> {
    if (!this.live) return this.demo.info(path);
    return assertInfo(asRecord(parseMaybeJson(await this.raw("info", [path]))));
  }

  async loadBytes(path: string): Promise<string> {
    if (!this.live) return "";
    const res = await this.rawParsed("loadBytes", [path]);
    if (typeof res === "string") return res;
    const obj = asRecord(res);
    return String(obj.b64 ?? obj.base64 ?? obj.data ?? "");
  }

  private progressInto(onProgress?: (p: ProgressEvent) => void): () => void {
    return watchProgress((event, cb) => this.on(event, cb), onProgress);
  }

  private async callOptimize(
    method: "optimize" | "optimizeCustom",
    args: unknown[],
    onProgress?: (p: ProgressEvent) => void,
  ): Promise<OptimizeInvocation> {
    const off = this.progressInto(onProgress);
    let res: unknown;
    try {
      res = parseMaybeJson(await this.raw(method, args));
    } catch (err) {
      off();
      throw err;
    }
    // New contract: the host returns immediately and reports through events.
    if (isStartedAck(res)) return { started: true, stopProgress: off };
    off();
    return { started: false, result: normalizeOptimize(res) };
  }

  async optimize(
    path: string,
    preset: string,
    onProgress?: (p: ProgressEvent) => void,
  ): Promise<OptimizeInvocation> {
    if (!this.live)
      return { started: false, result: await this.demo.optimize(path, preset, onProgress) };
    return this.callOptimize("optimize", [path, preset], onProgress);
  }

  /**
   * Per-step optimization: `specJson` is a JSON *string* like
   * `{"steps":[{"prune":{}},{"textures":{"format":"auto","quality":128}}]}`.
   * Older hosts only expose `optimize(path, preset)`: in that case this
   * throws (after notifying) instead of silently running a different
   * preset — the caller's error path surfaces the failure and the tab
   * leaves its running state through the normal error flow.
   */
  async optimizeCustom(
    path: string,
    specJson: string,
    fallbackPreset: string,
    onProgress?: (p: ProgressEvent) => void,
  ): Promise<OptimizeInvocation> {
    if (!this.live) {
      return { started: false, result: await this.demo.optimizeCustom(path, specJson, onProgress) };
    }
    if (!this.native?.methods.includes("optimizeCustom")) {
      const message = t("toast.noOptimizeCustom", { preset: fallbackPreset });
      notify(message, "error");
      throw new Error(message);
    }
    try {
      return await this.callOptimize("optimizeCustom", [path, specJson], onProgress);
    } catch (err) {
      if (isMissingMethodError(err)) {
        const message = t("toast.customFallback", {
          message: errMessage(err),
          preset: fallbackPreset,
        });
        notify(message, "error");
        throw new Error(message);
      }
      throw err;
    }
  }
  async textures(path: string): Promise<TexturesResult> {
    if (!this.live) return this.demo.textures();
    return normalizeImages(parseMaybeJson(await this.raw("textures", [path])));
  }

  /**
   * LOD ladder: `specJson` is the same JSON string `optimizeCustom` takes,
   * `ratiosJson` a JSON array like `[0.5,0.25,0.1]` (null/blank = host
   * default). New hosts answer `{ started: true }` and report the ladder
   * through `lodsDone`; each rung is built from the source, never compounded.
   */
  async optimizeLODs(
    path: string,
    specJson: string,
    ratiosJson: string | null,
    onProgress?: (p: ProgressEvent) => void,
  ): Promise<LodsInvocation> {
    if (!this.live) throw new Error(t("opt.lodsDemo"));
    if (!this.native?.methods.includes("optimizeLODs")) {
      throw new Error("backend has no optimizeLODs()");
    }
    const off = this.progressInto(onProgress);
    let res: unknown;
    try {
      const args = ratiosJson == null ? [path, specJson] : [path, specJson, ratiosJson];
      res = parseMaybeJson(await this.raw("optimizeLODs", args));
    } catch (err) {
      off();
      throw err;
    }
    if (isStartedAck(res)) return { started: true, stopProgress: off };
    off();
    const event = normalizeLodsDone(res);
    if (!event.ok) throw new Error(event.error);
    return { started: false, result: event.results };
  }

  /**
   * Renders one image of the asset to a PNG. New hosts answer
   * `{ started: true }` and report through `texturePreviewDone`; older hosts
   * may reply with the payload directly (the tab handles both).
   * `settings` carries the row's effective params (base + its override).
   */
  async texturePreview(
    path: string,
    index: number,
    settings?: EncodeSettings,
  ): Promise<PreviewInvocation> {
    if (!this.live) {
      return { started: false, result: await this.demo.texturePreview(path, index) };
    }
    if (!this.native?.methods.includes("texturePreview")) {
      throw new Error("backend has no texturePreview()");
    }
    const extra = cleanEncodeArgs(settings);
    const args = extra ? [path, index, JSON.stringify(extra)] : [path, index];
    const res = parseMaybeJson(await this.raw("texturePreview", args));
    if (isStartedAck(res)) return { started: true };
    const event = normalizePreviewDone({ ...asRecord(res), ok: true });
    if (!event.ok) throw new Error(event.error);
    return { started: false, result: event.result };
  }

  /** Reads a PNG off disk and wraps it as a data URL (null when unavailable). */
  async pngDataUrl(path: string): Promise<string | null> {
    if (!path) return null;
    if (!this.live) return demo.demoPngDataUrl(path);
    try {
      const b64 = await this.loadBytes(path);
      const clean = b64.replace(/\s+/g, "");
      return clean ? `data:image/png;base64,${clean}` : null;
    } catch {
      return null;
    }
  }

  /**
   * Dry-run encode of one image. `settings` carries the row's effective
   * params (base + its override); omitted keys fall back to host defaults.
   */
  async textureEncode(
    path: string,
    index: number,
    settings?: EncodeSettings,
  ): Promise<EncodeInvocation> {
    if (!this.live) {
      return { started: false, result: await this.demo.textureEncode(path, index) };
    }
    const extra = cleanEncodeArgs(settings);
    const args = extra ? [path, index, JSON.stringify(extra)] : [path, index];
    const res = parseMaybeJson(await this.raw("textureEncode", args));
    if (isStartedAck(res)) return { started: true };
    const rec = asRecord(res);
    const payload = isRecord(rec.result) ? rec.result : rec;
    return { started: false, result: normalizeEncodeResult(payload) };
  }

  /**
   * Deletes a finished result file on the host (`{"ok":true}`; the host
   * refuses anything outside `.zig-cache/assetty-app/` and treats a missing
   * file as already discarded). Rejects with the host's error text otherwise.
   */
  async discardFile(path: string): Promise<void> {
    if (!this.live) return this.demo.discardFile(path);
    await this.raw("discardFile", [path]);
  }

  async presets(): Promise<PresetEntry[]> {
    if (!this.live) return this.demo.presets();
    const res = parseMaybeJson(await this.raw("presets", []));
    const list = Array.isArray(res) ? res : asRecord(res).presets;
    const items = Array.isArray(list) ? list : [];
    return items
      .map((entry) => normalizePresetEntry(entry))
      .filter((entry): entry is PresetEntry => entry !== null);
  }

  /**
   * Raw preset text: `.zon` for built-ins, `{"name","steps"}` JSON for user
   * presets. Returned verbatim (never parsed): a JSON preset would parse as
   * an object and lose its exact bytes.
   */
  async presetLoad(name: string): Promise<string> {
    if (!this.live) return this.demo.presetLoad(name);
    const res = await this.raw("presetLoad", [name]);
    if (typeof res === "string") return res;
    if (isRecord(res)) {
      const wrapped = res.zon ?? res.text ?? res.source;
      if (typeof wrapped === "string") return wrapped;
      return JSON.stringify(res);
    }
    return String(res ?? "");
  }

  /**
   * Writes a built-in `.zon` preset. Rejects with the host's message when
   * the write fails (the host answers `{"ok":true}` or `{"error":".."}`).
   */
  async presetSave(name: string, zon: string): Promise<void> {
    if (!this.live) return this.demo.presetSave();
    await this.raw("presetSave", [name, zon]);
  }

  /**
   * Validates + writes a user preset (`{"name","steps"}` JSON) on the host.
   * Rejects with the host's message when the spec is invalid or the name is
   * a built-in. Demo mode keeps it in memory.
   */
  async presetSaveJson(name: string, presetJson: string): Promise<void> {
    if (!this.live) return this.demo.presetSaveJson(name, presetJson);
    await this.raw("presetSaveJson", [name, presetJson]);
  }

  /**
   * Deletes a user preset on the host. Rejects for built-ins and unknown
   * names. Demo mode drops it from memory.
   */
  async presetDelete(name: string): Promise<void> {
    if (!this.live) return this.demo.presetDelete(name);
    await this.raw("presetDelete", [name]);
  }

  /**
   * Raw text of `assetty.settings.json` (cwd), `{}` when the file is missing.
   * New hosts may wrap the text as `{ text }`; older ones answer with the raw
   * JSON string — both are unwrapped here.
   */
  async settingsLoad(): Promise<string> {
    if (!this.live) return this.demo.settingsLoad();
    if (!this.native?.methods.includes("settingsLoad")) return "{}";
    const res = await this.raw("settingsLoad", []);
    if (typeof res === "string") {
      const trimmed = res.trim();
      if (trimmed.startsWith("{")) {
        try {
          const obj = asRecord(JSON.parse(trimmed));
          const wrapped = obj.text ?? obj.json ?? obj.settings;
          if (typeof wrapped === "string") return wrapped;
        } catch {
          // Raw settings text is itself invalid JSON: hand it back untouched so
          // the strict/tolerant parser can report the problem.
        }
      }
      return res;
    }
    if (isRecord(res)) {
      const wrapped = res.text ?? res.json ?? res.settings;
      if (typeof wrapped === "string") return wrapped;
      return JSON.stringify(res);
    }
    return "{}";
  }

  /** Validated atomic write on the host; rejects a `{ "error": ... }` reply. */
  async settingsSave(text: string): Promise<void> {
    if (!this.live) return this.demo.settingsSave(text);
    await this.raw("settingsSave", [text]);
  }

  /**
   * This build's identity: `{ version, repo, platform, arch, asset }`.
   * Shown in the Settings tab next to the update button.
   */
  async appInfo(): Promise<AppInfo> {
    if (!this.live) return this.demo.appInfo();
    if (!this.native?.methods.includes("appInfo")) throw new Error("backend has no appInfo()");
    return assertAppInfo(asRecord(parseMaybeJson(await this.raw("appInfo", []))));
  }

  /**
   * Compares this build to the release feed: `{ available, current, version,
   * asset, download_url, notes_url }`. New hosts answer `{ started: true }`
   * and send the comparison as `updateCheckDone`; the Promise keeps the old
   * shape so callers (and their busy state) need no changes. Rejects with the
   * host's error text when the feed is unreachable.
   */
  async updateCheck(): Promise<UpdateCheck> {
    if (!this.live) return this.demo.updateCheck();
    if (!this.native?.methods.includes("updateCheck"))
      throw new Error("backend has no updateCheck()");
    return this.awaitUpdate(
      "updateCheckDone",
      "updateCheck",
      normalizeUpdateCheckDone,
      assertUpdateCheck,
      120_000,
    );
  }

  /**
   * Downloads, verifies and installs the newer release, then relaunches:
   * `{ installed, version, restarted }`. Rejects with the host's error text
   * on failure. The app quits itself after emitting `updateApplyDone`; callers
   * show "Restarting…" and do nothing else.
   */
  async updateApply(): Promise<UpdateApply> {
    if (!this.live) return this.demo.updateApply();
    if (!this.native?.methods.includes("updateApply"))
      throw new Error("backend has no updateApply()");
    return this.awaitUpdate(
      "updateApplyDone",
      "updateApply",
      normalizeUpdateApplyDone,
      assertUpdateApply,
      300_000,
    );
  }

  /** Native file picker. Resolves `{ path }` on pick, `{ path: null }` on cancel. */
  async openDialog(): Promise<OpenDialogResult> {
    return this.callPath("openDialog", [], { missingKey: "toast.noOpenDialog" });
  }

  /** Paths supplied by Finder, the Dock, or a desktop launcher. */
  async pendingOpenFiles(): Promise<string[]> {
    if (!this.native?.methods.includes("pendingOpenFiles")) return [];
    const result = parseMaybeJson(await this.raw("pendingOpenFiles", []));
    const paths = isRecord(result) ? result.paths : undefined;
    return Array.isArray(paths)
      ? paths.filter((path): path is string => typeof path === "string")
      : [];
  }

  async openDialogAt(dir?: string | null): Promise<OpenDialogResult> {
    if (this.live && !this.native?.methods.includes("openDialogAt")) return this.openDialog();
    const seed = dir?.trim() ? dir.trim() : null;
    return this.callPath("openDialogAt", [seed ?? ""]);
  }

  /**
   * Writes dropped bytes to `.zig-cache/assetty-app/drops/` on the host.
   * Resolves `{ path }` to the staged file (errors arrive as thrown Errors).
   */
  async dropFile(name: string, b64: string): Promise<OpenDialogResult> {
    return this.callPath("dropFile", [name, b64], {
      demoPath: `/demo/${name}`,
      missingThrows: true,
    });
  }

  /**
   * Bundles dropped textures into a synthetic GLB preview session.
   */
  async dropTextures(files: Array<{ name: string; b64: string }>): Promise<OpenDialogResult> {
    return this.callPath("dropTextures", [JSON.stringify({ files })], {
      demoPath: "/demo/DamagedHelmet.glb",
      missingThrows: true,
    });
  }

  /**
   * Opens native folder picker to select a directory with textures.
   */
  async openFolderDialog(dir?: string | null): Promise<OpenDialogResult> {
    return this.callPath("openFolderDialog", [dir ?? null], { missingThrows: true });
  }

  /**
   * Exports an individual texture from the loaded session/model as KTX2.
   */
  async exportTexture(
    path: string,
    index: number,
    targetPath: string,
    settings?: string,
  ): Promise<{ ok: boolean; path: string; bytes: number }> {
    if (!this.live) throw new Error("not live");
    const raw = await this.raw("exportTexture", [path, index, targetPath, settings ?? null]);
    const res = parseMaybeJson(raw);
    const obj = asRecord(res);
    if (!obj.ok) throw new Error(String(obj.error ?? "export failed"));
    return { ok: true, path: String(obj.path), bytes: Number(obj.bytes ?? 0) };
  }

  /**
   * Batch exports all textures from the loaded session/model to a folder.
   */
  async exportAllTextures(
    path: string,
    targetDir: string,
    settings?: string,
  ): Promise<{ ok: boolean; count: number; dir: string; paths: string[] }> {
    if (!this.live) throw new Error("not live");
    const raw = await this.raw("exportAllTextures", [path, targetDir, settings ?? null]);
    const res = parseMaybeJson(raw);
    const obj = asRecord(res);
    if (!obj.ok) throw new Error(String(obj.error ?? "export failed"));
    return {
      ok: true,
      count: Number(obj.count ?? 0),
      dir: String(obj.dir ?? targetDir),
      paths: Array.isArray(obj.paths) ? obj.paths.map(String) : [],
    };
  }

  /** Lists directory entries (absolute paths) seeded for the recent-dirs menu. */
  async listDir(dir: string): Promise<string[]> {
    if (!this.live) return [];
    if (!this.native || !this.native.methods.includes("listDir")) return [];
    const res = parseMaybeJson(await this.raw("listDir", [dir]));
    const pick = (v: unknown): string[] => {
      if (Array.isArray(v)) return v.map(String);
      if (isRecord(v)) {
        for (const key of ["files", "entries", "paths", "children"]) {
          if (Array.isArray(v[key])) return (v[key] as unknown[]).map(String);
        }
      }
      return [];
    };
    return pick(res);
  }

  /**
   * Native save panel. `name` seeds the file name field (defaults to
   * "model.opt.glb" when omitted). Resolves `{ path }` on pick and
   * `{ path: null }` on cancel.
   */
  async pickSavePath(name?: string): Promise<OpenDialogResult> {
    const suggestion = name?.trim() ? name : "model.opt.glb";
    return this.callPath("pickSavePath", [suggestion], { missingKey: "toast.noSavePath" });
  }

  /**
   * Copies `src` to `dst` (missing parents created, overwrite allowed — the
   * caller confirms). New hosts answer `{ started: true }` and report through
   * `exportDone`; rejects when another pipeline job owns the gate.
   */
  async exportTo(src: string, dst: string): Promise<{ started: true }> {
    if (!this.live) throw new Error(t("toast.demoExport"));
    const res = parseMaybeJson(await this.raw("exportTo", [src, dst]));
    if (isStartedAck(res)) return { started: true };
    throw new Error("export not acknowledged by the host");
  }

  /**
   * Asks the host to stop the in-flight pipeline job. The gate stays busy
   * until the primary job reports its terminal event (`optimizeDone` /
   * `lodsDone` / `textureEncodeDone` with `ok: false, error: "Cancelled"`),
   * so callers keep everything disabled until then. Resolves
   * `{ cancelled: false }` without a host or when the host predates the
   * method (nothing to cancel).
   */
  async cancelJob(): Promise<{ cancelled: boolean }> {
    if (!this.live) return { cancelled: false };
    if (!this.native?.methods.includes("cancelJob")) return { cancelled: false };
    const res = parseMaybeJson(await this.raw("cancelJob", []));
    if (isRecord(res)) {
      return { cancelled: res.cancelled === true };
    }
    return { cancelled: false };
  }

  /**
   * Final result of a background `optimize()` / `optimizeCustom()` run.
   * Fires once per job, after the call already resolved with `{ started: true }`.
   */
  onOptimizeDone(cb: (event: OptimizeDoneEvent) => void): () => void {
    return this.on("optimizeDone", (payload) => cb(normalizeOptimizeDone(payload)));
  }

  /**
   * Final result of a background `optimizeLODs()` ladder. Fires once per job,
   * after the call already resolved with `{ started: true }`.
   */
  onLodsDone(cb: (event: LodsDoneEvent) => void): () => void {
    return this.on("lodsDone", (payload) => cb(normalizeLodsDone(payload)));
  }

  /** Final result of a background `textureEncode()` run. */
  onTextureEncodeDone(cb: (event: TextureEncodeDoneEvent) => void): () => void {
    return this.on("textureEncodeDone", (payload) => cb(normalizeEncodeDone(payload)));
  }

  /** Final result of a background `exportTo()` copy. */
  onExportDone(cb: (event: ExportDoneEvent) => void): () => void {
    return this.on("exportDone", (payload) => cb(normalizeExportDone(payload)));
  }

  /** One decoded image for the texture preview pane. */
  onTexturePreviewDone(cb: (event: TexturePreviewDoneEvent) => void): () => void {
    return this.on("texturePreviewDone", (payload) => cb(normalizePreviewDone(payload)));
  }

  /** Final result of a background `updateCheck()` run. */
  onUpdateCheckDone(cb: (event: UpdateCheckDoneEvent) => void): () => void {
    return this.on("updateCheckDone", (payload) => cb(normalizeUpdateCheckDone(payload)));
  }

  /** Final result of a background `updateApply()` run. */
  onUpdateApplyDone(cb: (event: UpdateApplyDoneEvent) => void): () => void {
    return this.on("updateApplyDone", (payload) => cb(normalizeUpdateApplyDone(payload)));
  }

  /** Subscribe to a backend event ("progress" | "log"). Returns an unsubscribe fn. */
  on(event: string, cb: (payload: unknown) => void): () => void {
    return subscribeBridge(this.native, event, cb);
  }
}

/** One `presets()` row: a bare string is a legacy built-in name. */
function normalizePresetEntry(value: unknown): PresetEntry | null {
  if (typeof value === "string") {
    const name = value.trim();
    if (!name) return null;
    return { name, kind: "builtin", file: `${name}.zon` };
  }
  if (isRecord(value)) {
    const name = String(value.name ?? "").trim();
    if (!name) return null;
    return {
      name,
      kind: value.kind === "user" ? "user" : "builtin",
      file: String(value.file ?? `${name}.zon`),
    };
  }
  return null;
}

/**
 * Base64 model bytes → Uint8Array. Checks the length up front; `fromBase64`
 * rejects bad input itself, and the atob fallback (which skips some bad
 * characters) is checked by decoded length. Copies out in 4 KB chunks to keep
 * long per-char loops interruptible.
 */
export function b64ToBytes(b64: string): Uint8Array {
  if (b64.length % 4 !== 0) {
    throw new Error(`b64ToBytes: invalid base64 (length ${b64.length})`);
  }
  const fromBase64 = (Uint8Array as unknown as { fromBase64?: (alphabet: string) => Uint8Array })
    .fromBase64;
  if (typeof fromBase64 === "function") {
    try {
      return fromBase64.call(Uint8Array, b64);
    } catch {
      // Fall through to the atob path below.
    }
  }
  let bin: string;
  try {
    bin = atob(b64);
  } catch {
    throw new Error("b64ToBytes: invalid base64 payload");
  }
  const pad = b64.endsWith("==") ? 2 : b64.endsWith("=") ? 1 : 0;
  if (bin.length !== (b64.length / 4) * 3 - pad) {
    throw new Error("b64ToBytes: invalid base64 payload");
  }
  const out = new Uint8Array(bin.length);
  const CHUNK = 4096;
  for (let off = 0; off < bin.length; off += CHUNK) {
    const end = Math.min(off + CHUNK, bin.length);
    for (let i = off; i < end; i++) out[i] = bin.charCodeAt(i) & 0xff;
  }
  return out;
}

export const bridge = new Bridge();
