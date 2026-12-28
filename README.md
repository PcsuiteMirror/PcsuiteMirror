# PcsuiteMirror

English | [简体中文](README_zh.md)

A native macOS menu-bar app for mirroring and controlling your vivo / iQOO phone
over USB, Wi-Fi, or Tailscale.

<p align="center">
  <img src="docs/images/menu.png" alt="Menu bar dropdown" height="380" />
  &nbsp;&nbsp;&nbsp;&nbsp;
  <img src="docs/images/mirror.png" alt="Phone mirror window" height="380" />
</p>

## Features

- **Screen mirroring & audio** — hardware-decoded mirroring (up to 60 fps) with
  trackpad, mouse, and keyboard input, audio-only playback (listen to phone audio
  on your Mac without opening the mirror window), and live audio routing/mute
  controls.
- **App windows** — open individual phone apps in separate macOS windows right
  from the mirror toolbar.
- **Files & backups** — browse, download, upload, rename, and delete phone files;
  drag files onto the menu-bar icon to send them; receive files sent from your
  phone (EasyShare, quick transfer, or cloud transfer); back up your phone over
  USB.
- **Clipboard, SMS codes & notifications** — two-way clipboard sync (text and
  images, direction configurable), automatic SMS verification-code copy, and
  native macOS notification forwarding.
- **Serverless or vivo account mode** — stays completely local by default (USB,
  local QR pairing, Wi-Fi IP, or Tailscale), or optionally sign in to your vivo
  account by QR code to list your phones automatically and receive cloud
  transfers.
- **AI Agent integration (MCP)** — optional local MCP server in **Settings ›
  Agent** so tools like Claude Code or Codex can view and operate your connected
  phone.

## Install

Requirements: **macOS 13 (Ventura) or later** on **Apple Silicon (arm64)**.

1. Download the latest `.dmg` (or `.zip`) from
   [GitHub Releases](https://github.com/PcsuiteMirror/PcsuiteMirror/releases).
   Builds are Developer-ID signed and notarized by Apple.
2. Open the `.dmg` and drag **PcsuiteMirror.app** into **Applications**.
3. Launch it from Applications — it lives in the **menu bar** (no Dock icon).

Updates are built in via Sparkle (**Check for Updates…** in the menu).

## Quick start

- **USB** — plug in your phone, allow USB debugging, and click **New Connect ›
  Connect over USB**. No account or extra setup required.
- **Wi-Fi (no account)** — click **New Connect › Pair new device (QR)…** and scan
  the code from vivo PCSuite on your phone, or enter the phone's IP directly.
- **vivo account mode** — open **Settings › Account**, switch to **vivo
  account**, and sign in by QR code. Your phones appear directly in the menu for
  one-click Wi-Fi connection.

## Development

See [`DEV.md`](DEV.md) for architecture notes, building from source, advanced
Wi-Fi identity configuration, and MCP server details.

## License

Copyright (C) 2026 xVanTuring

This program is free software: you can redistribute it and/or modify it under the
terms of the GNU General Public License as published by the Free Software
Foundation, either version 3 of the License, or (at your option) any later
version.

This program is distributed in the hope that it will be useful, but WITHOUT ANY
WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A
PARTICULAR PURPOSE. See the GNU General Public License for more details.

You should have received a copy of the GNU General Public License along with this
program. If not, see <https://www.gnu.org/licenses/>. The full text is in
[`LICENSE`](LICENSE).
