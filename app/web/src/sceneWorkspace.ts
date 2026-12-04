/**
 * Minimal shared Babylon scene workspace.
 *
 * A Babylon Engine owns ONE WebGL context/canvas, and this UI has three live
 * canvases (Viewer, Optimize source, Optimize result) plus a split-wipe mode
 * that stacks two canvases with independent cameras. A single Engine/Scene
 * cannot serve them without rewriting the compare layout and the headless
 * `panes()`/`setCompareMode()` contract, so this module provides the safe
 * shared layer instead: one registry of live ViewerScenes, one environment
 * URL, and a helper for the scene the inspector belongs to.
 */
import type { Scene } from "@babylonjs/core/scene";
import type { ViewerScene } from "./viewer";

const scenes = new Set<ViewerScene>();

/** Registers a live scene; returns its unregister callback. */
export function registerViewerScene(scene: ViewerScene): () => void {
  scenes.add(scene);
  return () => {
    scenes.delete(scene);
  };
}

/** All live ViewerScenes (Viewer tab + Optimize panes), in construction order. */
export function viewerScenes(): readonly ViewerScene[] {
  return Array.from(scenes);
}

/** The scene the inspector belongs to (Viewer tab), if it is live. */
export function primaryScene(): Scene | null {
  for (const scene of scenes) {
    if (scene.label === "viewer") return scene.scene;
  }
  return null;
}

/** Shared vendored IBL URL (one copy for every scene workspace). */
export function sharedEnvironmentUrl(): string {
  return new URL("env/environmentSpecular.env", document.baseURI).href;
}
