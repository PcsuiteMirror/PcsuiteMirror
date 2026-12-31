## PcsuiteMirror 0.2.2

A main window for everything the app does, and a phone file browser that behaves
like Finder.

### New
- **Main window** — overview, phone files, transfers and connecting in one
  window with a sidebar. The app still lives in the menu bar; the Dock icon shows
  only while a window is open.
- **Transfer center** — downloads, uploads and files received from the phone in
  one list, with progress, cancel, retry and history.
- **Pairing guide** — walks a first connection through QR code, USB, vivo account
  or a manual IP address.
- **Quick Look** — press Space to preview a phone file, and use the arrow keys to
  move to the next one. The file is downloaded first, so a very large video takes
  a moment to start.
- **File cache** — previewed and opened files are kept on this Mac and reused by
  later downloads. Files unused for 7 days are removed; change that, see the space
  used or clear it in **Settings › General**.

### File browser
- Rebuilt with native macOS lists and icon grids: click, double-click or drag
  anywhere on a row, drag several files out at once, select with ⌘, ⇧ or by
  dragging a box in the grid.
- Drop files on a folder to upload them into it.
- Return renames in place, ⌘↓ opens, ⌘↑ goes up, ⌘C / ⌘V copy to and from Finder.
- Thumbnails appear as they arrive instead of in large groups.

### Changed
- Double-clicking a file now opens it from the cache instead of asking
  for a download. The opened file is read-only; use *Download* for a copy to edit.

### Fixed
- ⌘C and ⌘⌫ in the filter field acted on the selected phone files instead of the
  text.

### Requirements
- macOS 13 (Ventura) or later; collapsible sidebar groups and menu group titles
  need macOS 14
- **Apple Silicon (arm64)** — this build is arm64-only
- USB: just plug in and authorize USB debugging. Wi-Fi: pair by QR code, enter
  your `openID` in **Settings › Identity**, or sign in under **Settings ›
  Account**.

### Install
If you have 0.1.6 or later, the app offers this update itself — click
*Update available* in the menu (or *Check for Updates…*).

Otherwise: the build is signed with a Developer ID certificate and **notarized by
Apple**, so it opens normally:

1. Quit any running PcsuiteMirror, open the `.dmg` and drag
   **PcsuiteMirror.app** to **Applications** (replace the old copy).
2. Launch it from Applications. (It's a menu-bar app — look for its icon in the
   menu bar, not the Dock.)

The `.zip` is the same notarized app if you prefer that over the disk image.

### License
GPLv3 — Copyright (C) 2026 xVanTuring.
