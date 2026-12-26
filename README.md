<p align="center">
  <img src="https://laogou717.github.io/dogsc/assets/dogsc.webp" width="112" alt="DogSC 图标">
</p>

<h1 align="center">DogSC</h1>

<p align="center">
  <strong>为 Mac 打造的开源录屏与剪辑工具</strong><br>
  跟随点击自动运镜，录完还能微调取景、剪掉口误、配上双语字幕。
</p>

<p align="center">
  <a href="https://laogou717.github.io/dogsc/">官网与样片</a>
  &nbsp; · &nbsp;
  <a href="https://github.com/laogou717/dogsc/releases/latest"><strong>下载 macOS 版</strong></a>
  &nbsp; · &nbsp;
  <a href="https://laogou717.github.io/dogsc/guide.html">使用指南</a>
  &nbsp; · &nbsp;
  <a href="#剪辑台用法">剪辑台用法</a>
  &nbsp; · &nbsp;
  <a href="https://github.com/laogou717/dogsc/releases">更新记录</a>
  &nbsp; · &nbsp;
  <a href="https://github.com/laogou717/dogsc/issues">反馈问题</a>
</p>

<p align="center">macOS 14 及以上 · Apple Silicon · 简体中文 / English · MIT</p>

<p align="center">
  <img src="docs/images/editor.png" alt="新版 DogSC 剪辑台。左栏逐句校对，中间预览双语字幕，右栏调样式，下方蓝色片段对应当前一句。">
  <br>
  <sub>选中一句字幕，拖动蓝色片段两端调整起止时间。</sub>
</p>

## 开始使用

第一次打开时遇到「无法验证开发者」？先看[首次打开图解](https://laogou717.github.io/dogsc/guide.html#first-launch)。进入录制条后，可以对照[五种录制模式](https://laogou717.github.io/dogsc/guide.html#range)选择录制范围。

1. **安装**　从 [GitHub Releases](https://github.com/laogou717/dogsc/releases/latest) 下载以 `.dmg` 结尾的文件，打开后将 DogSC 拖入「应用程序」。
2. **授权**　按引导开启「屏幕录制」和「辅助功能」。前者用于采集画面，后者用于识别点击、生成运镜。需要录人声或出镜时，再允许麦克风或摄像头。
3. **录一段操作**　在录制条选择窗口、区域或整个屏幕。讲解选 30 帧，想看清快速移动的细节可以选 60 帧。说错了就按 <kbd>⌃⌥M</kbd> 留下标记，重说这句，继续往下讲。
4. **剪掉口误**　录完进入剪辑台。选中主画面，把播放头分别移到口误的开头和结尾，各按一次 <kbd>S</kbd>。选中切出的中间一段，按 <kbd>D</kbd> 删除，后面的画面会自动接上。
5. **导出**　按 <kbd>⌘E</kbd> 导出整片。只想发一小段给别人看，可以选中连续的主画面片段，按 <kbd>⌥X</kbd> 单独导出。保留工程，之后还能继续剪辑。

> [!NOTE]
> DogSC 目前尚未经过 Apple 公证。请核实下载来源，参阅 [Apple 的安全打开说明](https://support.apple.com/zh-cn/102445)。如果系统提示文件已损坏或包含恶意软件，请停止安装。

## 功能

| 想做什么 | 在 DogSC 里怎么做 |
| --- | --- |
| 录一段软件教程 | 录屏时同时收录系统声音、麦克风和摄像头。也可以连接 iPhone 或 iPad，录制设备画面。 |
| 把几次录制剪成一段 | 导入其他录屏项目，把片段拖到主画面轨。可以调整顺序、变速，或定格一帧留出讲解时间。 |
| 让观众看清操作 | 点击会生成自动缩放。选中镜头调整焦点、倍率和过渡，也能添加屏幕 3D、缓慢推进、光标样式和点击反馈。 |
| 录制口播 | 单独录制摄像头，开启提词器、镜像或美颜。提词器文稿不会录进成片。 |
| 统一每期的外观 | 调整比例、背景、边距、圆角、阴影与样机外框，存为场景预设，下次直接套用。 |
| 补画面、遮住隐私 | 把图片或视频拖上时间线做画中画。用柔化遮住敏感区域，用聚光突出操作位置。 |
| 加字幕和动效 | 本机识别语音，校对字幕，导入或导出 SRT。可在画布上直接调整 HTML 动效中的文字。 |
| 处理声音与导出 | 分别调整系统声音、麦克风与配乐的音量。视频导出为 MP4（H.264 / HEVC），最高 4K 60 fps，也可以单独导出 M4A。 |

### 可选的 AI 剪辑

基础录制、手动剪辑和导出无需配置 AI。在「设置 → AI」连接本机的 Codex、Claude Code 或 Antigravity CLI 后，按 <kbd>⌘K</kbd> 可以直接提出剪辑要求。

> 剪掉开头的准备时间和中间重复的那句，保留演示时的停顿，再加上中英双语字幕。

先回看结果，再决定是否保留。需要回退时可以用「撤销本轮」或 <kbd>⌘Z</kbd>。外部助手也可以通过 MCP 连接当前工程。处理敏感素材前，请确认所选助手的数据处理方式。

<details>
<summary>查看在画布上编辑 HTML 动效文字的示例</summary>

![在新版 DogSC 画布上选中「收藏到相册」，用浮动工具栏改字，或在右栏调整颜色和字体](docs/images/motion.png)

</details>

## 小技巧

| 操作 | 快捷键 |
| --- | --- |
| 播放或暂停，逐帧检查切点 | <kbd>空格</kbd> 播放或暂停，<kbd>←</kbd> / <kbd>→</kbd> 逐帧移动 |
| 在播放头分割，或在鼠标位置分割 | <kbd>S</kbd>，或按住 <kbd>⌥</kbd> 点击主画面片段 |
| 修剪当前片段的开头或结尾到播放头 | <kbd>Q</kbd> / <kbd>W</kbd> |
| 删除选中项，撤销上一步 | <kbd>D</kbd> 或 <kbd>Delete</kbd>，<kbd>⌘Z</kbd> 撤销 |
| 复制、粘贴、只粘贴属性 | <kbd>⌘C</kbd> / <kbd>⌘V</kbd> / <kbd>⇧⌘V</kbd> |
| 打开项目、导入另一段录屏 | <kbd>⌘O</kbd> / <kbd>⌥⌘I</kbd> |
| 查看完整快捷键 | <kbd>⌘/</kbd> |

鼠标悬停在时间线上可以预览画面，播放头会留在原处。按 <kbd>S</kbd> 时以播放头为准。剪错了，移到两个片段的接缝处可以查看能否合并切口。

<details>
<summary>录口播、裁剪画面和切换语言</summary>

- 只录人像时，在录制条左端切到「相机」，预览取景，选好设备、镜像和美颜。需要看稿时，从「···」里打开提词器。
- 点击监视器下方的裁剪工具，拖动画面边角调整取景，按回车应用，按 <kbd>Esc</kbd> 取消。预览倍速、监听音量和构图参考线只影响回看。
- 在「设置 → 通用」切换简体中文或英语，立即生效。

</details>

<a id="开发版预览"></a>

## 剪辑台用法

可以在[官网看操作演示](https://laogou717.github.io/dogsc/)，也可以直接查看[字幕校对](https://laogou717.github.io/dogsc/guide.html#captions)、[标题与动效](https://laogou717.github.io/dogsc/guide.html#titles)和[补录旁白](https://laogou717.github.io/dogsc/guide.html#voiceover)的分步图解。

- **先选段，再插入**　在素材箱拖动音频或视频两端的手柄，只把选中的部分拖到时间线。点击音频波形可跳到对应位置试听，暂停后能从原处继续。
- **查看 AI 正在检查哪一段**　助手对照画面或检查口播时，时间线上的蓝色指针会标出位置，左栏显示当前时间范围。展开「工作过程」可以回看每一步，播放头仍由你控制。
- **调整口播画面**　单击监视器里的人像即可打开摄像头设置。双击进入蒙版内取景，拖动画面调整构图，再次双击即可退出。
- **对着画面补旁白**　把播放头移到要开口的位置，点击时间线工具栏的话筒。默认沿用录制条的麦克风，也能单独更换。录制时原片静音播放，旁白轨实时显示波形。按空格停止并添加，按 Esc 放弃。
- **剪辑按键提示**　点击预览里的快捷键或「正在输入」，即可在按键轨上修剪、分割或删除该提示。右栏「全片 → 按键」可以调整大小和透明度。
- **添加操作音效**　在「全片 → 声音」打开音色菜单。悬停看波形、听声音，点击才会选用。4 种打字声、3 种点击声和 2 种运镜音效可按类别独立开关和调节音量。打字声跟随实际敲击，停顿时保持安静。场景预设可以保存音色和音量。
- **给静止画面加景深**　打开「画布 → 画面效果」，为全片、当前片段或选区调整景深、暗角和镜头质感。点击「对比原画」查看差别，无需先添加运镜。

<details>
<summary>为什么录完看不到按键，也听不到打字声？</summary>

录制前在「设置 → 录制」打开「记录键盘提示」，或在剪辑台的「全片 → 按键」打开「下次录制时记录按键」。确认已授予辅助功能权限。录制时，键盘图标变蓝表示收到了标记。录完后，按键提示和打字声可以分别开关。

这项记录默认关闭。开启后只保留可编辑区域的敲击时间和常用的 ⌘ 组合键，跳过安全输入，不保存键入的文字。屏幕上的可见内容仍会被录进画面。没有按键记录的旧片段无法补出对应的敲击声。

</details>

<details>
<summary>怎样调整取景、管理素材和切换轨道？</summary>

- 点击监视器里的背景可直接更换背景。选择主画面后展开「布局」，调整位置、缩放与边距。双击滑杆恢复默认值。
- 在「运镜」中调整自动跟随与屏幕 3D。选中运镜后，在「过渡」里调运动模糊，在「画面效果」里单独调整这个镜头的景深、暗角和质感。
- 双击时间尺或按 <kbd>M</kbd> 添加或移除标记。点标记可跳到对应位置，沿时间尺拖动可连续预览。
- 锁定轨道可防止误改，隐藏轨道只收起对应的行。要去掉一条音轨的声音，点扬声器将它静音，这会影响成片。
- 导入其他录屏项目时，选「独立保存」可以在导入完成后移动原项目。选「引用原文件」则要保持原文件路径可用。

</details>

<details>
<summary>为什么开了后台预渲染，仍然需要常规导出？</summary>

点「导出」左侧的「导出偏好」查看当前状态。接通电源后，DogSC 会在编辑间隙提前处理画面。不到 10 秒的短片按常规导出。画面需要美颜处理时，DogSC 会在导出时渲染。

随时都可以导出，不必等准备完成。改音量可复用已有画面，改分辨率、帧率、编码或画质则需要重新准备。画面达到 100% 后可能还在混音和拼接，显示「成片就绪」才表示整片已准备好。可在「设置 → 编辑与导出 → 导出缓存」管理空间。

</details>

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
