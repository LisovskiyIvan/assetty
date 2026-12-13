/**
 * Shared Babylon scene workspace: ONE Engine, several registered views.
 *
 * Babylon's Engine owns a single WebGL context. `registerView(canvas, camera)`
 * renders each child canvas into that context and copies the result into a
 * 2D context on the child. The Engine's constructor canvas is a hidden master
 * ("working") canvas and is never displayed: every visible canvas is a view.
 *
 * This module owns that engine, its single render loop, view registration and
 * input focus (Babylon routes pointer input and picking through
 * `engine.inputElement`, so only the focused scene keeps its controls).
 */
import { Engine } from "@babylonjs/core/Engines/engine";
// Registers registerView/unRegisterView/activeView on AbstractEngine (tree-shaken
// out of the engine module itself).
import "@babylonjs/core/Engines/AbstractEngine/abstractEngine.views";
import type { Camera } from "@babylonjs/core/Cameras/camera";
import type { Scene } from "@babylonjs/core/scene";
import type { ViewerScene } from "./viewer";

/** Structural shape of Babylon's EngineView (avoids a deep type import). */
interface ViewLike {
  target: HTMLCanvasElement;
  camera?: Camera | Camera[];
  enabled: boolean;
}

interface ViewRecord {
  canvas: HTMLCanvasElement;
  scene: Scene;
  camera: Camera;
  view: ViewLike;
  onFrame: () => void;
  abort: AbortController;
}

export interface SceneViewHandle {
  readonly view: ViewLike;
  release(): void;
}

const scenes = new Set<ViewerScene>();
const records = new Map<HTMLCanvasElement, ViewRecord>();
const recordsByScene = new Map<Scene, ViewRecord>();

let engine: Engine | null = null;
let masterCanvas: HTMLCanvasElement | null = null;
let owners = 0;
let loopRunning = false;
let focusedCanvas: HTMLCanvasElement | null = null;

/** Creates the hidden master canvas and the single Engine, once. */
function createEngine(): Engine {
  const canvas = document.createElement("canvas");
  canvas.width = 1024;
  canvas.height = 768;
  canvas.style.display = "none";
  canvas.setAttribute("aria-hidden", "true");
  (document.body ?? document.documentElement).append(canvas);
  masterCanvas = canvas;

  const eng = new Engine(canvas, true, {
    antialias: true,
    // DPR is clamped by hand (adaptToDeviceRatio would render at the full
    // device ratio in every view, and HighlightLayer blur on top).
    adaptToDeviceRatio: false,
    stencil: true,
    premultipliedAlpha: false,
    powerPreference: "high-performance",
  });
  const dpr = Math.min(window.devicePixelRatio || 1, 1.5);
  eng.setHardwareScalingLevel(1 / dpr);
  return eng;
}

/** Acquires the shared engine; the caller must release it exactly once. */
export function acquireEngine(): Engine {
  if (!engine) engine = createEngine();
  owners++;
  return engine;
}

/** Releases one owner; the engine is disposed when the last owner leaves. */
export function releaseEngine(): void {
  owners = Math.max(0, owners - 1);
  if (owners > 0 || !engine) return;
  stopLoop();
  for (const rec of Array.from(records.values())) rec.abort.abort();
  if (engine) {
    for (const rec of Array.from(records.values())) engine.unRegisterView(rec.canvas);
  }
  records.clear();
  recordsByScene.clear();
  focusedCanvas = null;
  engine.dispose();
  engine = null;
  masterCanvas?.remove();
  masterCanvas = null;
}

/** True while at least one registered view is scheduled to render. */
function hasEnabledView(): boolean {
  for (const rec of records.values()) {
    if (rec.view.enabled) return true;
  }
  return false;
}

/**
 * The one shared render loop. Babylon calls all registered render callbacks
 * once per enabled view with `engine.activeView` set to that view, so render
 * ONLY the scene behind that view (never every scene).
 */
function renderLoop(): void {
  const eng = engine;
  if (!eng || eng.isDisposed) return;
  const active = eng.activeView as ViewLike | null;
  if (!active) return;
  const camera = active.camera;
  const scene = Array.isArray(camera) ? camera[0]?.getScene() : camera?.getScene();
  const rec = (scene && recordsByScene.get(scene)) || records.get(active.target);
  if (!rec || !rec.view.enabled) return;
  try {
    rec.scene.render();
  } finally {
    rec.onFrame();
  }
  if (!hasEnabledView()) stopLoop();
}

function startLoop(): void {
  if (!engine || loopRunning) return;
  loopRunning = true;
  engine.runRenderLoop(renderLoop);
}

function stopLoop(): void {
  if (!engine || !loopRunning) return;
  loopRunning = false;
  engine.stopRenderLoop(renderLoop);
}

/**
 * Gives one canvas input focus. Babylon ignores the element passed to
 * `camera.attachControl(canvas, ...)`: pointer input, scene picking and the
 * picking rect all follow `engine.inputElement`. Detach every other scene,
 * switch the element, then reattach the focused scene and its camera.
 */
function focusCanvas(canvas: HTMLCanvasElement): void {
  const eng = engine;
  const rec = records.get(canvas);
  if (!eng || !rec || focusedCanvas === canvas) return;
  focusedCanvas = canvas;
  for (const other of records.values()) {
    other.scene.detachControl();
    other.camera.detachControl();
  }
  eng.inputElement = canvas;
  rec.scene.attachControl();
  rec.camera.attachControl(canvas, true);
}

/** Registers a view for one scene/camera pair; returns its release handle. */
export function registerSceneView(
  canvas: HTMLCanvasElement,
  scene: Scene,
  camera: Camera,
  onFrame: () => void,
): SceneViewHandle {
  const eng = acquireEngine();
  const view = eng.registerView(canvas, camera) as ViewLike;
  const abort = new AbortController();
  const rec: ViewRecord = { canvas, scene, camera, view, onFrame, abort };
  records.set(canvas, rec);
  recordsByScene.set(scene, rec);

  const focus = (): void => focusCanvas(canvas);
  for (const event of ["pointerdown", "pointerenter", "focus"] as const) {
    canvas.addEventListener(event, focus, { signal: abort.signal });
  }
  focusCanvas(canvas);

  return {
    view,
    release: () => {
      if (!records.has(canvas)) return;
      abort.abort();
      view.enabled = false;
      eng.unRegisterView(canvas);
      scene.detachControl();
      camera.detachControl();
      records.delete(canvas);
      recordsByScene.delete(scene);
      if (focusedCanvas === canvas) {
        focusedCanvas = null;
        const next = records.values().next().value as ViewRecord | undefined;
        if (next) focusCanvas(next.canvas);
      }
      if (!hasEnabledView()) stopLoop();
    },
  };
}

/** Schedules frames for one view (the shared loop starts on demand). */
export function enableView(canvas: HTMLCanvasElement): void {
  const rec = records.get(canvas);
  if (!rec || rec.view.enabled) return;
  rec.view.enabled = true;
  startLoop();
}

/** Stops rendering one view while its tab/pane is hidden. */
export function disableView(canvas: HTMLCanvasElement): void {
  const rec = records.get(canvas);
  if (!rec) return;
  rec.view.enabled = false;
  if (!hasEnabledView()) stopLoop();
}

/**
 * Keeps the hidden master canvas the same size as the focused view, so
 * Babylon's view renderer does not resize the WebGL context on every frame.
 */
export function resizeEngineCanvas(canvas: HTMLCanvasElement): void {
  const eng = engine;
  if (!eng) return;
  const rect = canvas.getBoundingClientRect();
  const scale = eng.getHardwareScalingLevel();
  const width = Math.floor(rect.width / scale);
  const height = Math.floor(rect.height / scale);
  if (width <= 0 || height <= 0 || !masterCanvas) return;
  // Child backing was only ever sized by Babylon's per-frame view step
  // (registerView copies the initial master size into it). If the first
  // frames ran before the window got its real allocation, the loop settles
  // with the child still at the initial size while this function has
  // already resized the master. Size the child here too — this is the
  // choke point for every resize path (RO, window resize, resume,
  // forceResize after load). Mismatch-guarded: idempotent when correct.
  if (canvas.width !== width || canvas.height !== height) {
    canvas.width = width;
    canvas.height = height;
  }
  if (masterCanvas.width !== width || masterCanvas.height !== height) {
    eng.setSize(width, height);
  }
}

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
