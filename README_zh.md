# PcsuiteMirror

[English](README.md) | 简体中文

一款原生 macOS 菜单栏应用，支持通过 USB、Wi-Fi 或 Tailscale 投屏并控制你的 vivo / iQOO 手机。

<p align="center">
  <img src="docs/images/menu.png" alt="菜单栏下拉与设备子菜单" height="380" />
  &nbsp;&nbsp;&nbsp;&nbsp;
  <img src="docs/images/mirror.png" alt="手机投屏窗口" height="380" />
</p>

## 主要功能

- **投屏与音频**：硬件解码低延迟投屏（最高 60 fps），支持触控板、鼠标和键盘输入；支持仅播放手机音频（不打开投屏画面），以及实时切换音频输出端与静音。
- **应用独立窗口**：可从投屏窗口顶栏一键将手机上的单个应用拉出为独立的 macOS 窗口，互不干扰。
- **文件与整机备份**：浏览、下载、上传、重命名与删除手机文件；把文件拖到菜单栏图标即可直接发送到手机；支持接收手机端发来的文件（互传、快传、云传输）；支持 USB 连接下的整机备份。
- **剪贴板、验证码与通知**：双向剪贴板同步（文字与图片，可按需限制方向）、短信验证码自动复制到剪贴板、手机通知同步到 macOS 横幅。
- **无服务器模式 / vivo 账号模式**：默认完全在本地局域网内工作（支持 USB、本地扫码配对、手动 IP 或 Tailscale）；也可切换到 vivo 账号模式，扫码登录后自动列出账号下设备并接收云传输文件。
- **AI Agent 支持（MCP）**：可在「设置 › Agent」按需开启本地 MCP 服务，让 Claude Code、Codex 等 AI 工具查看并操作已连接的手机。

## 安装

系统要求：**macOS 13（Ventura）及以上**，**Apple Silicon（arm64）** 芯片。

1. 前往 [GitHub Releases](https://github.com/PcsuiteMirror/PcsuiteMirror/releases) 下载最新版的 `.dmg`（或 `.zip`）。发布包已通过 Apple Developer ID 签名并完成公证，可直接正常打开。
2. 打开 `.dmg`，将 **PcsuiteMirror.app** 拖入 **应用程序（Applications）** 文件夹。
3. 启动应用——它运行在右上角**菜单栏**中（不显示程序坞图标）。

应用内置 Sparkle 自动更新，可在菜单中点击「检查更新…」获取新版本。

## 快速上手

- **USB 连接**：插上数据线并在手机端允许 USB 调试，点击「新建连接 › 通过 USB 连接」即可，无需账号或额外配置。
- **Wi-Fi 连接（无需账号）**：点击「新建连接 › 扫码配对新设备…」，在手机端打开 vivo 办公套件扫一扫，或直接输入手机局域网 IP。
- **vivo 账号模式**：打开「设置 › 账号」，切换到「vivo 账号」并扫码登录，账号下的手机会直接出现在菜单栏中，点击即可通过 Wi-Fi 连接。

## 开发与构建

源码编译、高级 Wi-Fi 身份配置及 MCP 接口说明请见 [`DEV.md`](DEV.md)。

## 开源协议

Copyright (C) 2026 xVanTuring

本项目基于 GNU General Public License v3.0（GPLv3）开源，完整协议见 [`LICENSE`](LICENSE)。
