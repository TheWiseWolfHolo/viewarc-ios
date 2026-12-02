# ViewArc

ViewArc 是面向自有 Jellyfin 服务器的原生 iPhone 和 iPad 播放器。它按服务器原有目录浏览媒体，在同一个播放器里切换普通画面、VR180 和 360° 全景。应用界面使用简体中文。

## 开发入口

- [构建、签名和 IPA 导出](docs/BUILD.md)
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
| `Packages/ViewArcCore` | 可独立测试的 Jellyfin 协议、媒体模型、分页、串流协商 |
| `ViewArc/Playback` | AVPlayer、libmpv、受限回环流转发、播放会话与本地诊断 |
| `ViewArc/VR` | 投影映射、Metal 画面、姿态、手势及单片视角偏好 |
| `Tests/ViewArcTests` | 依赖 iOS SDK 的测试 |

首次使用可添加 Jellyfin HTTPS 地址，保留自定义端口和反向代理路径。显式使用 HTTP 时，应用会在发送凭据前请求确认。iPad 的媒体库在宽窗口使用分栏，窄窗口收为单列。播放器支持触屏、触控板双指拖动与硬件键盘。播放诊断可在「播放选项」查看和手动分享，设置保留本次运行的最近一条诊断。

Jellyfin 标记为远程的原片，以及已识别为全景或立体的原片，打开时使用 libmpv。其他原片由 AVPlayer 打开，符合条件的本机开流失败、解码失败或首帧超时会自动切换一次，并保留当前播放位置。Jellyfin 转封装和转码的 HLS 使用 AVPlayer。当前真机验证进展见 [实现与验证记录](docs/STATUS.md)。
