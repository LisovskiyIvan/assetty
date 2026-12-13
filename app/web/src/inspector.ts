/**
 * Babylon Inspector v2, inline inside the Viewer tab's canvas pane.
 *
 * The inspector is loaded lazily (`import("@babylonjs/inspector")` only when
 * first opened) so the React/FluentUI payload never delays app start.
 *
 * It uses `layoutMode: "inline"` with NO `containerElement`: the inspector
 * wraps the rendering canvas's parent (`.canvas-wrap`), so the stock layout —
 * Scene Explorer LEFT, canvas CENTER, Properties/Debug/Statistics/Tools
 * RIGHT — shares one ServiceContainer and one SelectionService (clicking a
 * node in the tree drives the properties pane; two `ShowInspector` instances
 * on one scene cannot coexist anyway — the second disposes the first, see
 * `InspectorTokens` in the inspector bundle). On dispose the inspector
 * restores the wrap's original children, so the canvas never gets stranded.
 *
 * Pane widths are fixed-but-sane (300/360, min 240/260) and resizable through
 * the inspector's own drag handles; the engine follows resizes through
 * `autoResizeEngine` plus the ViewerScene ResizeObserver.
 */
import type { Scene } from "@babylonjs/core/scene";
import { t } from "./i18n";
import { notify } from "./notify";
import { inspectorOpenPref, setInspectorOpenPref, themeMode } from "./settings";
import { errMessage } from "./guards";
import { el } from "./ui";

interface InspectorToken {
  dispose(): Promise<void>;
  readonly isDisposed: boolean;
}

type ShowInspectorFn = (scene: Scene, options: Record<string, unknown>) => InspectorToken;

export function createInspectorDock(onChange?: (open: boolean) => void): InspectorDock {
  return new InspectorDock(onChange);
}

export class InspectorDock {
  private token: InspectorToken | null = null;
  private scene: Scene | null = null;
  private busy = false;
  private readonly onChange?: (open: boolean) => void;

  constructor(onChange?: (open: boolean) => void) {
    this.onChange = onChange;
  }

  get isOpen(): boolean {
    return this.token !== null && !this.token.isDisposed;
  }

  /** Scene the open inspector is bound to (null when closed). */
  get boundScene(): Scene | null {
    return this.isOpen ? this.scene : null;
  }

  /** Opens the inspector for `scene` (or closes it when already open). */
  async toggle(scene: Scene | null): Promise<boolean> {
    if (this.busy) return this.isOpen;
    if (this.isOpen) {
      await this.hide();
      return false;
    }
    if (!scene) {
      notify(t("toast.inspectorNeedScene"), "error");
      return false;
    }
    this.busy = true;
    try {
      const mod = (await import("@babylonjs/inspector")) as unknown as {
        ShowInspector?: ShowInspectorFn;
      };
      if (typeof mod.ShowInspector !== "function") {
        throw new Error("inspector bundle has no ShowInspector()");
      }
      // No containerElement: inline mode wraps the rendering canvas's parent,
      // yielding explorer | canvas | properties with a shared selection.
      this.token = mod.ShowInspector(scene, {
        layoutMode: "inline",
        autoResizeEngine: true,
        // The inspector has its own Fluent theme: follow the app's current one.
        themeMode: themeMode(),
        disableTeachingMoments: true,
        leftPaneDefaultWidth: 300,
        leftPaneMinWidth: 240,
        rightPaneDefaultWidth: 360,
        rightPaneMinWidth: 260,
      });
      this.scene = scene;
      this.onChange?.(true);
      return true;
    } catch (err) {
      this.token = null;
      this.scene = null;
      this.onChange?.(false);
      notify(t("toast.inspectorFail", { message: errMessage(err) }), "error");
      return false;
    } finally {
      this.busy = false;
    }
  }

  async show(scene: Scene | null): Promise<boolean> {
    if (this.isOpen) return true;
    return await this.toggle(scene);
  }

  async hide(): Promise<void> {
    const token = this.token;
    this.token = null;
    this.scene = null;
    if (token && !token.isDisposed) {
      try {
        await token.dispose();
      } catch (err) {
        notify(t("toast.inspectorCloseFail", { message: errMessage(err) }), "error");
      }
    }
    this.onChange?.(false);
  }

  /** Called when the inspected scene goes away. */
  async detach(): Promise<void> {
    if (this.scene) await this.hide();
  }
}

/**
 * Session policy for the inspector, moved out of the shell: the shell only
 * routes tabs; this controller owns the button, the leave/return state and the
 * two window lifecycle hooks. The open/closed preference stays in settings.
 */
export interface InspectorController {
  readonly dock: InspectorDock;
  readonly button: HTMLButtonElement;
  readonly wasOpenOnLeave: boolean;
  toggle(): Promise<void>;
  onTabSelected(id: string): void;
  syncChrome(): void;
}

export function createInspectorController(opts: {
  root: HTMLElement;
  getScene: () => Scene | null;
  isViewerActive: () => boolean;
  showViewer: () => void;
  /**
   * Notified from syncChrome (the single choke point for toggle/show/hide/
   * detach/leave-viewer/auto-open transitions) so the shell can keep the
   * bound scene's render loop running while edits land.
   */
  onInspectorOpenChange?: (open: boolean) => void;
}): InspectorController {
  const dock = createInspectorDock(() => syncChrome());
  /** The inspector was open when the user left the Viewer tab (session-only). */
  let leftWithOpen = false;
  /** A tab return is waiting for the scene/load to re-open against. */
  let pendingReopen = false;

  const button = el("button", {
    class: "small",
    i18n: "topbar.inspector",
    i18nTitle: "topbar.inspectorTitle",
    onclick: () => void toggle(),
  }) as HTMLButtonElement;

  function syncChrome(): void {
    const open = dock.isOpen;
    button.classList.toggle("active", open);
    opts.root.classList.toggle("inspector-open", open);
    opts.onInspectorOpenChange?.(open);
  }

  async function toggle(): Promise<void> {
    if (!opts.getScene()) opts.showViewer();
    const scene = opts.getScene();
    // The inspector lazy-loads its bundle: show the busy state so a second
    // click during the import isn't silently swallowed.
    button.disabled = true;
    button.setAttribute("aria-busy", "true");
    try {
      await dock.toggle(scene);
      // A manual toggle is an explicit preference: persist it (a no-scene
      // toggle only reports the missing model and must not clobber it).
      if (scene) setInspectorOpenPref(dock.isOpen);
    } finally {
      button.disabled = false;
      button.removeAttribute("aria-busy");
      syncChrome();
    }
  }

  window.addEventListener("assetty:scene-disposing", (ev) => {
    const scene = (ev as CustomEvent).detail?.scene ?? null;
    if (scene && dock.boundScene === scene) {
      void dock.detach().then(() => syncChrome());
    }
  });

  window.addEventListener("assetty:viewer-loaded", () => {
    if (!opts.isViewerActive() || dock.isOpen) {
      pendingReopen = false;
      return;
    }
    const scene = opts.getScene();
    if (!scene) return;
    if (pendingReopen || inspectorOpenPref()) {
      pendingReopen = false;
      void dock.show(scene).then(() => syncChrome());
    }
  });

  function onTabSelected(id: string): void {
    if (id !== "viewer") {
      pendingReopen = false;
      if (dock.isOpen) {
        // The inspector belongs to the Viewer scene: leaving hides it, but a
        // return re-opens the same config (tracked by `leftWithOpen`).
        leftWithOpen = true;
        void dock.hide().then(() => syncChrome());
      }
      return;
    }
    if (!leftWithOpen) return;
    leftWithOpen = false;
    pendingReopen = true;
    const scene = opts.getScene();
    if (scene) {
      pendingReopen = false;
      void dock.show(scene).then(() => syncChrome());
    }
  }

  syncChrome();
  return {
    dock,
    button,
    get wasOpenOnLeave() {
      return leftWithOpen;
    },
    toggle,
    onTabSelected,
    syncChrome,
  };
}
