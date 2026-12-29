## PcsuiteMirror 0.2.1

A bug-fix release that automatically recovers the clipboard image relay after
unclean Wi-Fi disconnects.

### Fixed
- **Automatic clipboard relay recovery on Wi-Fi reconnect** — after a sudden
  network drop or an unclean disconnect, the phone's `vdfs` service could keep
  a stale record for the Mac's IP and skip opening the 8904 clipboard relay on
  the next Wi-Fi session (leaving only text sync over the control channel and
  disabling image sync). When the relay does not connect within 3 seconds after
  handshake, the core now sends a disconnect frame to the phone's 8903 port to
  clear the stale state and re-handshakes automatically (falling back to
  text-only sync if recovery fails).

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
