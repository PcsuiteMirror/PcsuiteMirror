## PcsuiteMirror 0.2.0

A major feature release adding separate app windows, whole-device USB backups,
an optional local MCP server for AI agents, and a native vivo QR sign-in flow.

### New
- **App windows** — open individual phone apps in their own macOS windows right
  from the mirror window toolbar, with independent touch/keyboard input.
- **Whole-device USB backup** — when connected over USB, choose *Back Up Phone
  to This Mac…* from the device submenu to launch the phone's backup flow and
  receive backups locally.
- **Local MCP server (Settings › Agent)** — opt-in Streamable HTTP MCP server on
  `127.0.0.1:8775` (token-protected in the keychain) so AI agents like Claude
  Code or Codex can read the screen via on-device Vision OCR (`read_screen`,
  `tap_text`), take screenshots, tap/type, browse/transfer files, and use adb
  helpers (`ui_tree`, `launch_app`, `list_apps`).
- **Native vivo QR sign-in** — extracts the vivo account login QR code into a
  compact native macOS dialog (with a one-click fallback to the full web login
  page).
- **Account expiry alerts** — when your vivo account token expires (on either
  the connection centre or cloud transfer), the app shows a persistent *Sign in
  again…* item in the menu and posts one macOS notification banner that opens
  the QR login window on click.

### Fixed
- **Graceful disconnect on quit** — notifies the phone before quitting so the
  clipboard relay doesn't reject the next session.
- **Clipboard fallback & compatibility** — text clipboard continues syncing over
  the control link when the image relay is unavailable (shown as *Clipboard
  syncs text only — images unavailable*), plus Android 17 lock-screen handling
  and keyboard modifier key support.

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
