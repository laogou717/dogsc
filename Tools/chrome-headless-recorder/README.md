# DogSC Pseudo-Headless Automation & Non-Disruptive Chrome Recorder

本分支（`feat/pseudo-headless-automation`）为 DogSC 增加**双模式运行能力**，在完全保留原版桌面 GUI 体验的前提下，提供无窗口、不抢焦点的后台自动录屏与 3D 运镜出片能力。

## 两种运行模式

### 模式 A：伪无头后台自动模式（Antigravity / 脚本驱动，零打扰）
- 通过 `NSApplication.setActivationPolicy(.prohibited)` 静默运行，**不弹出窗口、不占 Dock 图标、不抢占键盘和鼠标焦点**。
- 配合 `Tools/chrome-headless-recorder/` 在后台拉起无头 Chrome 自动操作网页，自动记录 60 Hz 鼠标滑动轨迹与点击坐标（原生 `PointerEventRecord` JSONL），导入 DogSC 后直接调用原生 `AutoZoomPlanner` + Metal/CoreImage/VideoToolbox 离线渲染出片。
- 三个子命令：
  1. `DogSC --headless-import`：从视频 + 光标轨迹 JSONL + 可选音频生成标准 v28 `.dogscproject` 工程（支持 `--auto-zoom`）。
  2. `DogSC --headless-export`：无窗口渲染并导出 `.mp4`。
  3. `DogSC --headless-daemon`：无窗口挂载 `AgentBridgeServer`（支持所有现有 30+ `dogsc-mcp` 工具及无头专用 `project.save` / `project.autoZoom` / `export.video` / `headless.shutdown`）。

### 模式 B：原版桌面 GUI 模式（脱离沙盒 / 你亲自录音频与精修）
- 不传 `--headless-*` 参数时，**100% 遵循原项目所有规则**（桌面窗口、屏幕/摄像头/麦克风+提词器录制、AI 剪口误、`⌘Z` 撤销与 `⌘E` 导出安全边界均保持原样）。
- 模式 A 生成的 `.dogscproject` 是完全标准的 DogSC 工程，随时可以直接双击在模式 B 里打开补录人声旁白或微调关键帧。

## 快速开始

```bash
# 1. 本地构建（无需付费 Apple Developer 证书，自动 ad-hoc 签名）
bash scripts/build-headless.sh

# 2. 后台无打扰自动操作 Chrome 录屏 -> 自动运镜 -> 导出 MP4
node Tools/chrome-headless-recorder/record_url_demo.mjs \
  --url "http://127.0.0.1:5175/discovery" \
  --actions '[{"type":"wait","ms":900},{"type":"clickText","text":"段永平"},{"type":"wait","ms":1200}]' \
  --title "ValueGuard Demo" \
  --out-project /tmp/demo.dogscproject \
  --out-mp4 /tmp/demo.mp4

# 3. 如需手动进桌面 GUI 补录人声或微调，直接双击或打开：
open ".build/local/DogSC Dev.app" /tmp/demo.dogscproject
```
