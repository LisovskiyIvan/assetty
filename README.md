# assetty

A fast glTF/GLB optimization toolkit — one native binary that is both a desktop app and a CLI.

**Why:** game-ready models ship bloated — 2K PNG textures, float32 vertices, unused nodes, full animation sets. assetty takes a source model and produces a small, GPU-friendly GLB: KTX2-compressed textures, quantized geometry, pruned graph. The source file is never touched — every run reads the original and writes a new file, so you can iterate freely (512/1024, different quality, strip animations) and export only when you like the result. Everything runs locally through native encoders (basisu, meshoptimizer) on all your cores.

## Download

Grab a build from [GitHub Releases](../../releases):

| asset | platform | notes |
|---|---|---|
| `assetty-macos-arm64.zip` | macOS 12+ (Apple Silicon) | unzip, drag `assetty.app` to Applications; also used by the updater |
| `assetty-windows-x64.zip` | Windows 10/11 x64 | WebView2 preinstalled on Win10/11 |
| `assetty-linux-x64.tar.gz` | Linux x64 | needs GTK 3/4 + WebKitGTK 2.40+ (`sudo apt install libwebkitgtk-6.0-4` or `libwebkit2gtk-4.1-0`) |
| `assetty-linux-arm64.tar.gz` | Linux ARM64 | same |

On macOS, unzip and drag `assetty.app` to Applications. Double-click the app for the GUI, use **Open With → assetty** on a `.glb`/`.gltf`, or drop a model on the Dock icon. The app remains unsigned: Gatekeeper approval may still be required on the first launch.

The same binary is also the CLI. To install the `assetty` command for your user (no sudo):

```sh
sh /Applications/assetty.app/Contents/Resources/install-cli.sh
# Follow the printed PATH instruction if ~/.local/bin is not on your PATH.
assetty help
assetty info model.glb
```

Without command installation: `/Applications/assetty.app/Contents/MacOS/assetty help`. CLI commands preserve the caller's working directory and relative file paths; `help` writes to stdout.

On Windows, unpack and double-click `assetty.exe` for the GUI without a console. Keep the included `WebView2Loader.dll` beside it. Commands still work from a terminal; scripts that need reliable waiting/exit codes for this GUI-subsystem executable should use a process API such as PowerShell `Start-Process -Wait -PassThru`.

On Linux, unpack and run `sh install.sh` to install the desktop launcher, icon and CLI for your user, without sudo. The launcher opens the GUI without a terminal and accepts `.glb`/`.gltf` files. Running `./assetty` directly remains supported.

**Updates:** Settings → check for updates; on a new release the app downloads it, verifies the checksum, swaps the binary and **restarts itself** (all platforms). Releases are published per tag, not per commit.

The release manifest is **signed**: every release publishes `manifest.json` next to a detached Ed25519 signature `manifest.json.sig`. The app verifies that signature against the public key compiled into it before it believes a single byte of the manifest, so a tampered or substituted feed is refused instead of installed. See [Release signing](#release-signing).

### Build from source

Requires [Zig 0.17.1](https://ziglang.org) and [bun](https://bun.sh) (frontend build runs automatically):

```sh
git clone <repo> && cd assetty
(cd app/web && bun install)                    # once
zig build                                      # zig-out/bin/assetty (CLI + app); builds frontend too
zig build test --summary all                   # test suite
zig build -Dapp=false                          # CLI-only binary
zig build -Dtarget=x86_64-windows-gnu          # cross-compile: also aarch64-linux-gnu, x86_64-linux-gnu
zig build -Dversion=0.2.0 -Drepo=owner/name    # bake release identity
zig build -Dstrip=false                        # keep debug info (default: stripped except -Doptimize=Debug)
```

| OS | app shell | runtime deps |
|---|---|---|
| macOS | WKWebView | — |
| Windows | WebView2 | preinstalled on Win10/11; without it a native notice opens |
| Linux | WebKitGTK 2.40+ (dlopen) | GTK 3/4 + WebKitGTK; without them a native notice opens |

CLI and core compile everywhere Zig does (glibc/musl); OpenCL (basisu) is macOS-only and falls back to CPU elsewhere.

## Release signing

The update feed is authenticated. Every release publishes `manifest.json` (version + sha256 of each archive) next to `manifest.json.sig` — a detached Ed25519 signature over the manifest's exact bytes. The app verifies that signature against the public key compiled into it (`core/src/update_key.zig`, `default_public_key_hex`) before it trusts the manifest, so a tampered or substituted feed is refused instead of installed. A checksum alone would only prove the archive matches the manifest, not that either came from this project.

One-time setup by the maintainer:

```sh
zig build update-keygen          # prints "seed = <hex>" and "pub = <hex>"
```

- Put the **public** key hex into `core/src/update_key.zig` (`default_public_key_hex`) and commit it.
- Store the **seed** (the private half) as the repository secret `ASSETTY_UPDATE_SEED`. It never enters the repository.

The release workflow signs every manifest with that secret:

```sh
zig build sign-manifest -- out/manifest.json   # writes out/manifest.json.sig
```

`.github/workflows/release.yml` runs this step right after `tools/manifest.py` wrote the manifest, and fails the release when `ASSETTY_UPDATE_SEED` is missing — an unsigned manifest would be refused by every app build.

To rotate the key: generate a new pair, update `default_public_key_hex`, replace the secret, and ship a release. Apps with the old key stop trusting the feed until they update.

## Desktop app

Run `assetty` with no arguments. Tabs:

- **Viewer** — Babylon.js scene with the inspector open alongside (scene tree left, properties right, model centered). Drag & drop a `.glb`/`.gltf` anywhere to open it; `⌘O`/Open picks from your recent folders. A `.gltf` opened from disk has its sibling `.bin`/textures inlined for the preview; a dropped `.gltf` can only bring the files the browser hands over.
- **Optimize** — pick pipeline steps (prune / dedup / weld / join / simplify / quantize / textures), run, and compare. Every step has `?` help explaining what it does and what it affects. After a run: a **split slider** renders the source and the result in one viewport with frame-synced cameras — drag the divider to compare pixel-by-pixel. The report shows before/after stats, per-step timings and texture details. Results land in `.zig-cache/assetty-app/`; the banner offers **Save as…** (native save dialog) and **Discard** (deletes the result file). A pre-run guard warns when the source textures are already KTX2.
- **Textures** — lists every texture with facts (dims, format, VRAM, disk). **Preview KTX2** is a dry-run encode (before/after, PSNR, VRAM); each texture has its own settings — format (auto/ETC1S/UASTC), quality, resize, mips, normal-map, skip — shown in a side panel on click. **Apply to model** writes the whole textures step into a new file. Auto presets (mobile/desktop/web) live on the Optimize tab.
- **Settings** — theme (light/dark), language (EN/RU), per-step defaults, per-model texture overrides, JSON editor for the whole settings file (`assetty.settings.json`), update check.

Strip animations: one checkbox — drops all animation tracks, keeps the scene graph and skins (on a 28 MiB animated character: mobile preset 28 → 8.3 MiB, +strip → **3.7 MiB**, −87%).

Pipeline progress is animated: stage chips (load → geometry → textures → write → done) with a spinner, `texture 3/7` sub-progress and an elapsed clock.

**Cancel** (or `Esc` outside menus/text fields) requests a safe stop of Optimize, LOD, texture encoding or Apply. An encoder call already in flight finishes first; the UI shows **Cancelling…** and keeps conflicting actions disabled until the worker exits. Disabled actions explain the missing model, demo mode or active job. Subtle transitions respect the system's reduced-motion preference; keyboard focus is visible and the comparison divider supports arrow keys, Home and End.

## CLI

```sh
assetty help
assetty info <file.glb|gltf> [--json]
assetty textures <file.glb|gltf> [--encode N] [--json]
assetty optimize <file.glb|gltf> --preset <name|path.zon> [-o out.glb] [--report r.json] [--strip-animations]
assetty optimize <file.glb|gltf> --textures etc1s --quality 128 --max-size 1024 --quantize --meshopt -o out.glb
assetty update [--check] [--json] [--feed <url|path>]
assetty --version
```

- `info` — triangles, vertices, draw calls, VRAM estimate (mip-chain aware), disk split, per-image table.
- `textures` — per-image texture report; `--encode N` dry-run-encodes image N to KTX2 and prints before/after sizes + PSNR (default ETC1S q128; writes no files).
- `optimize` — runs the pipeline. `--strip-animations` drops all animation tracks on top of any preset. Exit codes: `0` ok, `2` error.
- `update` — checks GitHub releases for a newer version. The feed is the signed `manifest.json` + detached Ed25519 signature (verified against the public key baked into the binary before anything is believed) plus per-platform archives with sha256 in the manifest. `--check` (or positional `check`) only reports (`--json` for scripts: `current/latest/available/asset/download_url/notes_url/mode/installed`), exit `0` whether up to date or an update is available. Bare `assetty update` additionally downloads this platform's archive to a cache staging dir (`$ASSETTY_CACHE_DIR`, else `$XDG_CACHE_HOME`/`~/.cache` assetty dir), verifies the sha256, unpacks it (hardened: no absolute/`..` members, no symlinks), checks the staged binary reports the announced version, and only then swaps it over the running executable — failures leave the current binary untouched. `--feed <url|path>` overrides the feed (a local `file://` dir works for staging, but the signature must still verify with the baked key). The desktop app's Settings-tab updater shares the same feed contract.

**Step flags** (gltfpack-style) are the primary interface; `--preset` is optional. Flags-only runs *exactly the steps you named* (struct defaults + your knobs, canonical order `prune → dedup → weld → join → textures → animops → quantize → simplify → compress`, report preset name `flags`, target `desktop` unless `--target` given). Combined with `--preset`, flags patch the matching step's fields, insert missing steps at their canonical position, and `--no-<step>` removes a step. A bare `--target <mobile|desktop|web>` with no other flags selects that platform's built-in preset. Knobs imply their step (`--quality` ⇒ `--textures`, `--position-bits` ⇒ `--quantize`, …); every knob accepts `--knob value` and `--knob=value`, booleans also `--no-knob` and `=true/false`. Unknown flags and bad values are exit `2` (no silent ignoring). `--strip-animations` ensures a prune step exists instead of silently no-oping on presets without one.

| flag | step.knob |
|---|---|
| `--prune` / `--no-prune`, `--dedup` / `--no-dedup`, `--join` / `--no-join`, `--quantize` / `--no-quantize`, `--animops` / `--no-animops`, `--compress` / `--meshopt` (`--no-…` to remove) | enable/remove step |
| `--weld[=TOL]`, `--simplify[=RATIO]`, `--textures[=FORMAT]` | enable step with optional value; a following numeric/format word is consumed, otherwise defaults apply |
| `--target mobile\|desktop\|web` | preset target (drives `auto` texture format) |
| `--quality N`, `--max-size N` (`--texture-size`), `--rdo F` (`--rdo-lambda`, UASTC+zstd only), `--mips`/`--no-mips`, `--normal-renormalize`, `--supercompression none\|zstd`, `--zstd`, `--reencode-ktx2`, `--apply-rules`, `--skip-texture name` / `--skip-texture #INDEX` (repeatable) | `textures.*` |
| `--position-bits N`, `--uv-bits N`, `--normal-oct`/`--no-normal-oct`, `--meshopt-compression`/`--no-meshopt-compression` | `quantize.*` (note: `--meshopt` alone is the separate `compress` step) |
| `--simplify-ratio F`, `--simplify-error F`, `--simplify-aggressive` (`--aggressive`), `--lock-borders`/`--no-lock-borders`, `--simplify-attributes`, `--weight-normal F`, `--weight-uv F` | `simplify.*` |
| `--prune-unused-nodes/materials/textures` (+ `--no-…`), `--weld-tolerance F`, `--dedup-accessors/meshes/materials` (+ `--no-…`), `--anim-epsilon F`, `--remove-constant-tracks`/`--keep-constant-tracks` | `prune/weld/dedup/animops.*` |

Texture *rules* and multi-field per-image overrides still need a `.zon`/`.json` preset (`--preset`); flags cover everything else, including the common `--skip-texture`.

Standalone images work too: `assetty optimize texture.png --textures uastc -o texture.ktx2`, or a batch `assetty optimize src/*.png --textures uastc --zstd --no-mips --out-dir out` (each becomes `out/<stem>.ktx2`). PNG/JPEG/WebP inputs go through the textures step only — other preset/geometry steps are ignored; with no flags (`assetty optimize in.webp -o in.ktx2`) textures defaults apply, and the default output is `<stem>.ktx2` in the working directory. Color images are encoded sRGB unless the filename contains `normal` (linear, with mips renormalized while `normal_maps_renormalize` is on — the default); WebP/JPEG/16-bit PNG are decoded to 8-bit RGBA first. For glTF inputs the colour space follows the material slot (baseColor/emissive → sRGB; metallicRoughness/normal/occlusion → linear); explicit rules/overrides with `srgb` still win, and images bound only by extension slots keep the name rule. `--linear` encodes non-colour data (roughness/ARM/masks) with linear transfer but no normal-map handling; `--normal-map` forces normal-map handling (linear, renormalized mips); both accept `--no-…`/`=true|false`, and `--normal-map` wins if both are given. Both are image-only (a glTF input in the same command is an error) and do not imply a step; explicit preset rules/overrides with `srgb`/`normal_map` still take precedence. The step note marks such encodes with ` (linear)` or ` (normal map)`. Every texture knob applies (`--textures etc1s|uastc`, `--quality`, `--rdo` (UASTC+zstd only), `--mips/--no-mips`, `--zstd`, `--max-size`). Batch image inputs need unique stems: two images mapping to the same `<stem>.ktx2` are an error (exit 2) before anything is written, as are preset rules/overrides that skip the image.

A step that ran but failed (the textures could not be encoded, for example) does not abort the run: the file is still written, and the geometry work is not lost. Such a step is printed as `[textures] FAILED — <reason>` on stdout, a warning goes to stderr, and the JSON report carries `"failed": true` on that step. The exit code stays `0` — the run itself succeeded — so scripts that watch the exit code are not broken by it.

**Presets** are `.zon` files (`presets/mobile.zon`, `desktop.zon`, `web.zon` — or your own, passed by path):

```zig
.{
    .name = "mobile",
    .target = .mobile,
    .steps = .{
        .{ .prune = .{} },                                   // unused nodes/materials/textures (+ .animations = false to strip)
        .{ .dedup = .{} },                                   // accessors/meshes/materials
        .{ .weld = .{} },                                    // vertex welding
        .{ .simplify = .{ .target_ratio = 0.5 } },           // meshopt simplify, seam-aware + attr weights optional
        .{ .quantize = .{ .position_bits = 14, .uv_bits = 12, .normal_oct = true, .meshopt_compression = true } },
        .{ .textures = .{ .format = .etc1s, .quality = 128, .max_size = 1024, .generate_mips = true } },
    },
}
```

Per-texture overrides go in the textures step: `.overrides = .{ .{ .image = 0, .skip = true }, .{ .name = "normal", .format = .uastc, .max_size = 512 } }` — match by image index or name substring, applied in order, `skip` leaves a texture byte-identical.

Typical result (10-core Mac, ReleaseFast): DamagedHelmet mobile preset 6.7 → **4.5 s**; output is bit-deterministic across runs and thread counts.

## Pipeline reference

| step | what it does |
|---|---|
| `prune` | drops unreferenced nodes/materials/textures; `animations = false` strips all animation tracks (skeletons kept) |
| `dedup` | merges identical accessors/meshes/materials (content-hash + byte compare) |
| `weld` | welds duplicate vertices per primitive, tolerance-aware |
| `join` | merges compatible primitives to cut draw calls |
| `simplify` | meshoptimizer simplifier; ratio, error tolerance, aggressive, border lock, seam-aware attribute weights |
| `quantize` | positions/UVs to 16-bit, octahedral normals; dequant is baked into node transforms; `meshopt_compression = true` emits `EXT_meshopt_compression` buffer views (meshopt filters, another −6–15% on top) |
| `textures` | decode → (resize) → basisu encode to KTX2 (ETC1S/UASTC), mips, per-image overrides, skips already-KTX2 |

The writer garbage-collects everything unreferenced, so ops can leave orphans freely. Sources are immutable by design. Converted textures are referenced through `KHR_texture_basisu`, declared in both `extensionsUsed` and `extensionsRequired`; plain `source` and `EXT_texture_webp` are dropped, so the loader must support the extension.

### `EXT_meshopt_compression` output (`quantize.meshopt_compression = true`)

gltfpack-`-cc`-style: every eligible vertex/index buffer view is meshopt-compressed after quantization — positions/UVs with the ATTRIBUTES codec (VEC3 payloads padded to an 8-byte stride), normals/tangents with the 12-bit OCTAHEDRAL filter (8-byte stride), triangle lists with the TRIANGLES codec (index order within a triangle may rotate; winding and triangle sets are preserved). Views that would not shrink, sparse/image/animation/skin/instancing views, and non-triangle index views that cannot use the sequence codec stay uncompressed; only compressed views carry the extension. `extensionsUsed` + `extensionsRequired` gain `EXT_meshopt_compression`, decompressed bytes live in spec fallback layout (placeholder buffer, `fallback: true`).

**The output requires an `EXT_meshopt_compression`-capable loader** (Babylon, three.js, filament with the meshopt decoder). Readers without the extension must refuse the file (`extensionsRequired`) — this is per-spec behavior, not a bug. `assetty info` still opens these files (counts only; it cannot decode the payloads without a linked decoder).

## Notes

- Malformed GLBs exit with clean errors (fuzzed corpus, 600+ runs, zero crashes — ReleaseFast keeps runtime checks off, parse layer validates instead).
- Installed macOS apps keep settings and user presets in `~/Library/Application Support/assetty/`, and temporary results in `~/Library/Caches/assetty/results/`. Existing settings/presets next to the app are copied on first launch without deleting the originals or replacing newer user data. Raw/development binaries keep `assetty.settings.json` and `.zig-cache/assetty-app/` in the working directory. Settings writes are atomic.
- **Sources** are `.glb` or `.gltf`; a text `.gltf` reads external buffers/images relative to its own directory (percent-escaped uris and `data:` payloads included). Output is always a single self-contained `.glb`, so external resources are inlined and no `uri` survives. A missing sibling file fails the run with a clean message instead of writing a dangling reference. The viewer previews `.gltf` through the same inlining; `info` stays lenient and still reports counts when a payload is missing.
- Roadmap: batch/folder mode in the app, `.gltf` (non-binary) output, signed macOS bundles for in-app updates.
