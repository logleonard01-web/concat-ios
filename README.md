# Concat for iOS

An iOS port of [Concat](https://github.com/jub0t/concat), the free,
open-source, cross-platform video editor — following the same shape as
upstream's own Android app: a native phone shell (here SwiftUI) over an
editing engine reached through a JSON API.

**This is an unofficial port**, built for sideloading. Upstream Concat
is licensed under AGPL-3.0-or-later; this project is too. "Concat" is
upstream's name — see their TRADEMARK.md for what that means for
distribution. Nothing here is an official build.

## First-run Setup and the built-in Linux (v0.3.0)

On first launch Concat asks one question — **"do you have 10 mins"** —
and means it:

- **Yes** runs the full Setup: the project workspace is prepared, the
  bundled Linux files are verified byte-for-byte against what's in the
  app, the built-in Linux is booted for real, and its shell has to
  answer a test command before Setup calls itself done. Each step shows
  the machine's actual progress (the boot step displays the guest's own
  latest console line). If any step fails, Setup says so and offers a
  retry or a skip — there is no fake progress bar.
- **No** goes straight into the editor. Nothing is half-installed; the
  question simply comes back on the next launch.
- Once Setup has completed it never appears again. A record of it
  (`setup-info.json`: date, app version, image, size) sits in
  `Documents/ConcatProject/`.

The Linux itself is the [v86](https://github.com/copy/v86) x86
emulator (WebAssembly, BSD-2 — see `Concat/Linux/V86-LICENSE.txt`)
running v86's Buildroot image (`buildroot-bzimage68.bin`, Linux
6.8.12 i686, BusyBox userland with Lua/curl/telnet), booted from a
WKWebView via a custom URL scheme handler (`concat-linux://`, correct
MIME types, `application/wasm` included) — fully offline, everything
bundled. Total added size ≈ **14 MB** (image 9.6 MB, emulator + wasm
≈ 4.4 MB, BIOS 0.2 MB). Boot was verified headlessly under Node with
the same serial-console detection the app uses: the guest reaches a
root shell and executes commands (`uname -a` →
`Linux (none) 6.8.12 … i686 GNU/Linux`).

**There is no terminal.** After Setup there is no Linux button, menu,
or hidden screen anywhere in the app — the emulator is background
infrastructure. The app side (`LinuxRuntime`) talks to it
programmatically: `runCommand(_:)` sends a command over the serial
console and hands back its output. Setup's shell check is the first
user of that channel; the editor does not drive the Linux yet.

### Fast start: the state snapshot (v0.3.2)

A cold boot takes ~11 s of emulation before the shell answers. So
when a cold boot proves itself, the app captures a full v86 state
snapshot (`save_state()`) — the guest frozen at its shell prompt —
into `Documents/ConcatProject/linux-state.bin` (**44.6 MB** at the
shipped 128 MB RAM size; v86 stores only the state the guest actually
touched). Later boots fetch that file through the scheme handler and
`restore_state()` it instead of booting: in the Node harness the
probe was answered **0.66 s** after construction, against **11.5 s**
cold — and the restored guest then executed fresh commands, so it is
genuinely alive, not replaying output.

The snapshot is trusted only while the bundled Linux files are
exactly the ones it was captured against (a byte-total fingerprint
in `linux-state.json`); an app update that changes them discards it,
the next boot cold-boots and captures a fresh one. A restore that
fails or doesn't answer within 30 s is likewise dropped for a cold
boot. The snapshot is an optimisation only — Setup completes and the
Linux works with or without it.

## Import reliability (v0.3.1)

v0.3.0's import path could fail without saying anything — a picked
photo or video simply never appeared. v0.3.1 audits the whole pipeline
and removes every silent exit:

- **Still-photo conversion**: the video writer is now started *before*
  its pixel buffer pool is read (the pool does not exist until writing
  is under way — reading it first was the original bug), with a
  hand-made pixel buffer as fallback. The conversion reports a
  `Result` exactly once, including writer failures and a 30-second
  timeout, instead of the old optional-URL-or-nothing.
- **Picker**: every picked item is counted when loading starts and
  must end as a clip or a plain-language error on screen. Loading uses
  the provider's own registered type identifiers; file-representation
  and data-representation failures both surface. Clips keep the
  picker's suggested file name instead of a UUID.
- **Files**: picker failures are shown, image detection covers
  JPEG/PNG/HEIC/HEIF/GIF/TIFF/WebP/BMP/DNG/AVIF explicitly, and image
  decoding goes through ImageIO, not just `UIImage(contentsOfFile:)`.
- **Timeline add**: the engine probe runs off the main actor with a
  3-second timeout and an AVFoundation fallback, and an import only
  counts as done when the clip is verified on the timeline afterwards.
- The toolbar's import indicator counts in-flight items
  ("Importing 3…") instead of a single spinner that the first
  finished pick switched off.

## What works today (v0.2.2)

The edit itself runs on upstream's real engine — `concat-doc`, the
document model and edit commands every Concat shell drives — linked
into the app as a Rust static library (see "The Rust core" below).
The header badge says "Rust engine" when it is answering, and it is:
the engine is only selected after it has opened the project and
answered a state call for real.

A real, native editing shell — not a mockup:

- **Import** videos from the photo library (PHPicker, multi-select) or
  the Files app. Files are copied into the project folder
  (`Documents/ConcatProject/media`), so edits never break when the
  original is deleted elsewhere.
- **Timeline**: clips in order as cards with thumbnails, names and
  trimmed durations; total edit length in the header.
- **Preview**: an AVPlayer playing the actual composition of the edit
  (the same composition that exports), with play/pause, a scrub slider
  and a running playhead. Tapping a clip seeks to its start.
- **Trim** each clip's in/out points with sliders (0.05 s steps).
- **Split** the selected clip at the playhead, **reorder** clips
  (back/forward), **delete** clips.
- **Export**: concatenates the trimmed clips in order
  (`AVMutableComposition` + `AVAssetExportSession`, highest quality,
  .mp4), preserving the first clip's orientation, with a progress
  overlay and a share sheet for the result. Exports land in
  `Documents/ConcatProject/exports`.
- **Preview framing** (v0.3.3): the preview uses its own video
  composition — one instruction per clip, each clip aspect-fit and
  centered on the first clip's canvas (`FrameFitter` in
  FrameFitting.swift) — instead of the export builder's single
  first-clip transform, which pushed differently-sized later clips
  (photos) into a corner of the preview. Export framing is unchanged.
- **Path safety** (v0.3.4, pen-test M2): a clip's file name is only
  ever used as a bare name inside the project's media folder — the
  engine refuses an `addClip` whose name carries path parts, and the
  shell reduces any project-supplied name to its final component
  before joining it onto the media folder (reads and deletes alike).
- **Persistence**: the project (clip order + trims) is saved as JSON
  after every edit and restored on launch.

Layout follows upstream's mobile design notes: dark theme with the lime
accent, preview on top, timeline below, tools along the bottom. The
header badge honestly shows which engine is answering: "Local engine"
today.

## Architecture — and what's stubbed vs upstream

Upstream is a Rust workspace. The desktop UI is Slint; the engine is a
set of crates (`concat-core`, `concat-doc`, `concat-host`,
`concat-export`, `concat-media`, …). The Android app
(`android-native/`) is Kotlin/Compose screens over the `concat-mobile`
crate, and talks to it **only** through the editor's JSON API
(`EditorApi.call(json)` over UniFFI), with an in-memory `FakeEngineBridge`
used whenever the native library is missing.

This port mirrors that exactly:

| Piece | Upstream Android | This iOS port |
|---|---|---|
| Shell | Kotlin + Compose | Swift + SwiftUI |
| Engine boundary | `EngineBridge` → `EditorApi.call(json)` | `EngineBridge.call(json)` (EngineBridge.swift) |
| Engine today | Rust `concat-mobile` via UniFFI, fake as fallback | `NativeEngine` — upstream `concat-doc` (document + commands + its file format) via UniFFI Swift bindings; `LocalEngine` stand-in as fallback |
| Media work | engine (ffmpeg pipeline) + shell caches | probe: the engine (concat-media) when it is built with media in, AVFoundation otherwise; thumbnails, preview, export: AVFoundation |

Stubbed / not yet present, compared to upstream: multi-track lanes,
keyframes, effects/transitions, titles, captions and the AI features
(speech, vision), the ffmpeg-based export pipeline, and project
compatibility with desktop `.concat` projects. The edit model here is
one lane of trimmed clips — the subset the shell drives for now.

## The Rust core: status

**The document engine is linked.** `engine/` in this repo is a small
crate, `concat-ios-engine`, that holds a real
`concat_doc::Document<Model>` and edits it only through
`concat_doc::commands` (AddMedia, AddClip, TrimClip, SplitClips,
MoveClips, RemoveClips, RenameTimeline) — the same commands the
desktop and Android shells drive. It persists in the engine's own
file format (`engine-project.concat` in the project folder). The
crate builds as a static library for `aarch64-apple-ios`; the UniFFI
Swift bindings generated from it are in `Concat/Engine/`, and
`engine/build-engine.sh` reproduces the whole thing (upstream
checkout beside this repo, its pinned Rust 1.95.0 toolchain with the
iOS target added). A host-side test (`engine/tests/protocol.rs`)
drives the shell's full command set against the real document.

Per upstream crate, for `aarch64-apple-ios`:

- `concat-core` ✅ and `concat-doc` ✅ compile (std-only / serde-only).
- `concat-media` ❌ on the Linux machine this was written on — its
  dependency tree's C++ build scripts need an Apple cross toolchain
  (`concat-stretch`: cc-rs cannot find `clang++` or `xcrun`), and
  behind that, ffmpeg-sys needs an iOS-built FFmpeg. The attempt now
  lives in CI: `.github/workflows/build-engine.yml` (added via the
  web UI — the API token has no workflow scope) builds FFmpeg 8.1.4
  for iphoneos on a macOS runner and tries the crate there. In the
  source tree the integration is already done: the engine crate's
  optional `media` feature answers the bridge's
  `{"cmd":"probe"}` verb with `concat_media::probe`, and the shell
  asks the engine before AVFoundation when importing.
- `concat-host`, `concat-api`, `concat-export`, `concat-speech`,
  `concat-mobile` ❌ — all depend on `concat-media`; the mobile crate
  adds a wgpu/Android-surface preview path and JNI on top. Export in
  particular is host-shaped: the `ExportRequest` is assembled by
  concat-host's consolidation and rendered through a GPU session, so
  it does not drop into the bridge the way probe did.

So the full `concat-mobile` (host sessions, playback, GPU preview)
is not linked; media bytes are still AVFoundation's job in this
shell. What is upstream's, genuinely, is the edit: the document,
its checked transactions, and its file format.

## Building

Swift can't be compiled on the Linux machine this was written on;
the compile happens in GitHub Actions, like the sibling Medic project:

1. Push to main (or run the "Build Unsigned IPA" workflow manually).
   It builds unsigned and uploads `Concat-unsigned.ipa` as the
   `Concat-unsigned-ipa` artifact. The Rust static library the app
   links is committed under `Concat/Engine/`; rebuild it with
   `engine/build-engine.sh` when the engine crate changes.
2. Sign with Feather (or your usual signer) and install.

Requires iOS 16+. Bundle id `com.logan.concat`.

## Next steps

1. On-device pass on v0.2.0: import/trim/export with real footage,
   incl. portrait and 4K clips; confirm the badge reads "Rust engine".
2. Multi-lane timeline in the shell — the document already holds
   lanes; the bridge projection is the one-lane limit now.
3. An undo verb in the bridge protocol, over the document's History.
4. The media build: add `.github/workflows/build-engine.yml`
   through the GitHub web UI and run it. If it produces the
   media-built `libconcat_ios_engine.a`, that library goes into
   `Concat/Engine/`, the version becomes 0.3.0, and probing becomes
   the engine's work on device. The concat-mobile wall beyond that
   (host/playback/preview) still needs a CAMetalLayer surface path —
   a project of its own, not a patch.
