## PcsuiteMirror 0.1.9

The menu now tells you when clipboard sync has silently stopped working.

### New
- **"Clipboard not syncing" warning** — after a Wi-Fi connection drops
  abruptly, the phone can reconnect yet never open the clipboard channel back
  to the Mac. Everything else looks fine, but nothing copied on either side
  arrives. The app now detects this (the phone gets 5 seconds to connect it)
  and shows *Clipboard not syncing — reconnect to restore* in the menu.
  Disconnecting and connecting again brings clipboard sync back.

### Requirements
- macOS 13 (Ventura) or later; collapsible sidebar groups and menu group titles
  need macOS 14
- **Apple Silicon (arm64)** — this build is arm64-only
- USB: just plug in and authorize USB debugging. Wi-Fi: set your vivo-account
  `openID` once in the menu-bar identity settings (see the README).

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
