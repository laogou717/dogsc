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

- 录制时在「···」里添加标记，或按 <kbd>⌃</kbd><kbd>⌥</kbd><kbd>M</kbd>。剪辑录制片段时，原地双击时间尺或按 <kbd>M</kbd> 可以补上或移除标记。点一下跳转后，马上按住拖动就能连续预览。
- 把播放头移到要剪的位置，按 <kbd>S</kbd> 分割，<kbd>D</kbd> 删除选中内容。<kbd>Q</kbd> 修掉播放头前的部分，<kbd>W</kbd> 修掉播放头后的部分。鼠标悬停预览时，剪切位置仍以播放头为准。
- 点轨道旁的锁可防止误改，包括联动剪辑带来的改动。锁定只在本次剪辑中有效。隐藏轨道不影响成片，点「轨道」能恢复显示或全部解锁。
- 点画面轨道的眼睛可切换缩略图和纯波形。音乐、音效轨道旁的扬声器菜单可将该轨所有片段静音，这会影响成片。按 <kbd>⌘</kbd><kbd>Z</kbd> 可撤销，恢复各片段原来的静音状态。
- <kbd>⌘</kbd><kbd>D</kbd> 在原片段后制作副本，剪贴板内容不变。<kbd>⌘</kbd><kbd>X</kbd> 剪切所选片段，至少需要留下一段主画面。
- 单独录人像时，在录制条左端切到「相机」，点蓝色箭头预览。在取景窗口选好设备、镜像和美颜，再点录制。麦克风可单独开关。
- 在录制条的「···」里打开提词器。提词器里的文稿不会录进画面。
- 选中画面段，在右栏「片段」调整声音、裁切或剪辑，切到「画布」调整这一段的背景和边距。画布比例始终作用于全片。左侧「运镜」可添加效果或找到已有片段，选中后在右侧调整。
- 点监视器进度条下方的裁剪图标，在画面里拖动边角调整取景，回车应用，按 <kbd>Esc</kbd> 取消。窗口较窄时，裁剪和画质等工具在播放键下方。构图参考线、循环、预览倍速和监听音量只影响回看。「画面色彩」里的调整会保存在工程中，导出时也会生效。
- 录屏时，摄像头画面会按实际分辨率和帧率自动调整码率。屏幕录制的画质设置保持不变。
- 在素材箱导入另一个录屏项目时，默认只带入它的主录制和标记。也可以勾选其他录制。「独立保存」允许你之后移走来源项目，同一 APFS 卷上可共享存储空间。「引用原文件」无需复制，请保留原文件的位置和磁盘连接。
- <kbd>⌘</kbd><kbd>C</kbd>／<kbd>⌘</kbd><kbd>V</kbd> 复制片段，<kbd>⌘</kbd><kbd>⇧</kbd><kbd>V</kbd> 仅粘贴属性；<kbd>⌘</kbd><kbd>K</kbd> 随时唤出 AI。
- 按 <kbd>⌘</kbd><kbd>/</kbd> 打开「快捷键速查」。
- 点编辑器右上角「导出」左侧的圆环，打开「导出偏好」。选好分辨率、帧率、编码和画质后，点「应用」或直接点「导出」即可。勾选「设为新项目默认」后，以后新录制的项目也会沿用这组设置，其他已有项目保持原样。
- 在这里可以开关「后台预渲染」，对所有项目立即生效。接通电源后，DogSC 会在编辑间隙提前处理画面。播放流畅时优先准备当前画面，回看已准备好的片段时，还能利用余力补上跳过的部分。拖动、录制或系统负载升高时会优先让出资源。
- 可以跳着审片，也可以随时导出。短暂停顿或跳转后，正在处理的小段可以接着算。圆环显示整体进度，缩略条上的进度线标出已经存好的区间。未完成的画面会在导出时补齐。
- 画面准备到 100% 后，如果电脑仍然空闲、缓存空间也够，DogSC 会继续混音、拼接。圆环内出现对勾、显示「成片就绪」后，用相同设置导出完整视频就能直接保存 MP4。有画面缓存时，修改音量可以复用画面，修改一条字幕通常只需重算它附近的画面。
- 只切一刀、画面和声音都没变时，可直接复用已就绪的成片。删掉片头或中间一段后，能与新时间线逐帧对齐的画面仍可复用。更改分辨率、帧率、编码或画质需要重新准备。
- 导出缓存默认选「自动」。所有项目按需共用最多 32 GB，不会提前占用磁盘。切到小项目或重启软件后，大项目已准备好的内容仍可复用。在「设置 → 编辑与导出 → 导出缓存」可以手动将共享上限调为 1、2、4 或 8 GB，或清空缓存。
- 所有模式都会为成片、临时文件和系统运行预留空间。达到上限或磁盘空间紧张时，DogSC 会先清理旧版本和重复缓存，再从最久未用的项目开始回收。空间仍然不足就暂停预渲染，空间恢复后自动重试。删除项目会一并清理它的缓存，已经导出的文件不受影响。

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
