/**
 * Viewer tab: pure Babylon canvas.
 *
 * Scene exploration lives in the Babylon inspector (⌘I / topbar button); the
 * model summary lives in the status bar. This tab only owns the canvas, its
 * empty state and the load lifecycle.
 */
import { app } from "../app";
import { el, openHintState } from "../ui";
import { bindI18n, t } from "../i18n";
import { ViewerScene, modelExt } from "../viewer";
import type { AbstractMesh } from "@babylonjs/core/Meshes/abstractMesh";
import type { TabHandle } from "./types";
import { errMessage } from "../guards";

/**
 * Generation counter: every `view` event / loadPath entry bumps it, and each
 * async reply checks its own id before touching the UI, so a stale
 * loadBytes/info reply can never overwrite a newer file's view.
 */
let viewSeq = 0;

export function mountViewer(): TabHandle {
  const root = el("div", { class: "tab-body canvas-only" });
  const main = el("div", { class: "tab-main" });
  const wrap = el("div", { class: "canvas-wrap" });
  const canvas = el("canvas", { id: "viewer-canvas" });
  const label = el("div", { class: "canvas-label", text: t("viewer.noFile") });
  const loading = el("div", { class: "loading", text: t("viewer.loading") });
  const shapeToolbar = el("div", { class: "viewer-shape-toolbar" });
  shapeToolbar.hidden = true;

  const sphereBtn = el("button", { class: "active", i18n: "viewer.shapeSphere" });
  const cubeBtn = el("button", { i18n: "viewer.shapeCube" });
  const planeBtn = el("button", { i18n: "viewer.shapePlane" });

  function setShape(shape: "sphere" | "cube" | "plane"): void {
    sphereBtn.classList.toggle("active", shape === "sphere");
    cubeBtn.classList.toggle("active", shape === "cube");
    planeBtn.classList.toggle("active", shape === "plane");
    viewer?.setPreviewShape(shape);
  }

  sphereBtn.onclick = () => setShape("sphere");
  cubeBtn.onclick = () => setShape("cube");
  planeBtn.onclick = () => setShape("plane");
  shapeToolbar.append(sphereBtn, cubeBtn, planeBtn);

  const openHint = openHintState(() => void app.pickAndOpen(), "viewer.openHint", true);
  openHint.hidden = true;
  wrap.append(canvas, label, loading, shapeToolbar, openHint);
  main.append(wrap);
  root.append(main);

  let viewer: ViewerScene | null = null;
  let pendingPath: string | null = app.viewPath;
  let pickedBound = false;

  const showLoading = (on: boolean, text?: string) => {
    loading.textContent = text ?? t("viewer.loading");
    loading.classList.toggle("show", on);
  };

  async function loadPath(path: string): Promise<void> {
    const seq = ++viewSeq;
    const stale = (): boolean => seq !== viewSeq;
    const v = viewer;
    if (!v) return;
    shapeToolbar.hidden = true;
    label.textContent = path;
    showLoading(true, t("viewer.loadingPath", { path }));
    try {
      if (app.bridge.live) {
        const b64 = await app.bridge.loadBytes(path);
        if (stale()) return;
        await v.loadBase64(b64, modelExt(path));
        if (stale()) return;
        const isTex = v.isTextureSession();
        shapeToolbar.hidden = !isTex;
        if (isTex) setShape("sphere");
        // Successful viewer model load: the shell opens the inspector.
        // (Demo and failed loads stay quiet.)
        window.dispatchEvent(new CustomEvent("assetty:viewer-loaded"));
      } else {
        v.loadDemo();
      }
      if (stale()) return;
      openHint.hidden = true;
      label.textContent = app.bridge.live ? path : t("viewer.demoScenePath", { path });
    } catch (err) {
      if (stale()) return;
      app.toast(t("viewer.loadFailedMsg", { message: errMessage(err) }), "error");
      label.textContent = t("viewer.loadFailed");
      openHint.hidden = false;
    } finally {
      // A superseded reply must not hide the newer load's spinner.
      if (!stale()) showLoading(false);
    }

    if (stale()) return;
    try {
      const info = await app.bridge.info(path);
      if (stale()) return;
      app.setInfo(info);
    } catch (err) {
      if (stale()) return;
      app.setInfo(null);
      app.toast(t("viewer.infoFailed", { message: errMessage(err) }), "error");
    }

    if (!pickedBound) {
      pickedBound = true;
      v.scene.onPointerObservable.add((pi) => {
        if (pi.type !== 1) return; // POINTERDOWN
        v.selectMesh((pi.pickInfo?.pickedMesh as AbstractMesh | null) ?? null);
      });
    }
  }

  const offView = app.on("view", (d) => {
    pendingPath = d.path;
    if (viewer) void loadPath(d.path);
  });

  return {
    el: root,
    activate: () => {
      bindI18n(root);
      if (!viewer) {
        try {
          viewer = new ViewerScene(canvas, "viewer");
          app.setViewer(viewer);
          if (pendingPath) {
            void loadPath(pendingPath);
          } else if (!app.bridge.live) {
            viewer.loadDemo();
            shapeToolbar.hidden = true;
            label.textContent = t("viewer.demoScene");
          } else {
            openHint.hidden = false;
          }
        } catch (err) {
          const reason = errMessage(err);
          wrap.append(el("div", { class: "empty", text: t("viewer.webglFail", { reason }) }));
          app.toast(t("viewer.webglFail", { reason }), "error");
        }
      } else {
        viewer.resume();
        // The canvas was hidden while another tab was active; the observer's
        // 0×0 reports were ignored, so force a re-sync now that it is visible.
        viewer.forceResize();
      }
    },
    deactivate: () => viewer?.pause(),
    dispose: () => {
      offView();
      if (viewer) {
        app.setViewer(null);
        viewer.dispose();
        viewer = null;
      }
    },
  };
}
