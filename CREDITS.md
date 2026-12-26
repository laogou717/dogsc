# DogSC 官网与使用指南

打开 [首页](index.html) 查看成片、剪辑台和交互对比，或直接阅读 [使用指南](guide.html)。页面采用系统字体，图标和演示媒体都随包提供。下载查询、反馈、仓库和 Apple 支持链接需要联网。

## 放到 GitHub Pages

1. 解压后将目录内的文件放入 Pages 的发布目录，保留 `assets` 目录和隐藏文件 `.nojekyll`。确保 `index.html` 位于发布目录的第一层。
2. 两个页面使用相对路径，支持形如 `/dogsc/` 的项目子路径。无需安装依赖或编译。
3. 发布后打开首页，播放「山野来信」，再打开指南的「窗口、区域怎么选」和下载按钮来确认地址。

## 更新与下载

点击下载时，页面查询 [DogSC 的 Latest 发布](https://github.com/laogou717/dogsc/releases/latest)，读取版本、文件大小和 DMG 地址。优先匹配 `DogSC-<发布标签>-macOS.dmg`。仓库发布新的 Latest 且沿用命名方式时，下载入口自动更新。查询受限、响应超时、缺少合适的安装包或匹配不明确时，用户可以转到官方发布页选择 Assets 中的安装包。页面无需保存 GitHub 凭据。

指南与录制条使用当前界面，下载版本由 GitHub Latest 动态提供。系统要求、签名、首次打开方式或控件变更时，再核对相应教程。

## 演示与素材

- 「山野来信」来自独立的相册示例工程。两段 9 秒对照片均由 DogSC 开发版以 1920 × 1080、60 帧/秒导出。示例使用预设的操作轨迹和按键时间。网页对比视频按原分辨率和帧率重新编码。两条视频需保持相同的起点、帧数及画面尺寸。
- [34 秒样片](assets/dogsc-tour.mp4) 以 1920 × 1080、60 帧/秒呈现录制条、光标样式、画布背景、AI 辅助操作及成片。网页播放使用[轻量版](assets/tour-web.mp4)，保存样片时提供原文件。更新时同时替换两份视频，并保持章节时间一致。录制条和剪辑台由应用实际界面取样，示范点击、特写与转场在剪辑时加入。[指南](guide.html#cinema)列出电影感镜头的设置。
- [AI 指针演示](assets/ai-inspection.mp4) 使用模拟事件驱动编辑器，剪自同一示例的两次实录。同步放大状态和时间线，按原速播放。第 7 秒起演示连续检查口播。画面说明交互方式，不衡量模型速度、识别或剪辑准确率。
- 图标、蓝色录制条、权限引导和剪辑台来自 DogSC。指南使用开发版界面和「山野来信」示例工程。旁白波形由测试音频驱动，蓝框与指示线是网页上的操作标注。
- 听感区使用项目内的毛毡键盘、胡桃木、轻薄键盘和复古打字机。音源分别对应 `FeltKeys.pcm`、`Walnut.pcm`、`Laptop.pcm` 和 `Typewriter.pcm`。网页使用短节奏试听，视频中的打字声按按键时间合成。
- 代码与图标许可见 [DogSC](assets/DogSC-LICENSE.txt) 和 [Tabler Icons 3.34.1](assets/Tabler-LICENSE.txt)。

## 示例风景图

`assets/alpine.webp` 和相册画面使用同一张由 OpenAI 内置 Image Gen 生成的示例图。原始生成提示词如下。

> A single breathtaking original landscape photograph for the featured photo of an outdoor field journal on a Mac, horizontal 16:9 at highest detail, full bleed. In the right-hand third of the picture, a real small to medium white spitz dog with upright pointed ears and a restrained vivid burnt orange triangular kerchief tied at the back of its neck sits on a sunlit alpine grass ridge, back to the camera head turned a little to the left, gazing at the vast scenery. Dog center at 72% width, its ears at 46% height, its paws at 83% height, full body, lifelike soft white fur glowing in the afternoon rim light. A fine footpath, emerald green slopes with tiny bright yellow alpine flowers, layers of rich deep blue valleys and spectacular jagged limestone snowy peaks sweep diagonally from left to right, a pure cornflower-blue clear mountain sky with just a few luminous wispy white clouds. Light from camera left, luscious but natural color, crisp, airy, joyful and adventurous premium editorial photography. The huge scale of the wide mountain landscape matters, no closeup, natural 35mm lens. The left third should be calmer, a shadowy cool blue valley with uncluttered texture. Carefully recognizable silhouette and clean edges, not stylized, no artificial filters, no painting, no houses, no people, no second animal, no text, no watermarks, no UI, no borders, no frames.
