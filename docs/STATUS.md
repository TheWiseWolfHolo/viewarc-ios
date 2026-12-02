# 实现与验证记录

## 2026-12-03 功能分支源码审计

从 `feature/ai-live-translation` 的 `e745b69` 接手。审计开始时工作区干净，领先私有远端的 `ffc47a6` 三个提交。配置中的 Build 仍为 11。

| 交付环节 | 状态 |
| --- | --- |
| Windows 源码核对 | 已核对播放器、AI 翻译、配置同步、媒体浏览的调用路径和 Git 差异。界面依据 SwiftUI 源码审阅。 |
| Xcode 设备版编译 | Devin 打包 `3551455` 和 `219ad21` 时，AI 翻译设置页先后在目标语言输入框和接口连接区类型检查超时。`3984af7` 拆开表单与状态回调后，用户反馈已能播放。以下旋屏与视角更新改动仍待编译。 |
| 自动化测试 | 本轮未运行或修改测试。`testGyroscopeReversesImmediatelyAtVR180Boundary` 仍断言旧的边界回正行为。 |
| 真机签名、安装与验收 | 待用户在 iPhone 16 Pro 和 iPad 验收。陀螺仪方向、旋屏画幅、同一原片在播放和暂停时的流畅度，以及翻译时序与多设备同步均无本轮实测结果。 |

- 播放器按着色器参数和视口尺寸决定何时立即提交布局更新。旋屏请求被拒绝时按实际窗口方向恢复选择。进度条触控、VoiceOver 和拖动预览的状态一起核对。
- 同传输出跟随主音量与静音，使用字幕缓存时仍可在 1× 播放中生成配音。REST 预读在请求队列满时等待容量，当前支持单文件直放。HLS 独立音频路径尚未接入。
- 同步保留待处理冲突，编辑中的配置先在本机校验，再提交给同步。iCloud Drive、WebDAV、R2 与 AWS S3 的实际文件和服务行为仍待验证。
- 首页续播卡显示季集和剩余时间，搜索分页重试保留已加载的结果，目录刷新重新统计无法解析的条目。

### 旋屏与视角更新复查

- 用户反馈播放中转动和拖动仍有卡顿，横屏切竖屏后画面被挤压。mpv 0.41 会在视角参数更新后清掉渲染缓存和帧队列。常态沿用每秒最高 45 次的视角提交频率。只有持续提交视角的四分之一秒内，视频输出累计丢帧增加至少两帧，才把上限降为每秒 30 次，半秒后恢复。暂停时继续快速重绘，缓冲和跳转阶段按播放意图合并视角更新。 [mpv 0.41 渲染源码](https://github.com/mpv-player/mpv/blob/v0.41.0/video/out/vo_gpu_next.c)
- MPVKit 的 MoltenVK 后端在视频输出重新配置时读取图层尺寸。窗口尺寸稳定且片源支持跳转时，应用等正在进行的跳转结束，再以最新尺寸重新配置一次视频输出，收到成功回执后切换投影比例。mpv 会请求定位回当前进度，旋屏时可能短暂停顿。 [MPVKit MoltenVK 补丁](https://github.com/mpvkit/MPVKit/blob/288527dffbc6d3e63cce147fc7b520c64a791603/Sources/BuildScripts/patch/libmpv/0001-player-add-moltenvk-context.patch)
- mpv 0.42 已将常规渲染参数更新与帧队列重置分开。已核对的 MPVKit 1.0.0 和 1.1.0-n9.0.2 预览版都仍使用 mpv 0.41。让视角按屏幕刷新重绘同一视频帧，还需要独立的投影渲染路径。原生 Metal 渲染器已有复用视频帧、单独更新视角参数的实现。 [mpv 上游改动](https://github.com/mpv-player/mpv/commit/44ceaa64980020b815a9fec1b97cd1410c2d065b) [mpv 播放循环](https://github.com/mpv-player/mpv/blob/v0.42.0/player/playloop.c#L631-L652) [现有 Metal 渲染器](../ViewArc/VR/PanoramaRenderer.swift)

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
