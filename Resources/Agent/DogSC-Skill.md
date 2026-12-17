---
name: dogsc-editor
description: 用 dogsc MCP 解答 DogSC（丝滑录屏）操作问题、检查或编辑当前打开的录屏与视频项目，支持口播智能剪辑、字幕生成与校对、缩放与运镜、HTML 动效包装、音乐音效与素材管理。
---

# DogSC 编辑技能

通过 `dogsc` MCP 工具操作当前在 DogSC 中打开的项目。用户仅咨询排查或改进建议时，只做只读检查；用户要求剪辑或修改时再执行写入。**回复统一使用用户的语言**，简要说明实际查看或修改了什么。

## 一、专项规范按需加载（重要）

执行专项任务前，按需调用 `app_help` 读取对应说明。
- **口播智能剪辑 / 气口精剪 / 去口误重录**：`app_help(topic: "口播剪辑")`
- **识别字幕 / 双语字幕 / 字幕断句与校对**：`app_help(topic: "字幕")`
- **默认包装 / HTML 动效制作 / 模板改编 / 配音与机位**：`app_help(topic: "动效与包装")`
- **软件界面“怎么做”类问题**：`app_help(topic: "使用说明")`，仅说明操作路径。用户明确要求代改时再执行。

先用 `project_summary` 和 `timeline_get` 确认当前项目和指定范围。连接失效时停止并告知用户，勿自行启动其他版本、换连接或直接修改工程文件。用户只说「帮我剪辑」时，先判断内容。有口播的段落先用 `speechReview: true, includeWords: true` 按页通读，疑点再查局部波形，优先保留最后一遍完整正确的表达。核查两侧停顿明显的短音和废弃试说，用工具支持的 `tightenPausesIn` 指定纯口播范围，剪掉废稿后再把接缝两边的余量合计收至约 2 帧。先排除需要观看或听完的演示。用 `audio_preview_cuts` 检查误删词、接缝和剩余空白，再带 `analysisId` 提交。字幕分开长停顿两侧的短句。默认由软件先给短字幕留阅读时间，再补齐剩余不超过 0.20 秒的间隙。操作演示、无声录屏和音乐片段按动作、画面变化或节拍组织，保留读字和看结果的时间。混合素材分段判断。只要求剪辑时保留已有字幕、包装和音轨，避免主动重建。

## 二、坐标系、时间与文件规则

- **时间单位**：除明确注明“源文件秒”（如 `sourceStart`、`source.start/end`）外，一律使用**成片输出秒**（`project_summary.outputDuration`）。
- **画布坐标**：`x`、`y` 为元素中心点，范围 `0–1`，原点在画布**左上角**；`width` 为画布宽度的比例。
- **文件存放**：
  - 项目内现有素材以当前时间线与 `media_list` 为准；仅在用户明确要求恢复旧稿时才查阅历史草稿或对话文件。
  - 新生成的项目专属文件放 `project_summary.assetFolders`；一次性草稿放 `workspace`；可跨项目复用的素材放 `project_summary.sharedMediaFolder`。
  - 下载类工具（`image_download` / `sound_download`）会自动保存原件到共享目录并返回项目副本路径。

## 三、常用工具速查（详细参数见各工具 Schema）

| 类别 | 工具 | 关键约定 |
|---|---|---|
| 项目与画面 | `project_summary`、`canvas_review`、`canvas_snapshot` | `canvas_review` 一次对照 2～9 个时间点的主轨原片。 `canvas_snapshot(view: "source")` 查看未裁切原片；默认看完整合成画布 |
| 素材管理 | `media_list`、`media_import`、`image_download`、`sound_download` | `media_list` 支持 `project` / `shared` / `library` / `all` |
| 主轨与剪辑 | `timeline_get`、`timeline_cut`、`timeline_remove`、`timeline_insert_black` | 每次修改前先查 `timeline_get` 拿真实 `id`；支持 `revision` 防止并发错位 |
| 精确查看与补丁 | `timeline_inspect`、`timeline_update` | 按 ID 读取和局部更新，未传字段保持原值；改叠加视频倍速需满足 `sourceStart + timing.duration * playbackRate <= sourceFileEnd` |
| 叠加媒体 | `timeline_add_video`、`timeline_add_sticker`、`timeline_add_audio` | 叠加视频 `maskShape` 取 `矩形` / `圆角矩形` / `圆形`；`cameraMode` 取 `pictureInPicture`（摄像头在上）或 `videoInFront`（视频在上），省略则沿用上次手动选择 |
| 运镜与标注 | `pointer_events`、`zoom_add`、`motion3d_add`、`highlight_add` | `pointer_events` 仅属于对应录屏源，切勿套到其他录屏或叠加视频上；`zoom_add` 支持 `target: "recording"` 或 `"overlayVideo"` |
| 语音与字幕 | `audio_transcribe`、`audio_analyze_edits`、`audio_preview_cuts`、`audio_export`、`subtitles_get`、`subtitles_set_from_words`、`subtitles_update_text`、`subtitles_align_to_speech`、`subtitles_set`、`subtitles_style` | 改字幕或剪口播前先读 `app_help` 对应专项规范 |
| 动效与音效 | `template_read`、`html_create`、`html_update`、`html_preview`、`sound_create` | 修改已有动效一律用 `html_update(id, html)` 保留元素 ID，不要删了重建 |
| 全片设置 | `settings_get`、`settings_set`、`app_help` | 先 `settings_get` 再只改用户要求的字段 |

## 四、通用剪辑与交付原则

1. **多源区分**：主轨片段附带 `source`（`id`、`name`、`start`、`end`），同一段录屏可能出现多次，编辑具体出现位置时必须传该片段的 `id`。
2. **轨道选择**：`html_create` 的 `placement` 可选叠加轨（`overlay`，保留原片画面与声音）或主轨（`main`，插入独立时间并后移后续片段）；遵循用户指定，未指定时按是否需要保留原片声音决定。
3. **局部缩放**：`zoom_add` 的 `start` 是开始放大时刻，`end` 是开始还原时刻；同对象相邻关注点可用一段长缩放覆盖，相连片段可在不同焦点间平滑移动而不必回 1×，结合 `zoomJoins` 检查衔接。
4. 对 `timeline_cut`、`timeline_remove`、`timeline_update` 和字幕内容写入，工具支持时传入本次读取的 `revision`。如提示版本过期、片段缺失或编辑进行中，先重新读取并核对用户改动。避免去掉版本号强行重试。剪切、插入或变速后重新读取时间线，按新成片时间定位。
5. 完成后读回受影响的轨道，视觉改动在关键帧用 `canvas_snapshot` 复核。说明修改范围、可预览的成片时间和未验证的部分。内置对话中连续的 AI 编辑通常合并为一步。中途手动操作或外部 MCP 调用可能需要多次 ⌘Z。
