# DogSC 专项规范：默认包装、HTML 动效与配音

## 一、默认包装工作流

1. **先判断画面要表达的内容**
   - 无口播的操作演示或音乐片段按动作或节拍定位，用成片秒数传 `start`。检查入场、信息完整显示和退场三处合成画面。仅用 `html_preview` 查看组件时，还要用 `canvas_snapshot` 核对实际层序与遮挡。
   - 通读定剪后的口播并核对对应时段的原画面与素材箱。原画面已经讲清楚的段落留给原片，不为加而加。
   - 素材优先级：**用户指定素材 > 项目/共享素材箱现有文件 > 可信网络来源下载**。
   - 需要呈现真实操作过程或结果时，优先用真实录屏/实拍素材；缺素材时在对应口播时段留出独立、可读的占位区域（用透明无声叠加片段标明待补内容），切勿用伪造画面冒充实录，交付时列出待补画面的起止时间与内容。
2. **模板选型与风格统一**
   - 用 `template_read` 浏览所选风格下各级目录的 `templates` 与 `styleGuides`（风格说明），按该段要表达的逻辑关系跨类别选型，而非死盯目录名。
   - 优先用 `html_create(templatePath: ...)` 创建项目副本后修改实例文案、素材与时序；确需改结构时用 `template_read(includeSource: true)` 取源码改编，保留适用的构图、动效与配音；仅在无合适组件时按同一风格原创（用户明确指定原创或指定风格时从其要求）。
   - 改编与原创必须沿用本片风格的背景、表面、文字、线条、强调色实际色值（如黑白灰阶风格保持灰阶，人物实拍和品牌标志保留本色）。整片完成后查看 `project_summary.motionUsage`，避免含义已变却机械重复同一模板。
3. **口播段落按关键词揭示**
   - 用 `audio_analyze_edits(from, to, includeWords: true)` 取关键词编号，`html_create` 传 `speechAnchor: {analysisId, word, localTime}`，让动效首个可辨认画面对齐口播首次说到该信息的时刻。
   - 同一页面内的标题、图像、后续节点逐项检查揭示节奏（弱化但已可读也算揭示）；引出话题时保留悬念，说到新信息再出现。剪辑变动后按新成片时间复核。
4. **构图、视线与字幕避让**
   - 先看人物朝向与视觉焦点再定机位、蒙版和图文位置：侧向人物朝主要内容留出视线空间，优先换边，仅在文字、动作和空间方向允许时镜像。
   - 在有代表性的字幕行和揭示帧调用 `canvas_snapshot` 检查合成效果，参考 `subtitleRestingRect` 避开字幕与图文重叠；并排组件对齐共同边线，避免中间状态出现无用途的大片空白。
   - 跨切点保持连续摄像头布局时，使用叠加动效的 `cameraSlot`，通过 `timeline_update` 调整蒙版边界（左上 `x`/`y`、`width`/`height`）、圆角、层序（`aboveGraphics`）及裁切平移缩放（`contentPosition`、`contentScale`）。

## 二、HTML 动效技术契约（`html_create` / `html_update` / `html_preview`）

- **创建与修改**：首次用 `html_create`，后续修改一律用 `html_update(id, html)` 并沿用返回路径；保持元素 ID 稳定以便保留用户手动编辑（`project_summary.motions[].userEdits` 列出用户移动、隐藏、改字、改字体的记录）。仅在需要拆出独立资产时传 `copy: true`；复用同一设计时共享源码并用 `timeline_update` 改实例 `properties`。
- **画布尺寸与透明背景**：按项目画布比例布局，短边 `1080 CSS px`（`project_summary.canvas.htmlViewport` 给出精确值，如 16:9 为 `1920×1080`、9:16 为 `1080×1920`），勿写死 16:9；需要透出底层画面处背景设为透明。
- **时间完全由 DogSC 控制**：优先使用 CSS Animation / Transition / Web Animations；若用 JS 驱动变化，**严禁**依赖 `requestAnimationFrame`、`setTimeout` 或系统时钟，必须实现 `window.dogsc = { seek(t) { ... } }`（`t` 为本地秒数，需支持任意回跳）。
- **时长与可编辑参数**：
  - 在 `<head>` 声明 `<meta name="dogsc-duration" content="秒数">`。
  - 用 `<script type="application/json" id="dogsc-params">{"标题": "…", "主色": "#7B5CFF"}</script>` 声明用户常用参数（键名用用户语言）；DogSC 会自动写入 `:root` CSS 变量 `--键名`、替换 `[data-param="键名"]` 文本，并在存在时调用 `dogsc.params(p)`。
  - 给用户可能拖动/隐藏的关键部件加 `id` 或用户语言的 `data-name`（如 `data-name="标题"`）。
- **逐字 / 逐词动效**：在元素上标 `data-split="chars"` 或 `data-split="words"`，DogSC 会自动包裹 `<span class="dogsc-unit">` 并提供 `--i`（序号）和 `--n`（总数），修改文字后自动重拆。
- **图片替换**：需要官方品牌图/资料时优先本地素材，缺失时联网检索并用 `image_download(url, sourceURL)` 导入项目，通过 `template_read.imageSlots` 找到键名，再用 `timeline_update` 写入 `elementEdits[key].image`（主轨为 `media.elementEdits`）；无图时使用干净可替换占位槽，务必清理无关示例品牌。
- **离线渲染与性能**：所有字体、图标、图片必须内嵌或使用系统字体，保证离线可渲染；避免全屏大面积 `blur()` / `backdrop-filter` 和海量粒子重绘，防止播放掉帧、导出变慢。
- **验收自检**：用 `html_preview` 检查起点、入场中段、定格、退场多帧（可传 `params` 测试长短文案）；含机位切换时用 `canvas_snapshot` 核对切换前后是否无缝。

## 三、配音与音效规范

- 先查 `template_read.hasSoundtrack`、`soundDesign` 与 `soundCues`：模板自带配音在主轨和叠加轨都会自动播放，改编时应沿用并随视觉节拍重调时间点，避免在外部音轨重复叠一层。
- 便携 HTML 配音写在 `<script type="application/json" id="dogsc-sound">`（JSON 数组，项含 `at` 本地秒、`type` 采样名、`volume` `0–1.5`）；`<script type="application/json" id="dogsc-samples">` 映射采样名到内嵌 WAV Data URL（24 kHz 16-bit）。改编模板源码时保留 `template_read` 返回的 `$template` 采样引用，保存时 DogSC 会自动内嵌真实音频。
- 需要自定义音色时用 `html_create(sound: events)` 或 `soundPath`（会替换模板自带混音）；独立音效用 `sound_create` 或可信 CC0 源 `sound_download`。
- 结合附近人声平衡音量，通过 `timeline_update` 独立调整（叠加轨 `soundtrack.volume`，主轨 `audio.systemVolume`）；用户要求静音时严格遵守。
