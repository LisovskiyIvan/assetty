/**
 * Optimize tab: run/export/discard flows, progress strip and log line.
 * Presets are owned by the Settings tab. Owns job UI state + subscriptions.
 */
import { app } from "../../app";
import { modelExt } from "../../viewer";
import {
  errMessage,
  isBusyError,
  isCancelledError,
  isFormTarget,
  isOverlayOpen,
  isTabVisible,
  notifyExportError,
  pickSaveTarget,
} from "../../guards";
import { t } from "../../i18n";
import { el, fmtSecs } from "../../ui";
import {
  claimJob,
  createJobSession,
  getJob,
  jobLabelKey,
  onJobChange,
  releaseJob,
} from "../../jobs";
import type { JobKind } from "../../jobs";
import { getSettings, getTextureOverrides, updateSettings } from "../../settings";
import type { OptimizeSteps } from "../../settings";
import { notify, onLog } from "../../notify";
import type { ImageInfo, Info, OptimizeResult } from "../../types";
import type { LodsItem } from "../../bridge";
import type { DualApi } from "./dual";

/** Pipeline stages shown as chips. Geometry merges every mesh-op step kind
 * the backend reports (prune/dedup/weld/join/simplify/quantize); textures and
 * write map 1:1. Unknown future step names resolve to null (chip stays put). */
type StageId = "load" | "geometry" | "textures" | "write" | "done";

const GEOMETRY_KINDS = new Set([
  "prune",
  "dedup",
  "weld",
  "join",
  "simplify",
  "quantize",
  "compress",
  "animops",
]);

function stageForStep(raw: string): StageId | null {
  const s = raw.trim().toLowerCase();
  if (!s) return null;
  if (s === "load" || s.startsWith("load")) return "load";
  if (s === "write" || s.startsWith("writ")) return "write";
  if (s === "done" || s === "complete" || s === "finished") return "done";
  if (GEOMETRY_KINDS.has(s)) return "geometry";
  if (
    s.includes("texture") ||
    s.includes("ktx") ||
    s.includes("basis") ||
    s.includes("image") ||
    s.includes("encode")
  )
    return "textures";
  if (
    s.includes("geometr") ||
    s.includes("mesh") ||
    s.includes("prune") ||
    s.includes("dedup") ||
    s.includes("weld") ||
    s.includes("join") ||
    s.includes("simplif") ||
    s.includes("quant") ||
    s.includes("compress") ||
    s.includes("anim")
  )
    return "geometry";
  return null;
}

/** Stages that will run, inferred from the spec at Run time (no future-step
 * announcements on the wire): load + write + done always, geometry iff any
 * mesh-op step is checked, textures iff the textures step is checked. */
function planStages(spec: Array<Record<string, unknown>>): StageId[] {
  const kinds = new Set(spec.map((s) => String(Object.keys(s)[0] ?? "").toLowerCase()));
  const plan: StageId[] = ["load"];
  if ([...kinds].some((k) => GEOMETRY_KINDS.has(k))) plan.push("geometry");
  if (kinds.has("textures")) plan.push("textures");
  plan.push("write", "done");
  return plan;
}

function stageLabel(id: StageId): string {
  switch (id) {
    case "load":
      return t("opt.stageLoad");
    case "geometry":
      return t("opt.stageGeometry");
    case "textures":
      return t("opt.stageTextures");
    case "write":
      return t("opt.stageWrite");
    case "done":
      return t("opt.stageDone");
  }
}

/** Live elapsed clock (mm:ss, tabular). */
function fmtElapsed(ms: number): string {
  const s = Math.max(0, Math.floor(ms / 1000));
  return `${String(Math.floor(s / 60)).padStart(2, "0")}:${String(s % 60).padStart(2, "0")}`;
}

/** Encodable by the textures step: anything that is not already KTX2/basis. */
export function isEncodableImage(img: ImageInfo): boolean {
  return !/ktx2|basis/i.test(img.format ?? "");
}

/** Presets are edited only in the Settings tab; this is just the host fallback
 * name for a backend that predates `optimizeCustom()`. */
const FALLBACK_PRESET = "desktop";

/**
 * The wire format understood by `optimizeCustom(path, spec)`: only enabled
 * steps are listed, and parameters are omitted when the backend default should
 * apply (mode bits default true on the host, so those are always explicit).
 */
function buildSpec(steps: OptimizeSteps): Array<Record<string, unknown>> {
  const out: Array<Record<string, unknown>> = [];
  if (steps.prune.enabled) {
    const prune: Record<string, unknown> = {
      unused_nodes: steps.prune.unused_nodes,
      unused_materials: steps.prune.unused_materials,
      unused_textures: steps.prune.unused_textures,
    };
    // Backend default keeps animations; only send the flag when stripping.
    if (!steps.prune.animations) prune["animations"] = false;
    out.push({ prune });
  }
  if (steps.dedup.enabled) {
    out.push({
      dedup: {
        accessors: steps.dedup.accessors,
        meshes: steps.dedup.meshes,
        materials: steps.dedup.materials,
      },
    });
  }
  if (steps.weld.enabled) out.push({ weld: { tolerance: steps.weld.tolerance } });
  if (steps.join.enabled) out.push({ join: {} });
  if (steps.textures.enabled) {
    const textures: Record<string, unknown> = {
      format: steps.textures.format,
      quality: steps.textures.quality,
      rdo_lambda: 1,
      generate_mips: steps.textures.generate_mips,
      max_size: steps.textures.max_size,
    };
    if (steps.textures.supercompression !== "none") {
      textures.supercompression = steps.textures.supercompression;
    }
    if (steps.textures.apply_rules) {
      textures.apply_rules = true;
      if (steps.textures.rules.length > 0) {
        textures.rules = steps.textures.rules.map((r) => ({ ...r }));
      }
    }
    if (steps.textures.reencode_ktx2) textures.reencode_ktx2 = true;
    const overrides = getTextureOverrides(app.sourcePath);
    if (overrides.length > 0) textures.overrides = overrides.map((o) => ({ ...o }));
    out.push({ textures });
  }
  if (steps.quantize.enabled) {
    out.push({
      quantize: {
        position_bits: steps.quantize.position_bits,
        uv_bits: steps.quantize.uv_bits,
        normal_oct: steps.quantize.normal_oct,
      },
    });
  }
  if (steps.simplify.enabled) {
    const simplify: Record<string, unknown> = {
      target_ratio: steps.simplify.target_ratio,
      error_tolerance: steps.simplify.error_tolerance,
      aggressive: steps.simplify.aggressive,
      lock_borders: steps.simplify.lock_borders,
      use_attributes: steps.simplify.use_attributes,
    };
    // Weights only matter when attribute errors are weighed; omitting them lets
    // the backend use its defaults.
    if (steps.simplify.use_attributes) {
      simplify["weight_normal"] = steps.simplify.weight_normal;
      simplify["weight_uv"] = steps.simplify.weight_uv;
    }
    out.push({ simplify });
  }
  if (steps.compress.enabled) out.push({ compress: {} });
  if (steps.animops.enabled) {
    out.push({
      animops: {
        remove_constant_tracks: steps.animops.remove_constant_tracks,
        epsilon: steps.animops.epsilon,
      },
    });
  }
  return out;
}

const RUN_TIMEOUT_MS = 10 * 60 * 1000;

export interface RunDeps {
  dual: DualApi;
  getResult(): OptimizeResult | null;
  /** A run started: forget the previous result/report (numbers clear). */
  onRunStarted(): void;
  /** A run finished: store + render + compare the new result. */
  onFinished(res: OptimizeResult): void;
  /** Discard confirmed on the host: forget the artifact, keep the numbers. */
  onDiscarded(outPath: string): void;
  /** A ladder started: clear the previous LOD table. */
  onLodsStarted(): void;
  /** A ladder finished: render the per-ratio table. */
  onLodsFinished(items: LodsItem[]): void;
  refreshTexExtra(): void;
  /** Re-reads settings into the step form (after programmatic edits). */
  syncStepsForm(): void;
}

export interface RunApi {
  panel: HTMLElement;
  exportNote: HTMLElement;
  edit(mutate: (steps: OptimizeSteps) => void): void;
  isInternalEdit(): boolean;
  /** Step edits from elsewhere (Settings tab) pull the Run button state along. */
  syncControls(): void;
  syncTexts(): void;
  syncSourceHead(): void;
  loadSource(path: string): Promise<void>;
  saveAs(outPath: string): Promise<void>;
  discardResult(outPath: string): Promise<void>;
  /** Loads a finished file (optimize result or LOD rung) into the viewer. */
  viewResult(outPath: string): Promise<void>;
  dispose(): void;
}

export function createRunFlow(deps: RunDeps): RunApi {
  // Step parameters live in the shared settings state (Settings tab edits the
  // same object); every change is applied in-app immediately and debounce-saved.
  const steps = (): OptimizeSteps => getSettings().optimize.steps;
  let internalEdit = false;
  function edit(mutate: (steps: OptimizeSteps) => void): void {
    internalEdit = true;
    try {
      updateSettings((settings) => mutate(settings.optimize.steps));
    } finally {
      internalEdit = false;
    }
  }
  const sourceLabel = el("div", { class: "mono muted wrap" });
  const viewNote = el("div", { class: "amber-note" });
  viewNote.hidden = true;
  const runBtn = el("button", { class: "primary", disabled: true });
  const lodBtn = el("button", {
    disabled: true,
    title: t("opt.lodsTitle"),
    onclick: () => void generateLods(),
  });
  const exportBtn = el("button", { disabled: true });
  /** Cancels the in-flight optimize/LOD job; the gate frees on its done event. */
  const cancelBtn = el("button", {
    disabled: true,
    hidden: true,
    text: t("common.cancel"),
    title: t("job.cancelTitle"),
    onclick: () => void cancelJob(),
  }) as HTMLButtonElement;
  /** Visible reason while Run/LOD/Export stay disabled (never title-only). */
  const blockHint = el("div", { class: "hint", id: "opt-run-hint" });
  blockHint.hidden = true;
  /** Compact progress strip: lives with the Run button so it stays visible. */
  const progressFill = el("div");
  const progressMeta = el("span", { class: "run-progress-meta" });
  const progressBar = el("div", { class: "progress grow" }, progressFill);
  progressBar.setAttribute("role", "progressbar");
  progressBar.setAttribute("aria-valuemin", "0");
  progressBar.setAttribute("aria-valuemax", "100");
  progressBar.setAttribute("aria-valuenow", "0");
  /** Stage chips (`load → geometry → textures → write → done`): one row above
   * the numeric bar. Always in the DOM (reserved min-height) so the report
   * below never shifts; empty until the first run plans it. */
  const chipsRow = el("div", { class: "stage-row" });
  const logLine = el("div", { class: "logline mono", text: "—" });
  /** Pre-run guard: shown when the source has no encodable images left. */
  const guardBox = el("div", { class: "guard-box" });
  guardBox.hidden = true;
  const exportNote = el("div", { class: "hint", text: t("opt.exportNote") });

  function syncSourceHead(): void {
    sourceLabel.textContent = app.sourcePath
      ? t("opt.sourceLabel", { path: app.sourcePath })
      : t("opt.sourceLabel", { path: t("opt.noFile") });
    sourceLabel.title = app.sourcePath ?? "";
    viewNote.textContent = t("opt.diverged");
    const diverged = !!app.viewPath && !!app.sourcePath && app.viewPath !== app.sourcePath;
    viewNote.hidden = !diverged;
    if (diverged) viewNote.title = t("opt.viewing", { path: app.viewPath ?? "" });
  }
  syncSourceHead();

  const optSectionHead = el("span");
  const panel = el(
    "div",
    { class: "panel" },
    el("div", { class: "panel-head" }, optSectionHead),
    el(
      "div",
      { class: "panel-body" },
      sourceLabel,
      viewNote,
      guardBox,
      el("div", { class: "row" }, runBtn, lodBtn, exportBtn, cancelBtn),
      blockHint,
      chipsRow,
      el("div", { class: "row run-progress" }, progressBar, progressMeta),
      logLine,
    ),
  );

  const offLog = onLog((message) => setLog(message));

  /** True while a background job owns the backend (Run stays disabled). */
  let running = false;
  /** Which job owns the gate: an optimize run or an LOD ladder. */
  let jobKind: "optimize" | "lods" | null = null;
  /** Cancel requested: the terminal done event is still pending, no new Run. */
  let cancelling = false;
  /** True while an exportTo copy is in flight (Save as… stays disabled). */
  let exporting = false;
  /** `dst` of the in-flight export; only the matching exportDone notifies. */
  let pendingDst: string | null = null;
  /** Last progress state, so a language switch can re-render the strip. */
  let progressStep = "";
  let progressPct = 0;
  /** Texture sub-progress (optimize-textures step): `{done,total}`, max kept. */
  let progressDone = -1;
  let progressTotal = 0;
  /** LOD ladder sub-progress (`{label:"lods"}`): current rung, max kept. */
  let lodsDone = -1;
  let lodsTotal = 0;
  /** Claim/release/timeout/cancel/generation for optimize+LOD runs. */
  const jobSession = createJobSession(RUN_TIMEOUT_MS);
  let jobToken = -1;
  let stopProgress: (() => void) | null = null;
  /** Stage chips: the plan (hidden-if-not-run) + the active stage. Done-all
   * persists until the next run; a source change clears the plan. */
  let stagePlan: StageId[] = [];
  let stageActive: StageId | null = null;
  let stageDoneAll = false;
  /** Elapsed clock: 1 Hz while running, frozen total at completion. */
  let elapsedTimer: ReturnType<typeof setInterval> | null = null;
  let runStartMs = 0;
  let elapsedFrozen: string | null = null;
  /** Last source the chips were planned/cleared for (loadSource also fires on
   * plain tab switches — only a real path change resets the chips). */
  let chipSource: string | null = null;

  function stopClock(): void {
    if (elapsedTimer) {
      clearInterval(elapsedTimer);
      elapsedTimer = null;
    }
  }

  function startClock(): void {
    stopClock();
    runStartMs = Date.now();
    elapsedFrozen = null;
    elapsedTimer = setInterval(() => {
      if (running) renderProgress();
    }, 1000);
  }

  /** Freeze the clock: report total_secs preferred, live timer fallback. */
  function freezeClock(totalSecs?: number): void {
    stopClock();
    elapsedFrozen =
      totalSecs != null && Number.isFinite(totalSecs)
        ? fmtSecs(totalSecs)
        : fmtElapsed(Date.now() - runStartMs);
    renderProgress();
  }

  /** Renders the stage chips from the plan + active stage + texture sub. */
  function renderChips(): void {
    chipsRow.replaceChildren();
    chipsRow.title = running ? t("opt.workingNow") : "";
    if (stagePlan.length === 0) return;
    const activeIdx = stageActive != null ? stagePlan.indexOf(stageActive) : -1;
    stagePlan.forEach((id, i) => {
      if (i > 0) chipsRow.append(el("span", { class: "stage-sep", text: "→" }));
      const done = stageDoneAll || (activeIdx >= 0 && i < activeIdx);
      const active = !stageDoneAll && running && i === activeIdx;
      const chip = el("span", {
        class: `stage-chip${done ? " done" : ""}${active ? " active" : ""}`,
      });
      chip.dataset.stage = id;
      if (active) chip.append(el("span", { class: "stage-spin", "aria-hidden": "true" }));
      chip.append(el("span", { class: "stage-label", text: stageLabel(id) }));
      if (done) chip.append(el("span", { class: "stage-mark", text: "✓" }));
      if (id === "textures" && progressDone >= 0) {
        const frac = progressTotal > 0 ? Math.max(0, Math.min(1, progressDone / progressTotal)) : 0;
        const mini = el(
          "span",
          { class: "stage-subbar" },
          el("span", { style: { width: `${frac * 100}%` } }),
        );
        chip.append(
          el("span", {
            class: "stage-sub",
            text: t("progress.texture", { done: progressDone, total: progressTotal }),
          }),
          mini,
        );
      }
      // LOD ladders ride the same chips; the rung counter hangs off the
      // active one (rungs report their own step names underneath).
      if (active && lodsDone >= 0 && lodsTotal > 0) {
        const shown = Math.min(lodsDone + 1, lodsTotal);
        const frac = shown / lodsTotal;
        const mini = el(
          "span",
          { class: "stage-subbar" },
          el("span", { style: { width: `${frac * 100}%` } }),
        );
        chip.append(
          el("span", {
            class: "stage-sub",
            text: t("progress.lods", { done: shown, total: lodsTotal }),
          }),
          mini,
        );
      }
      chipsRow.append(chip);
    });
  }

  /** Clears the chips (new run plans them again; failures blank them). */
  function resetStages(): void {
    stagePlan = [];
    stageActive = null;
    stageDoneAll = false;
    stopClock();
    elapsedFrozen = null;
    renderProgress();
    renderChips();
  }

  /** Renders the progress strip from the last known state. */
  function renderProgress(): void {
    const base =
      progressStep || progressPct > 0
        ? `${progressStep || t("opt.working")} · ${Math.round(progressPct)}%`
        : t("opt.progressIdle");
    const clock = elapsedFrozen ?? (running ? fmtElapsed(Date.now() - runStartMs) : null);
    progressMeta.textContent = clock ? `${base} · ${clock}` : base;
    progressMeta.title = clock ? t("opt.elapsedTitle") : "";
    progressFill.style.width = `${progressPct}%`;
    progressBar.setAttribute("aria-valuenow", String(Math.round(progressPct)));
  }

  function setProgress(
    step: string,
    pct: number,
    sub?: { label: string; done: number; total: number },
  ): void {
    const clamped = Math.max(0, Math.min(100, pct));
    progressStep = step;
    progressPct = clamped;
    // Backend steps are raw ("load", mesh-op kinds, "textures", "write");
    // localized frame strings ("starting…", "running…") resolve to null.
    const st = stageForStep(step);
    if (st && st !== "done" && stagePlan.includes(st)) stageActive = st;
    if (sub) {
      if (sub.label === "lods") {
        lodsDone = Math.max(lodsDone, sub.done);
        lodsTotal = sub.total;
      } else if (sub.label === "texture") {
        progressDone = Math.max(progressDone, sub.done);
        progressTotal = sub.total;
      }
    } else {
      // Outside the textures step the payload carries no sub: revert to plain.
      resetSub();
    }
    renderProgress();
    renderChips();
  }

  /** Clears the texture + LOD sub-progress (new run / finished job). */
  function resetSub(): void {
    progressDone = -1;
    progressTotal = 0;
    lodsDone = -1;
    lodsTotal = 0;
  }

  function setLog(message: string): void {
    logLine.textContent = message;
    logLine.title = message;
  }

  function syncCancelBtn(): void {
    // Visible only while this tab's job owns the gate (encode creates its
    // button on demand; apply mirrors this in its own bar).
    cancelBtn.hidden = !running;
    cancelBtn.textContent = cancelling ? t("common.cancelling") : t("common.cancel");
    cancelBtn.disabled = !running || cancelling;
    cancelBtn.title = t("job.cancelTitle");
  }

  function setRunning(on: boolean): void {
    running = on;
    if (on) startClock();
    else stopClock();
    runBtn.textContent = on ? t("opt.running") : t("opt.run");
    lodBtn.textContent = on ? t("opt.lodsRunning") : t("opt.lods");
    syncCancelBtn();
    progressBar.classList.toggle("running", on);
    panel.setAttribute("aria-busy", on ? "true" : "false");
    syncControls();
    renderChips();
  }

  /** Visible reason while the action buttons stay disabled (never title-only). */
  function blockReason(): string | null {
    if (running) return null; // the progress strip + Cancel carry the state
    const bus = getJob();
    if (bus.kind !== null && bus.kind !== "optimize" && bus.kind !== "lods") {
      return t("job.busyNote", { job: t(jobLabelKey(bus.kind)) });
    }
    if (!app.bridge.live) return t("job.noHost");
    if (!app.sourcePath) return t("viewer.openHint");
    return null;
  }

  function applyBlockReason(btn: HTMLButtonElement, reason: string | null, fallback: string): void {
    if (reason) {
      btn.title = reason;
      btn.setAttribute("aria-describedby", "opt-run-hint");
    } else {
      btn.title = fallback;
      btn.removeAttribute("aria-describedby");
    }
  }

  function syncControls(): void {
    const bus = getJob().kind;
    const otherBusy = !running && bus !== null && bus !== "optimize" && bus !== "lods";
    const noHost = !app.bridge.live;
    const noSource = !app.sourcePath;
    const noResult = !deps.getResult();
    const reason = blockReason();
    // Export explains itself when the source is open but nothing ran yet;
    // Run/LOD stay enabled then, without a misleading title.
    const hint = reason ?? (noResult && !noHost && !noSource ? t("job.noResult") : null);
    blockHint.textContent = hint ?? "";
    blockHint.hidden = hint == null;
    const blocked = running || otherBusy || noHost || noSource;
    runBtn.disabled = blocked;
    lodBtn.disabled = blocked;
    exportBtn.disabled = running || exporting || otherBusy || noResult;
    applyBlockReason(runBtn as HTMLButtonElement, reason, "");
    applyBlockReason(lodBtn as HTMLButtonElement, reason, t("opt.lodsTitle"));
    const exportReason = running
      ? t("opt.runningShort")
      : otherBusy && reason
        ? reason
        : exporting
          ? t("opt.exporting")
          : noResult
            ? t("job.noResult")
            : null;
    applyBlockReason(exportBtn as HTMLButtonElement, exportReason, "");
    if (exportReason && blockHint.hidden) {
      // The progress strip carries the state — no stale describedby target.
      exportBtn.removeAttribute("aria-describedby");
    }
  }

  function setExporting(on: boolean): void {
    exporting = on;
    exportBtn.textContent = on ? t("opt.exporting") : t("opt.export");
    exportBtn.disabled = running || on || !deps.getResult();
    syncControls();
  }

  /** Export uses the same primary gate: claim it so other tabs disable with a reason. */
  let exportTimer: ReturnType<typeof setTimeout> | null = null;

  function clearExportTimer(): void {
    if (exportTimer) {
      clearTimeout(exportTimer);
      exportTimer = null;
    }
  }

  /** Timeout never frees the gate: the backend still owns it, so keep waiting. */
  function armExportTimer(): void {
    clearExportTimer();
    exportTimer = setTimeout(() => {
      exportTimer = null;
      if (!exporting) return;
      setLog(t("job.stillRunning"));
      notify(t("job.stillRunning"), "info");
      armExportTimer();
    }, RUN_TIMEOUT_MS);
  }

  function stopExporting(): void {
    clearExportTimer();
    pendingDst = null;
    releaseJob("export");
    setExporting(false);
  }

  /**
   * Explicit export: the pipeline always starts from the source model and
   * writes into `.zig-cache/…` (the source is never modified) — this copies
   * the finished file wherever the user wants it.
   */
  async function saveAs(outPath: string): Promise<void> {
    if (exporting) {
      notify(t("opt.exportBusy"), "error");
      return;
    }
    const other = getJob();
    if (other.kind !== null) {
      notify(t("job.busyNote", { job: t(jobLabelKey(other.kind)) }), "error");
      return;
    }
    const dst = await pickSaveTarget(outPath);
    if (!dst) return; // cancel, no host, or dialog failure (already toasted)
    if (!claimJob("export")) {
      const owner = getJob().kind;
      notify(
        owner ? t("job.busyNote", { job: t(jobLabelKey(owner)) }) : t("opt.exportBusy"),
        "error",
      );
      return;
    }
    setExporting(true);
    pendingDst = dst;
    armExportTimer();
    setLog(t("opt.exportingTo", { path: dst }));
    try {
      await app.bridge.exportTo(outPath, dst);
    } catch (err) {
      stopExporting();
      notifyExportError(err);
    }
  }

  /**
   * "This optimization didn't please me": deletes the result file on the host
   * and forgets the artifact. The report numbers stay — only the file (and
   * everything pointing at it) goes: the banner hides, Export disables,
   * Split falls back to side-by-side, and a view of the deleted file returns
   * to the source.
   */
  async function discardResult(outPath: string): Promise<void> {
    try {
      await app.bridge.discardFile(outPath);
    } catch (err) {
      notify(t("opt.discardFail", { message: errMessage(err) }), "error");
      return;
    }
    deps.onDiscarded(outPath);
  }

  function stopJob(): void {
    jobSession.clearTimeout();
    stopProgress?.();
    stopProgress = null;
    if (jobKind) jobSession.end(jobKind);
    jobKind = null;
    jobToken = -1;
    cancelling = false;
    setRunning(false);
  }

  /**
   * Asks the host to stop the in-flight job. The gate frees only on the
   * terminal done event, so nothing releases here. A refused/failed request
   * restores Cancel (never stuck in "Cancelling…") while the job keeps
   * running; the running+kind guard keeps a late RPC from touching a job
   * that already finished meanwhile.
   */
  async function cancelJob(): Promise<void> {
    if (!running || cancelling || jobKind === null) return;
    const kind: JobKind = jobKind;
    cancelling = true;
    syncCancelBtn();
    setProgress(t("job.cancelling"), progressPct);
    setLog(t("job.cancelling"));
    const result = await jobSession.requestCancel(
      kind,
      jobToken,
      () => app.bridge.cancelJob().then((res) => res.cancelled),
      (err) => notify(t("job.cancelFail", { message: errMessage(err) }), "error"),
    );
    if (!result.active) return; // finished while the RPC flew
    if (!result.accepted) {
      cancelling = false;
      syncCancelBtn();
      setProgress(t("job.stillRunning"), progressPct);
      setLog(t("job.stillRunning"));
      if (!result.failed) notify(t("job.stillRunning"), "info");
    }
    // Accepted: the terminal done event (ok:false, error:"Cancelled") frees
    // the gate. Still here if the RPC threw — the job keeps running.
  }

  /** Timeout never frees the gate: the terminal done event is contractually
   * guaranteed, so a missing one means the backend is still working — keep
   * waiting (and keep Cancel available) instead of releasing prematurely. */
  function armDoneTimer(): void {
    jobSession.armTimeout(jobToken, () => {
      if (!running) return;
      setProgress(t("job.stillRunning"), progressPct);
      setLog(t("job.stillRunning"));
      notify(t("job.stillRunning"), "info");
      armDoneTimer();
    });
  }

  /** Neutral end of a user-cancelled job: info, never error; result kept. */
  function finishCancelled(): void {
    stopJob();
    resetSub();
    stageActive = null;
    stageDoneAll = false;
    freezeClock();
    setProgress(t("job.cancelled"), 0);
    setLog(t("job.cancelled"));
    notify(t("job.cancelled"), "info");
  }

  function finishJobError(message: string): void {
    stopJob();
    resetSub();
    resetStages();
    freezeClock();
    setProgress(t("common.failed"), 0);
    notify(t("opt.failedMsg", { message }), "error");
  }

  async function loadOptimized(outPath: string): Promise<void> {
    return viewResult(outPath);
  }

  /** Loads a finished file into the right compare pane (result or LOD rung). */
  async function viewResult(outPath: string): Promise<void> {
    if (!app.bridge.live) {
      deps.dual.loadRightDemo();
      return;
    }
    try {
      await deps.dual.loadRightLive(await app.bridge.loadBytes(outPath));
    } catch (err) {
      notify(t("opt.loadOptFail", { message: errMessage(err) }), "error");
    }
  }

  // The host runs the pipeline off the UI thread and reports back here. This
  // fires even when the user switched tabs meanwhile; the closure state is
  // kept alive by the mounted tab.
  const offDone = app.bridge.onOptimizeDone((event) => {
    if (!running || jobKind !== "optimize") return;
    if (!event.ok) {
      if (isCancelledError(event.error)) {
        finishCancelled();
        return;
      }
      finishJobError(event.error);
      return;
    }
    stopJob();
    resetSub();
    stageActive = "done";
    stageDoneAll = true;
    freezeClock(event.result.report.total_secs);
    setProgress(t("common.done"), 100);
    deps.onFinished(event.result);
    void loadOptimized(event.result.out_path);
    notify(t("opt.finished"), "ok");
  });

  // The ladder this tab asked for reports back here (same threading notes as
  // the optimize run above). Rungs arrive as `progress` with
  // `sub: {label:"lods", done, total}`; the table lands in one `lodsDone`.
  const offLodsDone = app.bridge.onLodsDone((event) => {
    if (!running || jobKind !== "lods") return;
    if (!event.ok) {
      if (isCancelledError(event.error)) {
        finishCancelled();
        return;
      }
      stopJob();
      resetSub();
      resetStages();
      freezeClock();
      setProgress(t("common.failed"), 0);
      notify(t("opt.lodsFailedMsg", { message: event.error }), "error");
      return;
    }
    stopJob();
    resetSub();
    stageActive = "done";
    stageDoneAll = true;
    const total = event.results.reduce((acc, item) => acc + (item.secs ?? 0), 0);
    freezeClock(total > 0 ? total : undefined);
    setProgress(t("common.done"), 100);
    deps.onLodsFinished(event.results);
    notify(t("opt.lodsFinished"), "ok");
  });

  // The copy this tab asked for (matched by dst so the Textures tab's exports
  // don't double-notify here). `notify` fans out to the toast + status bar.
  const offExport = app.bridge.onExportDone((event) => {
    if (exporting && pendingDst != null) {
      if (event.ok && event.dst === pendingDst) {
        stopExporting();
        setLog(t("opt.savedTo", { path: event.dst }));
        notify(t("opt.savedTo", { path: event.dst }), "ok");
      } else if (!event.ok) {
        stopExporting();
        notify(t("opt.exportFail", { message: event.error }), "error");
      }
    }
  });

  async function loadSource(path: string): Promise<void> {
    if (chipSource !== path) {
      chipSource = path;
      resetStages();
    }
    sourceLabel.textContent = t("opt.sourceLabel", { path });
    sourceLabel.title = path;
    syncSourceHead();
    deps.dual.syncEmptyHint();
    deps.refreshTexExtra();
    try {
      if (app.bridge.live)
        await deps.dual.loadLeftLive(await app.bridge.loadBytes(path), modelExt(path));
      else deps.dual.loadLeftDemo();
      deps.dual.hideOpenHint();
    } catch (err) {
      notify(t("opt.loadFail", { message: errMessage(err) }), "error");
      deps.dual.showOpenHint();
    }
    syncControls();
  }

  /** Images of the optimize source (cached info when it matches, else fresh). */
  async function sourceImages(): Promise<ImageInfo[] | null> {
    const src = app.sourcePath;
    if (!src) return null;
    try {
      const info: Info | null =
        app.info && app.info.file === src ? app.info : await app.bridge.info(src);
      return info?.vram.images ?? null;
    } catch {
      return null;
    }
  }

  /** Guard: textures step on an already-KTX2 source would silently skip. */
  function showGuard(note: string, onRun: () => void): void {
    guardBox.replaceChildren(
      el("div", { text: note }),
      el(
        "div",
        { class: "row" },
        el("button", {
          class: "small primary",
          text: t("common.runAnyway"),
          onclick: () => {
            guardBox.hidden = true;
            guardBox.replaceChildren();
            onRun();
          },
        }),
        el("button", {
          class: "small",
          text: t("common.cancel"),
          onclick: () => {
            guardBox.hidden = true;
            guardBox.replaceChildren();
          },
        }),
      ),
    );
    guardBox.hidden = false;
  }

  async function maybeRun(): Promise<void> {
    const path = app.sourcePath;
    if (!path || running) return;
    if (steps().textures.enabled && !steps().textures.reencode_ktx2) {
      const images = await sourceImages();
      if (images && images.length > 0 && !images.some(isEncodableImage)) {
        showGuard(t("opt.ktx2Guard"), () => void doRun());
        setLog(t("opt.guardBlocked"));
        return;
      }
    }
    await doRun();
  }

  /** Rungs from the source: `optimizeLODs(path, spec, "[0.5,0.25,0.1]")`. */
  const LOD_LADDER = [0.5, 0.25, 0.1];

  function forwardSub(p: {
    sub?: { label: string; done: number; total: number };
  }): { label: string; done: number; total: number } | undefined {
    if (p.sub?.label === "texture" || p.sub?.label === "lods") {
      return { label: p.sub.label, done: p.sub.done, total: p.sub.total };
    }
    return undefined;
  }

  async function doRun(): Promise<void> {
    const path = app.sourcePath;
    if (!path || running) return;
    const other = getJob();
    if (other.kind !== null) {
      notify(t("job.busyNote", { job: t(jobLabelKey(other.kind)) }), "error");
      return;
    }
    const specSteps = buildSpec(steps());
    if (specSteps.length === 0) {
      notify(t("opt.pickStep"), "error");
      return;
    }
    const specJson = JSON.stringify({ steps: specSteps });
    stopProgress?.();
    stopProgress = null;
    const token = jobSession.begin("optimize");
    if (token === null) {
      const owner = getJob().kind;
      notify(t("job.busyNote", { job: t(jobLabelKey(owner ?? "optimize")) }), "error");
      return;
    }
    jobToken = token;
    jobKind = "optimize";
    setRunning(true);
    /* The previous result stays until the new one lands: a cancelled run
     * must not lose it (deps.onRunStarted no longer clears). */
    deps.onRunStarted();
    resetSub();
    stagePlan = planStages(specSteps);
    stageActive = "load";
    stageDoneAll = false;
    renderChips();
    setProgress(t("opt.starting"), 0);
    try {
      const call = await app.bridge.optimizeCustom(path, specJson, FALLBACK_PRESET, (p) => {
        if (running) setProgress(p.step || t("opt.runningShort"), p.pct, forwardSub(p));
      });
      if (call.started) {
        // Background job: Run stays disabled until optimizeDone arrives.
        stopProgress = call.stopProgress;
        if (!running) {
          // Timed out/re-enabled while the call was in flight.
          stopProgress();
          stopProgress = null;
          return;
        }
        setProgress(t("opt.runningShort"), 0);
        setLog(t("opt.runningBg"));
        armDoneTimer();
        return;
      }

      // Older hosts: the call itself returned the finished report.
      stopJob();
      resetSub();
      stageActive = "done";
      stageDoneAll = true;
      freezeClock(call.result.report.total_secs);
      setProgress(t("common.done"), 100);
      deps.onFinished(call.result);
      void loadOptimized(call.result.out_path);
      notify(t("opt.finished"), "ok");
    } catch (err) {
      stopJob();
      resetSub();
      resetStages();
      if (isBusyError(err)) {
        setProgress(t("opt.runningShort"), 0);
        notify(t("opt.busyMsg"), "error");
      } else {
        freezeClock();
        setProgress(t("common.failed"), 0);
        notify(t("opt.failedMsg", { message: errMessage(err) }), "error");
      }
    }
  }

  runBtn.addEventListener("click", () => void maybeRun());

  exportBtn.addEventListener("click", () => {
    const res = deps.getResult();
    if (res) void saveAs(res.out_path);
  });

  // Escape cancels the in-flight optimize/LOD job. Editable fields and other
  // overlays own Escape first; hidden tabs never act (they stay mounted with
  // display:none), and held keys don't repeat the cancel.
  const onKey = (ev: KeyboardEvent): void => {
    if (ev.key !== "Escape" || ev.repeat || !isTabVisible(panel)) return;
    if (isFormTarget(ev.target) || isOverlayOpen()) return;
    if (running && !cancelling) void cancelJob();
  };
  document.addEventListener("keydown", onKey);

  // Another tab claimed the gate (encode/apply): reflect it in the buttons.
  const offJob = onJobChange(() => syncControls());

  /* ------------------------------------------------------------ LOD ladder */

  async function generateLods(): Promise<void> {
    const path = app.sourcePath;
    if (!path || running) return;
    if (!app.bridge.live) {
      notify(t("opt.lodsDemo"), "error");
      return;
    }
    const other = getJob();
    if (other.kind !== null) {
      notify(t("job.busyNote", { job: t(jobLabelKey(other.kind)) }), "error");
      return;
    }
    // The current form spec is the base: same steps, simplify overridden per
    // rung on the host. Each rung starts from the source — no compounding.
    const specSteps = buildSpec(steps());
    if (specSteps.length === 0) {
      notify(t("opt.pickStep"), "error");
      return;
    }
    const specJson = JSON.stringify({ steps: specSteps });
    stopProgress?.();
    stopProgress = null;
    const token = jobSession.begin("lods");
    if (token === null) {
      const owner = getJob().kind;
      notify(t("job.busyNote", { job: t(jobLabelKey(owner ?? "lods")) }), "error");
      return;
    }
    jobToken = token;
    jobKind = "lods";
    setRunning(true);
    deps.onLodsStarted();
    resetSub();
    stagePlan = planStages(specSteps);
    stageActive = "load";
    stageDoneAll = false;
    renderChips();
    setProgress(t("opt.starting"), 0);
    try {
      const call = await app.bridge.optimizeLODs(
        path,
        specJson,
        JSON.stringify(LOD_LADDER),
        (p) => {
          if (running) setProgress(p.step || t("opt.runningShort"), p.pct, forwardSub(p));
        },
      );
      if (call.started) {
        // Background job: both buttons stay disabled until lodsDone arrives.
        stopProgress = call.stopProgress;
        if (!running) {
          stopProgress();
          stopProgress = null;
          return;
        }
        setProgress(t("opt.runningShort"), 0);
        setLog(t("opt.runningBg"));
        armDoneTimer();
        return;
      }

      // Older hosts: the call itself returned the finished ladder.
      stopJob();
      resetSub();
      stageActive = "done";
      stageDoneAll = true;
      const total = call.result.reduce((acc, item) => acc + (item.secs ?? 0), 0);
      freezeClock(total > 0 ? total : undefined);
      setProgress(t("common.done"), 100);
      deps.onLodsFinished(call.result);
      notify(t("opt.lodsFinished"), "ok");
    } catch (err) {
      stopJob();
      resetSub();
      resetStages();
      if (isBusyError(err)) {
        setProgress(t("opt.runningShort"), 0);
        notify(t("opt.busyMsg"), "error");
      } else {
        freezeClock();
        setProgress(t("common.failed"), 0);
        notify(t("opt.lodsFailedMsg", { message: errMessage(err) }), "error");
      }
    }
  }

  return {
    panel,
    exportNote,
    edit,
    isInternalEdit: () => internalEdit,
    syncControls,
    syncSourceHead,
    syncTexts: () => {
      optSectionHead.textContent = t("opt.section");
      syncSourceHead();
      runBtn.textContent = running ? t("opt.running") : t("opt.run");
      lodBtn.textContent = running ? t("opt.lodsRunning") : t("opt.lods");
      lodBtn.title = t("opt.lodsTitle");
      cancelBtn.title = t("job.cancelTitle");
      syncCancelBtn();
      exportBtn.textContent = exporting ? t("opt.exporting") : t("opt.export");
      exportNote.textContent = t("opt.exportNote");
      syncControls();
      renderProgress();
      renderChips();
    },
    loadSource,
    saveAs,
    discardResult,
    viewResult,
    dispose: () => {
      document.removeEventListener("keydown", onKey);
      offDone();
      offLodsDone();
      offExport();
      offLog();
      offJob();
      // Unmount never frees an in-flight gate: the backend still owns it.
      // (Tabs live for the app lifetime; this only matters for HMR/tests.)
      if (!running) stopJob();
      else {
        jobSession.clearTimeout();
        clearExportTimer();
        stopProgress?.();
        stopProgress = null;
      }
    },
  };
}
