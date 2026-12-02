# 实现与验证记录

## 2026-12-03 功能分支源码审计

从 `feature/ai-live-translation` 的 `e745b69` 接手。审计开始时工作区干净，领先私有远端的 `ffc47a6` 三个提交。配置中的 Build 仍为 11。

| 交付环节 | 状态 |
| --- | --- |
| Windows 源码核对 | 已核对播放器、AI 翻译、配置同步、媒体浏览的调用路径和 Git 差异。界面依据 SwiftUI 源码审阅。 |
| Xcode 设备版编译 | Devin 打包 `3551455` 时，AI 翻译设置页在目标语言输入框类型检查超时。`219ad21` 重打包时，超时移到接口连接区。现已拆开各表单区块、页面修饰器和状态回调，待重新编译，暂无本轮 unsigned IPA。 |
| 自动化测试 | 本轮未运行或修改测试。`testGyroscopeReversesImmediatelyAtVR180Boundary` 仍断言旧的边界回正行为。 |
| 真机签名、安装与验收 | 待用户在 iPhone 16 Pro 和 iPad 验收。陀螺仪方向、旋屏画幅、同一原片在播放和暂停时的流畅度，以及翻译时序与多设备同步均无本轮实测结果。 |

- 播放器按着色器参数和视口尺寸决定何时立即提交布局更新。旋屏请求被拒绝时按实际窗口方向恢复选择。进度条触控、VoiceOver 和拖动预览的状态一起核对。
- 同传输出跟随主音量与静音，使用字幕缓存时仍可在 1× 播放中生成配音。REST 预读在请求队列满时等待容量，当前支持单文件直放。HLS 独立音频路径尚未接入。
- 同步保留待处理冲突，编辑中的配置先在本机校验，再提交给同步。iCloud Drive、WebDAV、R2 与 AWS S3 的实际文件和服务行为仍待验证。
- 首页续播卡显示季集和剩余时间，搜索分页重试保留已加载的结果，目录刷新重新统计无法解析的条目。

## ViewArc 0.1.0（构建 9）

| 交付环节 | 状态 |
| --- | --- |
| 源码实现 | Jellyfin 和图片管线、播放与中继、VR 和字幕、播放器界面、iPad 导航及媒体库改造已接入。 |
| 源码核对 | 已对照接口、依赖锁和打包配置检查改动。 |
| 自动化测试 | 已补充测试源码。本轮未执行。 |
| Xcode 实际编译 | 待生成无签名设备版 IPA。 |
| 真机安装与功能验证 | 待用户安装，使用真实 Jellyfin／OpenList／115 及目标片源确认。 |
| 人工体验 | 待按 [人工验收清单](DEVICE-ACCEPTANCE.md) 记录。 |

## 源码改动

| 改造范围 | 文件与职责 |
| --- | --- |
| Jellyfin 与工程 | `Packages/ViewArcCore` 新增 Jellyfin 目录接口、图片请求和媒体元数据，拆出播放协议及 VR 投影模块。`ImagePipeline.swift`、`ThumbnailDiskCache.swift` 负责图片缓存。`Config`、`PrivacyInfo.xcprivacy`、`scripts/package-unsigned-ipa.sh` 和工作流承接版本、隐私和无签名打包。 |
| 播放引擎 | `MPVPlayback.swift`、`MPVPlaybackSurface.swift`、`PlaybackEngine.swift`、`PlaybackController.swift` 负责 GPU、跳转、引擎及生命周期。`MediaRelay.swift`、`RelayTransfer.swift`、`RelayUpstream.swift` 负责回环请求。`AudioLifecycleController.swift`、`DiagnosticsRecorder.swift` 管理系统音频和脱敏诊断。 |
| VR、字幕与连播 | `VRSettings.swift`、`VRVideoFormat.swift`、`VRStateController.swift`、两套着色器和 `PanoramaRenderer.swift` 负责投影、姿态和 HDR。`SubtitleController.swift`、`SidecarSubtitleStore.swift`、`VRSubtitleViews.swift`、`PlaybackQueue.swift`、`PlayerGestureOverlay.swift`、`RemoteCommandBridge.swift`、`OrientationLockController.swift` 承接字幕、队列与交互。 |
| 播放界面 | `ArcTheme.swift`、`ArcComponents.swift`、`ArcStyle.swift`、`PlayerScreen.swift`、`PlaybackSurface.swift`、`PlayerLiveDrawer.swift`、`SubtitleOptionsView.swift` 和 `DiagnosticsDetailView.swift`。 |
| iPad 和媒体库 | `ViewArcApp.swift`、`CatalogViews.swift`、`CatalogSnapshotCache.swift`、`DirectoryView.swift`、`GlobalSearchView.swift`、`MediaDetailsView.swift`、`SeriesDetailView.swift`、`PersonDetailView.swift`、`PlaybackLaunchCoordinator.swift`、`UserDataStore.swift`、`ServersView.swift`、`LANDiscovery.swift` 和 `AccountVault.swift`。 |

源码核对中同时处理了四处状态问题。迟到的跳转事件仅能结束对应请求。拖动取消旧连接后，正在暂停的上游请求也随之取消。切段时按语言与轨道信息选择新片源字幕，显式关闭会保留，旧段停止上报先于新段开始。收藏与已看状态按账号、条目和字段处理同时写入，失败会回到之前的状态。

新增及更新的测试源码覆盖 Jellyfin 请求和字段、VR 命名与几何、字幕解析、连续跳转与超时、外部直链缓存、HTTP 429 和 Range、回环重签和断流续传、引擎切换与后台命令、播放上报顺序，以及收藏与已看状态。

## 播放路径与真机验证边界

- mpv 将原尺寸 VideoToolbox 解码表面交给 Vulkan／MoltenVK。全景着色器从 NV12／P010 原始亮度和色度平面投影视口，再合成输出。平面片源使用正常画幅和旋转信息。支持原生路径的全景从 `AVPlayerItemVideoOutput` 提供 NV12／P010，由 Metal 纹理缓存读取。
- 本地与远程 UHD 跳转使用关键帧。拖动提交后的播放恢复、8K HEVC `hev1`／`hvc1` 持续 60 fps、HDR 色彩、120 Hz 体感界面和后台恢复都需要对应设备、网络和真实片源确认。
- 远程直链缓存按当前播放会话使用。符合条件的过期跳转可重签。同一媒体传输中断后，续读需要能核对同一端点、强 ETag 和 Range 边界。外部 DNS 主机的后续跳转限在已获委派的同一主机上。可分类为公网的 IP 字面量允许有限的 HTTPS 高端口；外部请求始终匿名发送。HTTP 429 按上游限流处理。
- Jellyfin UDP 广播发现取决于系统局域网权限及 Apple 的 multicast entitlement。默认工程保留手动地址登录入口。 [Apple 局域网隐私说明](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)
- iPhone 和 iPad 均使用同一原生工程。着色器、原生 HDR、字幕、PiP、锁屏媒体命令、iPad 侧边栏及窄窗口行为待 Xcode 与实机验证。图片缓存和首页快照按账号隔离；视频按需串流。

## 无签名交接

在指定提交运行 `bash scripts/package-unsigned-ipa.sh`，交付 `ViewArc-*-unsigned.ipa` 和源码提交号。 [构建说明](BUILD.md)
