# Development Guide

PcsuiteMirror is a SwiftUI macOS menu-bar frontend wrapping the pure-Rust
`pcsuite` core (via the `pcsuite-ffi` `swift-bridge` binding). It adds native
macOS pieces on top: VideoToolbox HEVC decode, an `AVSampleBufferDisplayLayer`
mirror window with trackpad/keyboard input, two-way clipboard, SMS verify-code
relay, phone notification relay, file browser, whole-device backup, separate app
windows, and an optional local MCP server.

## Build

```bash
# 1. Build the Rust static lib + Swift glue:
(cd ../pcsuite-rs && ./crates/pcsuite-ffi/build-macos.sh)
# 2. Generate the Xcode project and build:
xcodegen generate
xcodebuild -scheme PcsuiteMirror -configuration Debug -derivedDataPath build.noindex/DD build CODE_SIGNING_ALLOWED=NO
```

For a locally signed Debug build (same team identity as releases, needed for
notifications):

```bash
./scripts/dev-build.sh            # Rust + Swift + Developer-ID sign
./scripts/dev-build.sh --no-rust  # Swift-only rebuild
```

Debug builds live under `build.noindex/DD/` (the `.noindex` suffix keeps Debug
apps out of Spotlight and Launchpad); the signed app is at
`build.noindex/DD/Build/Products/Debug/PcsuiteMirror.app`.

The `.xcodeproj` is generated from `project.yml` by [xcodegen] and is not checked
in. The app links `../pcsuite-rs/target/release/libpcsuite_ffi.a` and compiles the
generated Swift glue under `../pcsuite-rs/crates/pcsuite-ffi/generated/`.

[xcodegen]: https://github.com/yonaskolb/XcodeGen

## Wi-Fi Identity & Configuration

**USB needs no configuration** — plug in, authorize USB debugging, connect. The
adb channel is its own trust; no account/seed is involved.

**Wi-Fi (LAN)** presents your vivo-account `openID` to the phone, configured in
**Settings › Identity** (or filled automatically after signing in under
**Settings › Account**):

- **Account openID** — per vivo-account; the same value works for every phone
  signed into that account (the phone only validates this). Device name / MAC are
  cosmetic and optional.
- **Connect without a seed (`connectType=1`)** — on by default; needs only the
  openID, so adding a new phone is just typing its IP. Turn it off to use
  **`connectType=2`** with a per-phone seed (from the phone's `historyPhone`
  `ext.seeds`).

These are stored in the app and pushed into the core at connect time (via
`pcsuite_set_identity` / `pcsuite_set_seed`). As a headless fallback the core also
reads `~/.config/pcsuite/config.json` (see
[`../pcsuite-rs/pcsuite.example.json`](../pcsuite-rs/pcsuite.example.json)). With
neither set, the core uses placeholder values that will not pair.

## Agent (MCP)

**Settings › Agent** turns on a local [MCP] server so AI agents on this Mac
(Claude Code, Codex, …) can see and operate the connected phone. It is Streamable
HTTP on `http://127.0.0.1:8775/mcp`, loopback only, with a bearer token kept in
the keychain; the tab shows a ready-to-paste `claude mcp add` line.

- **Screen** — `read_screen` (on-device Vision OCR: the screen's text row by row
  with tap positions, well under half a screenshot's tokens), `tap_text` (find
  text and tap it, waiting for it to appear), `screenshot` (for icons and
  pictures), `tap`, `long_press`, `swipe`, `press_key`, `type_text`. Action tools
  return the screen's text once it settles (`read_after`), so acting and looking
  take one call. All positions are pixels in the screenshot (long edge 1280). With
  no mirror window open, these open a background stream (the phone shows it is
  being cast) that stops 60 s after the last screen tool. The OCR model takes
  ~16 s to load the first time a new build runs it; ~0.2 s per read after that.
- **Files** — `list_files`, `download_files`, `upload_files`, `create_folder`;
  `rename_file` / `delete_files` only while the user allows file changes (off by
  default).
- **Device** — `get_state`, `connect`, `list_notifications` (with the latest SMS
  code).
- **adb** — `ui_tree` (on-screen elements with tap positions, icon-only buttons
  included), `launch_app`, `list_apps`. They need adb to see the phone (a USB
  cable with USB debugging allowed); the session itself can stay on Wi-Fi. Only a
  device of the connected phone's own model is used, so another phone or tablet on
  the cable is never driven by mistake.

The server lives in the app rather than in a separate process because the phone
allows one control session at a time — a second client would knock the app off. It
never answers `404` to a session id it doesn't know (the official TypeScript SDK,
which Claude Code uses, doesn't re-initialize after one, so an idle hour or an app
restart would leave the client disconnected), and it reopens its listener on its
own after a failure or a wake from sleep.

[MCP]: https://modelcontextprotocol.io

## Releasing

Releases are built, Developer-ID signed (hardened runtime), Apple notarized,
packaged (`.zip` + `.dmg`), tagged, uploaded to GitHub Releases, and published to
Sparkle's `appcast.xml` via:

```bash
./scripts/release.sh <X.Y.Z> --notes-file docs/release-notes-<X.Y.Z>.md
```

Use `--dry-run` to build, sign, and package locally without notarizing or
publishing.
