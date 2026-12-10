<p align="center">
  <img src="Resources/AppIconMaster.png" width="128" alt="DogSC">
</p>

<h1 align="center">DogSC</h1>

<p align="center">
  <b>录得清楚，剪得轻松，运镜自然。</b><br>
  macOS 原生的录屏与轻量剪辑工具。
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14%2B-111111?style=flat-square" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Apple%20Silicon-arm64-111111?style=flat-square" alt="Apple Silicon">
  <img src="https://img.shields.io/badge/简体中文%20%7C%20English-111111?style=flat-square" alt="简体中文 | English">
  <img src="https://img.shields.io/badge/license-MIT-5aaeff?style=flat-square" alt="MIT License">
</p>

<p align="center">
  <a href="https://github.com/laogou717/dogsc/releases/latest"><b>下载</b></a>
  &nbsp;·&nbsp;
  <a href="#从源码构建">从源码构建</a>
  &nbsp;·&nbsp;
  <a href="https://github.com/laogou717/dogsc/issues">反馈问题</a>
</p>

<p align="center">
  <img src="docs/images/editor.png" alt="DogSC 编辑器：AI 助手、画面预览、全片设置与多轨时间线">
</p>

## 功能

<table>
  <tr>
    <td width="50%" valign="top">
      <b>录制</b><br>
      屏幕、窗口、区域或 iPhone／iPad；支持摄像头、麦克风与系统声音，可单录摄像头配提词器。
    </td>
    <td width="50%" valign="top">
      <b>剪辑</b><br>
      分割、波纹删剪、变速、定格帧与多段录屏合轨；缩略图与波形随时切换，边界自动吸附。
    </td>
  </tr>
  <tr>
    <td valign="top">
      <b>运镜</b><br>
      自动跟随与手动缩放、屏幕 3D 透视与缓缓推进；跨切点光标丝滑过渡，支持叠加视频缩放。
    </td>
    <td valign="top">
      <b>画面</b><br>
      比例、裁切、留白、圆角阴影、动态背景与样机外框；贴图、柔化、聚光及场景预设。
    </td>
  </tr>
  <tr>
    <td valign="top">
      <b>光标与摄像头</b><br>
      光标样式、点击反馈与静止隐藏；摄像头布局、美颜、蒙版取景与音画校准。
    </td>
    <td valign="top">
      <b>导出</b><br>
      MP4（H.264／HEVC）或 M4A，三档画质、最高 4K 60 FPS；工程随时继续编辑。
    </td>
  </tr>
  <tr>
    <td valign="top">
      <b>素材与声音</b><br>
      工程独立素材与跨项目收藏库；画中画蒙版、声音分离、人声压低与响度自适应。
    </td>
    <td valign="top">
      <b>字幕与动效</b><br>
      本机识别与双语字幕，导入导出 SRT；原生 HTML 动效，参数与画布文字直接修改。
    </td>
  </tr>
  <tr>
    <td colspan="2" valign="top">
      <b>AI 助手</b><br>
      接入本机 Codex、Claude Code 或 Antigravity CLI，一句话完成口播智能剪辑、双语字幕、原创动效与音效配音，支持一步撤销与外部 MCP 协作。
    </td>
  </tr>
</table>

<p align="center">
  <img src="docs/images/motion.png" alt="DogSC 原生 HTML 动效、画布文字编辑与多轨时间线">
</p>

## 小技巧

- 录制时按 <kbd>⌃</kbd><kbd>⌥</kbd><kbd>M</kbd> 打剪辑标记，剪辑时快速找回口误或重点。
- 悬浮备忘录与摄像头提词器均不会被录进画面。
- <kbd>⌘</kbd><kbd>C</kbd>／<kbd>⌘</kbd><kbd>V</kbd> 复制片段，<kbd>⌘</kbd><kbd>⇧</kbd><kbd>V</kbd> 仅粘贴属性；<kbd>⌘</kbd><kbd>K</kbd> 随时唤出 AI。
- 按 <kbd>⌘</kbd><kbd>/</kbd> 打开「快捷键速查」。

## 开始使用

1. 从 [Releases](https://github.com/laogou717/dogsc/releases/latest) 下载 DMG，把 DogSC 拖入「应用程序」。
2. 按引导开启屏幕录制与辅助功能权限，麦克风和摄像头按需授权。
3. 界面语言在「设置 → 通用」中切换，即时生效。

> [!NOTE]
> 当前测试版使用 Apple Development 签名，尚未经过 Apple 公证。首次打开如被拦截，请在「系统设置 → 隐私与安全性」中点「仍要打开」（[Apple 说明](https://support.apple.com/zh-cn/102445)）。请只从本仓库的 Releases 下载。

## 从源码构建

<details>
<summary>需要 Apple Silicon Mac、Xcode 26+ 和你自己的 Apple Development 证书</summary>

<br>

```bash
git clone https://github.com/laogou717/dogsc.git
cd dogsc

# 找到自己证书的 40 位 SHA-1 指纹
security find-identity -v -p codesigning

DOGSC_SIGNING_IDENTITY="<SHA-1 指纹>" bash build-app.sh
open ".build/local/DogSC Dev.app"
```

- 脚本完成 Release 编译，组装图标、字体、本地化与 Sparkle，并签名整个 App。单独 `swift build` 不会生成 `.app`。
- 开发版 `DogSC Dev`（`cn.laogou.dogsc.dev`）与正式版的偏好和系统权限相互独立，也不接收正式版更新。
- Xcode 不在 `/Applications` 时，用 `DEVELOPER_DIR` 指定位置。首次构建需要联网下载 Sparkle。

</details>

## 许可

源代码采用 [MIT License](LICENSE)。随附字体遵循其自身许可，见 [字体说明](Resources/Fonts/README.md)。
