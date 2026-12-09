# ViewArc

ViewArc 是面向自有 Jellyfin 服务器的原生 iPhone 和 iPad 播放器。它提供媒体库、搜索、收藏、剧集和多分片播放，在同一个播放器里切换普通视频、VR180、360° 全景和手机双目模式。应用界面使用简体中文。

## 开发入口

- [无签名 IPA 打包](docs/BUILD.md)
- [人工验收清单](docs/DEVICE-ACCEPTANCE.md)
- [当前实现和验证边界](docs/STATUS.md)
- [技术调研及架构决策](docs/TECHNICAL-RESEARCH.md)
- [第三方来源与许可证](docs/THIRD-PARTY.md)
- [Jellyfin 接口约定](docs/JELLYFIN.md)

最低系统为 iOS / iPadOS 18。构建使用 Xcode 26、Swift 6.2 工具链和 iOS 26 SDK，入口为 `ViewArc.xcodeproj` 的 `ViewArc` 共享方案。应用链接仓库内的 `Packages/ViewArcCore` 和固定版本 `MPVKit` 1.0.0。首次构建需要访问固定版本包和发布资产。 [构建说明](docs/BUILD.md) [依赖与许可证](docs/THIRD-PARTY.md)

## 工程结构

| 路径 | 职责 |
| --- | --- |
| `ViewArc/App`、`ViewArc/Library`、`ViewArc/Design` | App 入口、账号与页面状态、目录、详情、播放器界面、缩略图 |
| `ViewArc/Security` | 本机账号与凭据存取 |
| `Packages/ViewArcCore` | Jellyfin 协议、媒体模型、分页、串流协商，以及可独立测试的播放协议和 VR 投影模块 |
| `ViewArc/Playback` | AVPlayer、NativeVR（FFmpeg + VideoToolbox + Direct Metal）、libmpv、受限回环流转发、AI 实时翻译与配音、播放会话与本地诊断 |
| `ViewArc/VR` | 投影映射、Direct Metal 渲染器、单源陀螺仪姿态、手势及单片视角偏好 |
| `scripts` | 本地静态门禁（`scripts/static-audit.py`）、macOS 检查与无签名 IPA 打包脚本 |
| `Tests/ViewArcTests` | 依赖 iOS SDK 的测试 |

首次使用可添加 Jellyfin HTTPS 地址，保留自定义端口和反向代理路径。局域网内显式使用 HTTP 时，应用会在发送凭据前请求确认。iPad 的宽窗口在原生侧边栏列出媒体库，窄窗口从媒体库标签页进入。播放器支持触屏、体感和硬件键盘。播放诊断可在独立页面查看、分享或保存为脱敏文件。

支持原生解码的普通 H.264／`hvc1` MP4 优先用 AVPlayer。VR180／360° 与鱼眼全景优先走 NativeVR（VideoToolbox 硬解直出 `CVPixelBuffer` 到 Direct Metal 渲染器），在 120 Hz 视角更新时无需清空解码队列；广格式容器或回退场景由 libmpv 经 VideoToolbox 和 Vulkan 渲染。符合条件的原生直放失败会切换一次引擎并保留播放位置。Jellyfin 直接串流使用转封装路线，视频转码需在兼容播放中明确选择。 [实现与验证记录](docs/STATUS.md)
