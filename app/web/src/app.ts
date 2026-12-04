/** Shared app state + a minimal event bus. */
import { Bridge } from "./bridge";
import { t } from "./i18n";
import { toast } from "./ui";
import { getRecentDirs, recordRecentDirFor } from "./settings";
import type { Info, OptimizeResult } from "./types";
import type { LodsItem, PresetEntry } from "./bridge/types";
import type { ViewerScene } from "./viewer";
import { errMessage } from "./guards";

/** Side-by-side vs. wipe compare; owned by App, rendered by the Optimize tab. */
export type CompareMode = "side" | "split";

export interface CompareState {
  mode: CompareMode;
  /** Divider position in percent (50 = centered). */
  split: number;
}

export interface BusEvents {
  /** optimize source changed: Open…/⌘O or "Use as source" only */
  source: { path: string };
  /** viewed model changed: source open or "View result" */
  view: { path: string };
  /** tabs should refresh from app.info / app.sourcePath */
  context: void;
}

export class App {
  readonly bridge = new Bridge();
  /** Optimize target. Set ONLY by explicit open (Open…/⌘O) or "Use as source". */
  sourcePath: string | null = null;
  /** Whatever is loaded into the viewer (source or a result). */
  viewPath: string | null = null;
  info: Info | null = null;
  viewer: ViewerScene | null = null;

  /* Single owner of the tab-visible result/selection state. Tabs render from
   * these fields; no per-tab mirrors survive a reload or a language switch. */
  /** Selected image index in the Textures tab (-1 = none). */
  selectedTexture = -1;
  /** Latest optimize/apply artifact (null after discard). */
  result: OptimizeResult | null = null;
  /** Numbers to keep in the report after a discard. */
  report: OptimizeResult | null = null;
  /** Latest LOD ladder (null before the first one). */
  lods: LodsItem[] | null = null;
  /** Compare mode + divider position shared with the Optimize dual view. */
  compare: CompareState = { mode: "side", split: 50 };
  /** Preset listing/selection (the only preset UI lives in Settings). */
  presets: PresetEntry[] = [];
  activePreset: string | null = null;
  activePresetKind: PresetEntry["kind"] = "builtin";

  private listeners = new Map<string, Set<(detail: unknown) => void>>();

  on<K extends keyof BusEvents>(event: K, cb: (detail: BusEvents[K]) => void): () => void {
    const set = this.listeners.get(event) ?? new Set();
    set.add(cb as (detail: unknown) => void);
    this.listeners.set(event, set);
    return () => set.delete(cb as (detail: unknown) => void);
  }

  emit<K extends keyof BusEvents>(event: K, detail?: BusEvents[K]): void {
    for (const cb of this.listeners.get(event) ?? []) cb(detail);
  }

  toast = toast;

  /** Opens the native picker and returns the chosen path (null on cancel/failure). */
  async pickPath(): Promise<string | null> {
    return this.pickPathAt(getRecentDirs()[0] ?? null);
  }

  /** Native picker seeded at `dir` (null = default location). */
  async pickPathAt(dir: string | null): Promise<string | null> {
    try {
      const res = await this.bridge.openDialogAt(dir);
      return res.path;
    } catch (err) {
      toast(t("toast.openFailed", { message: errMessage(err) }), "error");
      return null;
    }
  }

  /** Native picker (seeded at the most recent dir) + shared "model opened" state. */
  async pickAndOpen(): Promise<string | null> {
    const path = await this.pickPath();
    if (!path) return null;
    this.openSource(path);
    return path;
  }

  /** Native picker for a folder with textures. */
  async pickFolderAndOpen(): Promise<string | null> {
    try {
      const res = await this.bridge.openFolderDialog(getRecentDirs()[0] ?? null);
      if (!res.path) return null;
      this.openSource(res.path);
      window.dispatchEvent(new CustomEvent("assetty:select-tab", { detail: "textures" }));
      return res.path;
    } catch (err) {
      toast(t("toast.openFailed", { message: errMessage(err) }), "error");
      return null;
    }
  }

  /** Explicit open (Open…/⌘O): sets BOTH the optimize source and the view. */
  openSource(path: string): void {
    this.sourcePath = path;
    this.viewPath = path;
    // The previous model's info no longer describes what is on screen.
    this.info = null;
    try {
      recordRecentDirFor(path);
    } catch {
      // recent-dirs bookkeeping must never break an open
    }
    this.emit("source", { path });
    this.emit("view", { path });
  }

  /** Load a result into the viewer WITHOUT touching the optimize source. */
  setView(path: string): void {
    this.viewPath = path;
    this.emit("view", { path });
  }

  /** Power-user flow: keep iterating on a result. Source switches, view stays. */
  useAsSource(path: string): void {
    this.sourcePath = path;
    this.info = null;
    try {
      recordRecentDirFor(path);
    } catch {
      // recent-dirs bookkeeping must never break an open
    }
    this.emit("source", { path });
  }

  setInfo(info: Info | null): void {
    this.info = info;
    this.emit("context");
  }

  setViewer(viewer: ViewerScene | null): void {
    this.viewer = viewer;
  }
}

export const app = new App();
