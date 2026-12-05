# DogSC 专项规范：默认口播剪辑

用户说「智能剪辑」或泛称「帮我剪辑」时，默认按本规范执行；用户对节奏、保留内容或剪辑范围有明确要求时，以用户要求优先。

## 一、四步标准流程

1. **先通读原话定台词**
   - 调用 `audio_analyze_edits`（必要时带 `includeWords: true`、`includeWaveform: true`）通读完整转写。
   - 把相邻或隔着试说的同义改写放在一起对比，默认保留**最后一遍完整、正确、承接上下文**的表达；若后一遍说错或没说完则保留前一遍，同时保留独有信息。
   - 剔除废弃试说、明显口误及纯填充语气词。`repeatedPhrases` 只提示字面重复，换措辞的重录必须按语义判断。
2. **结合画面判断是否需要留白**
   - 根据 `project_summary.footage` 或 `audio_analyze_edits.footage` 查看当前时段的画面类型。
   - 纯口播紧剪；仅口头提到操作但画面无演示内容的不算演示。
   - 只有画面里确实有需要观众看清的动作、操作或结果时，才为画面留出足够时长；拿不准时用 `canvas_snapshot` 核对前后帧。
3. **按原始字词与波形精确定切口**
   - 识别结果与静音区间只是证据，切口必须结合词边界和波形能量确认，保全轻声、尾音与起音。
   - 普通接话默认在前句收声后、后句发声前各留约 **1–2 帧**（按 `videoFrameRate` 换算为秒）。
   - 用 `timeline_cut` 的 `pauses` 裁剪停顿时，显式传 `keep`（单位秒，表示两侧余量之和，可为 `0`）。
   - 字幕显示可能会跨静音延后，**剪口播一律以原始词时间和波形为准，不要按字幕起止时间切**。
4. **剪后全片复核**
   - 剪完后在当前成片上重新调用 `audio_analyze_edits`，按 `nextStart` 分页核对保留的原话、`joins` 与句内外的 `pauseGroups`（初次剪辑返回的 `cutReview` 仅作定位参考）。
   - 对余量超出目标的普通接缝，结合 `pauseGroupAtJoin`、两侧波形和语境收紧多余空白；修正后再复核受影响处。
   - 如果用户同时需要字幕，**务必等口播定剪完成后**再按成片声音生成字幕。

## 二、`audio_analyze_edits` 与 `timeline_cut` 关键说明

- `from` / `to` 可截取短窗口配合 `includeWaveform: true` 获取更细粒度的波形能量。
- `utterances` 跨停顿保留完整语境；`pauseGroups` 合并被短杂音隔开的停顿并给出 `acousticInterior` 候选切口。
- `timeline_cut` 支持：
  - 精确时间段：`ranges: [{start, end}]`（可附带 `timeline_get` 返回的 `revision`）；
  - 词与停顿引用：`analysisId` 搭配闭区间 `wordRanges: [{from, to, start?, end?}]` 与 `pauses: [{id, keep}]`（`start`/`end` 可精确覆盖识别端点）。
- 一旦时间线或音轨变动，旧 `analysisId` 立即失效，需重新分析后再引。
- 剪辑后字幕及其他轨道会自动跟随；每个接缝的 `quietFrames` 与 `retainedQuietFrames` 反映残留空白帧数。
