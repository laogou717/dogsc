# DogSC 专项规范：默认口播剪辑

仅在有口播的时段处理口误、重复和多余停顿。用户指定的范围、节奏和保留内容优先。局部剪辑只检查目标及两侧衔接，下文的「全片」指本次授权范围。无语音、音乐、阅读文字、等待界面反馈或连续操作的片段要先看画面，避免按静音时长批量删除。

## 一、四步标准流程

1. **全片分页通读，定台词并收割独立停顿**
   - 调用 `audio_analyze_edits` 按 `nextStart`（每页最多 300 秒）从 `0` 完整读到 `outputDuration`，覆盖 `footage.mainTrack` 中的**每一段录屏与导入素材，严禁前紧后松**。大范围扫描默认无需开启 `includeWaveform`；需要词级删重录时开 `includeWords: true`，局部精查再用 `<=30s` 短窗口。
   - 把相邻或隔着试说的同义改写放在一起对比，默认保留**最后一遍完整、正确、承接上下文**的表达；若后一遍说错或没说完则保留前一遍，同时保全独有信息。剔除废弃试说、明显口误及无意义纯填充语气词（`repeatedPhrases` 仅提示字面重复，换措辞重录按语义判断）。
   - **保留段落内部及句间的独立无声停顿必须同步收紧**：不能只剪几秒以上的大块空等而放过 `0.35s–2.5s` 的碎停顿。凡非必要画面展示的停顿（通常 `pauseGroups` 中 `duration >= 0.35s` 的思考卡顿、句末拖拍、长换气），都应与口误重录一并裁剪。
2. **严格判定画面留白（有界面或摄像头 ≠ 需要留死白）**
   - 根据 `footage` 判断素材构成。纯口播中没有演示意义的界面停留、随手移动鼠标和思考停顿可以收紧。关键操作前后结合 `pointer_events` 与 `canvas_snapshot` 核实。
   - 当停顿期间画面**需要观众阅读或看清关键视觉变化**（如弹窗或生成结果刚出现、关键状态切换、无口播的独立连续操作演示）时，才保留看清该变化所需的最短时长；AI 处理、加载编译等长等待直接剪除中间空等过程，只衔接触发与结果。拿不准时对停顿前后帧调 `canvas_snapshot` 核对画面是否有实质变化。
3. **按原始词边界与 `pauseGroups` 精确定切口**
   - 普通接话默认保留约 **2–4 帧总余量**（前句收声后、后句发声前各约 **1–2 帧**，如 60fps 传 `keep: 0.05–0.07`，30fps 传 `keep: 0.07–0.12`；明显换大段或转场可留 `0.15–0.22`）。
   - **纯停顿优先用 `timeline_cut` 的 `pauseGroups: [{id, keep}]` 批量裁剪**：它会自动跨过 `<=20ms` 轻微嘴部/鼠标杂音并在两侧对称保留余量，无需手写大量浮点时间段。
   - 删重录与口误用 `wordRanges: [{from, to, start?, end?}]` 或精确 `ranges`，结合 `head`/`tail` 的 `suggestedAfterLeft`、`suggestedBeforeRight` 保全轻声起音与尾音。
   - **勿按字幕切，也勿被 ASR 虚标字框误导**：语音识别常把标点或邻字时间框拉长覆盖静音（`pauseGroups` 的 `context.overlappingWords` 已自动排除标点与静音边缘虚标）；`overlappingWords` 为空时，仍需核对前后语义、波形和画面。边界不确定时多留几帧。
4. **剪后全片双项复核（接缝 + 段内残留停顿）**
   - 剪完后在当前成片上重新调用 `audio_analyze_edits`，先看 `programPauseSummary.bySource` 核对各段录屏源（尤其是中后段及外部导入素材）是否仍残留高密度 `>=0.35s` / `>=0.5s` 停顿，再按 `nextStart` 分页复核至片尾：
     1. **核对接缝（`joins`）**：对 `leftQuietFrames + rightQuietFrames` 或 `pauseGroupAtJoin` 超出目标的普通接缝收紧多余空白，同时确认无吞字、截断尾音或漏删重复半句；
     2. **扫清段内残留停顿（`pauseGroups`）**：复核轮**绝不能只修已有接缝**；对保留片段内部残留的非演示 `>=0.35s` 停顿继续用 `pauseGroups` 或 `ranges` 收紧，保留有意停顿。若复核已没有明确可删内容就结束，避免按停顿计数反复修剪。
   - 如果用户同时需要字幕，**务必等口播定剪与全片复核全部完成后**再按成片声音生成字幕。

## 二、`audio_analyze_edits` 与 `timeline_cut` 关键说明

- `programPauseSummary.bySource` 汇总当前成片每段录屏源残留的 `>=0.35s`、`>=0.5s`、`>=1s` 停顿数量与总秒数，用于防止多素材或长视频后半段漏剪。
- `from` / `to` 默认每页 `180s`，单页最多 `300s`（自动过滤 `<180ms` 辅音微间隙以降噪）；传 `<=30s` 短窗口配合 `includeWaveform: true` 可查看细粒度 `lowEnergy` 与波形峰值。
- `timeline_cut` 支持单次原子混合提交（同一 `analysisId` 下可同时传入）：
  - 分组停顿裁剪：`analysisId` + `pauseGroups: [{id, keep?}]`（推荐，`keep` 为两侧保留总秒数，省略时默认约 3 帧）；
  - 词区间与单段停顿：`analysisId` + `wordRanges: [{from, to, start?, end?}]`、`pauses: [{id, keep?}]`；
  - 精确时间段：`ranges: [{start, end}]`（可附带 `timeline_get` 返回的 `revision`）。
- 剪切、变速或语音来源变动后，重新读取 `timeline_get` 并调用 `audio_analyze_edits` 后再引用新 ID。
