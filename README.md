# AbleMeeting

AbleMeeting 是一个面向个人工作会议的原生 macOS 菜单栏会议助手。它只采集本机麦克风，会议结束后使用用户自己的 Xiaomi MiMo API Key 完成中英混合转写和会议总结。

## 已交付功能

- 菜单栏和主窗口均可开始/停止录音，实时显示录音时长和麦克风输入音量。
- 启动后自动打开会议库主窗口，同时保留菜单栏快捷入口。
- 会议结束后自动进入处理流水线：本地语音段切分和 CAM++ 说话人识别 → MiMo ASR 分段转写 → 摘要和关键决定。
- 本地保存会议历史、原始音频、转写、摘要和处理失败信息。
- 会议库支持标题、摘要和转写全文搜索。
- 会议详情支持修改标题、区分并重命名不同发言人、复制摘要/决定/完整转写。
- 失败后可重试；应用在处理中退出后，会在下次启动时恢复为可重试状态。
- API Key 保存在应用专用的本地凭据文件中（权限 600），并可在设置中测试连接。
- 长录音按时间分段，避免单次请求过大；网络请求支持取消和较长超时。
- 首次启用本地说话人识别时下载约 28 MB 的 CAM++ ONNX 模型；声纹向量只保存在本机处理内存中。

## 快速开始

```bash
swift test
bash scripts/build-app.sh
open dist/AbleMeeting.app
```

首次打开后：

1. 在设置中保存 Xiaomi MiMo API Key，并点击“测试连接”。
2. 在系统设置中允许 AbleMeeting 使用麦克风。
3. 开始一场会议；首次启用说话人识别时会额外下载 CAM++ 模型。

默认使用 `mimo-v2.5-asr` 进行转写、使用 `mimo-v2.5` 生成总结。API Key 不需要写入源码或 `.env` 文件。

## 明确边界

这些边界是需求的一部分，不是未完成项：

- 只采集本机麦克风，不采集电脑系统声音。
- 不做实时转写，会议结束后才上传和处理。
- 不做云端会议同步、待办提取或多格式文件导出。
- 音频语音段会在会议结束后发送到 MiMo；音频、转写和总结仍保存在本机。
- MiMo ASR 负责文字识别，不负责输出 speaker 标签；AbleMeeting 使用本地 CAM++ 声纹嵌入、3 秒重叠窗口和离线余弦聚类校正，区分同一场会议中的 Speaker 1、Speaker 2。
- 当前默认最多聚类两个匿名说话人，适合一对一或双人会议；超过两人的会议需要后续扩展聚类上限和持久化声纹档案。
- 说话人识别失败时自动回退到普通 MiMo 转写，不会阻止会议处理；同一语音段内多人重叠说话时可能只能保留一个标签。

## 说话人识别流程

录音结束后，AbleMeeting 会先使用 `afconvert` 转换为 16 kHz、单声道、16-bit WAV，然后在本机执行：

```text
能量 VAD
  → 3 秒重叠语音窗口
  → 80 维 Kaldi-compatible Fbank
  → CAM++ ONNX 声纹嵌入
  → 全部窗口的余弦聚类校正
  → Speaker 1 / Speaker 2 分段
  → MiMo 分段转写
```

模型保存在 `~/Library/Application Support/AbleMeeting/Models/`。应用不会保存或上传声纹向量；只有检测到的主要语音段会发送给 MiMo。当前仍无法可靠处理同一语音段内的多人重叠讲话。

## 开发与运行

需要 macOS 14 或更高版本，以及 Swift 6 / Xcode 26 工具链。

```bash
swift test
swift build
```

为了让麦克风权限说明和菜单栏应用配置生效，建议构建 App Bundle：

```bash
bash scripts/build-app.sh
open dist/AbleMeeting.app
```

首次打开后，在设置中配置 Xiaomi MiMo API Key，并在系统设置中允许麦克风权限。

## 本地数据

应用数据保存在：

```text
~/Library/Application Support/AbleMeeting/
├── Audio/       # m4a 原始录音
├── Meetings/    # 每条会议一份 JSON 元数据
└── Models/      # 本地 CAM++ ONNX 模型
```

API Key 保存在同一应用目录下的 `credentials.json`，目录权限为 700、文件权限为 600，不在项目目录中。删除会议时会同时删除对应的音频和元数据。

## 项目结构

```text
Sources/AbleMeeting/
├── AbleMeetingApp.swift    # 菜单栏入口和窗口场景
├── AppModel.swift          # 录音、处理流水线和应用状态
├── Infrastructure.swift    # 本地 JSON/音频存储、权限和 Keychain
├── Models.swift            # 会议、转写和总结模型
├── OpenAIClient.swift      # MiMo ASR/Chat 分段转写和总结 API
├── Recording.swift         # 麦克风录音和长音频分段
├── SpeakerDiarization.swift # 本地 VAD、CAM++ 声纹嵌入和 speaker 聚类
└── Views.swift             # 菜单栏、会议库、详情和设置界面
```

实现上借鉴了 Meetily 的本地持久化、长任务分阶段处理、失败可恢复和 CAM++ 聚类思路，但保留了本项目 MD 中的 macOS 原生和麦克风单源边界；没有把系统音频、实时转写和跨平台运行时引入本项目。

## 验证

```bash
swift test                 # 运行模型、VAD、聚类和存储测试
bash scripts/build-app.sh  # 构建可直接打开的 macOS App Bundle
```

测试覆盖旧会议 JSON 兼容、Fbank 维度、VAD 语音段、在线聚类、离线窗口校正和模型缓存路径。
