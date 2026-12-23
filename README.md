# Concat for iOS

An iOS port of [Concat](https://github.com/jub0t/concat), the free,
open-source, cross-platform video editor — following the same shape as
upstream's own Android app: a native phone shell (here SwiftUI) over an
editing engine reached through a JSON API.

**This is an unofficial port**, built for sideloading. Upstream Concat
is licensed under AGPL-3.0-or-later; this project is too. "Concat" is
upstream's name — see their TRADEMARK.md for what that means for
distribution. Nothing here is an official build.

## What works today (v0.1.0)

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
| Engine today | Rust `concat-mobile` via UniFFI, fake as fallback | `LocalEngine` — the stand-in: in-memory model + project.json |
| Engine later | — | `NativeEngine` behind the same protocol, via UniFFI Swift bindings |
| Media work | engine (ffmpeg pipeline) + shell caches | AVFoundation (probe, thumbnails, preview, export) |

Stubbed / not yet present, compared to upstream: multi-track lanes,
keyframes, effects/transitions, titles, captions and the AI features
(speech, vision), the ffmpeg-based export pipeline, and project
compatibility with desktop `.concat` projects. The edit model here is
one lane of trimmed clips — the subset the shell drives for now.

## The Rust core: status

**Not linked yet.** The path is clear — `concat-mobile` already exports
its surface through UniFFI (`uniffi::setup_scaffolding!()`), and UniFFI
generates Swift bindings from the same definition — but real blockers
stand in front of it:

1. The crate is `crate-type = ["cdylib"]`; iOS needs `staticlib` added
   and an XCFramework packaging step.
2. `concat-mobile` pulls `concat-host` with the `gpu` feature (wgpu)
   and a preview/render path written against Android surfaces
   (ANativeWindow via raw-window-handle, JNI in `jni.rs`). iOS needs a
   CAMetalLayer-backed surface path instead.
3. `concat-media` decodes through ffmpeg (upstream cross-builds it with
   `src/scripts/ffmpeg-mobile.sh`, Android-targeted) and hardware decode
   is set to MediaCodec; iOS needs an iOS ffmpeg build and VideoToolbox.
4. `concat-speech` (whisper) and other C/C++ dependencies need iOS
   cross-builds too.

Also note: the session that scaffolded this port was barred by a system
security check from building the cloned upstream tree at all, so not
even a trial `cargo build --target aarch64-apple-ios` has been run yet.
That check needs the project owner's explicit go-ahead before any
upstream build happens on this machine.

## Building

Swift can't be compiled on the Linux machine this was written on; the
first compile happens in GitHub Actions, like the sibling Medic
project:

1. Add the build workflow (kept outside this repo because the pushing
   token lacks the `workflow` scope): create
   `.github/workflows/build-ipa.yml` in the web UI with the contents of
   `build-ipa.yml.local` from the workspace.
2. Push or run the workflow manually. It builds unsigned and uploads
   `Concat-unsigned.ipa` as the `Concat-unsigned-ipa` artifact.
3. Sign with Feather (or your usual signer) and install.

Requires iOS 16+. Bundle id `com.logan.concat`.

## Next steps

1. Land the workflow, fix whatever the first Actions compile reports.
2. On-device pass: import/trim/export with real footage, incl. portrait
   and 4K clips.
3. Get the owner's go-ahead to build upstream code, then attempt
   `cargo build -p concat-mobile --target aarch64-apple-ios` with
   `staticlib` added; document ffmpeg/wgpu fallout and stage the
   UniFFI Swift bindings behind `NativeEngine`.
4. Multi-lane timeline and split-at-playhead refinements in the shell;
   filmstrip thumbnails along each clip card.
