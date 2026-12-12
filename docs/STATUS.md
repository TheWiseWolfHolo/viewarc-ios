# 实现与验证记录

## 2026-12-13 0.3.1（16） 首次进入全屏播放器闪退

- **故障依据**　0.3.0 的真机崩溃摘要显示主线程写入栈保护区，Swift 正在解析播放器视图类型。对照 `e385941` 的 arm64 可执行文件，首轮布局、计时器、播放状态、会话、键盘处理五处调用偏移吻合。键盘处理返回地址前一条指令调用 Swift 类型元数据实例化函数。现有证据指向首轮布局栈溢出，未发现崩溃线程指向媒体解码器。
- **修复**　画面、键盘、顶栏、中央控制和底部菜单分别构建。各组事件在播放器背景并列观察，播放和退出仍由同一会话管理。新版 arm64 包中已移除原有四层连续调用。读取影片信息与准备播放分开提示，进度提示留在播放按钮内。
- **对照**　[保留旧播放器的测试](https://github.com/TheWiseWolfHolo/viewarc-ios/actions/runs/48997542749) 和[修复版发布测试](https://github.com/TheWiseWolfHolo/viewarc-ios/actions/runs/49000854852) 都在 iPhone 和 iPad 模拟器使用优化编译，关闭隐式类型擦除。从演示 Jellyfin 首次全屏打开 VR 条目、退出、打开本机普通短片并退出，均通过。旧版在模拟器上未复现真机栈溢出。截图能证明全屏控件已出现，VR 截图处于加载状态，不能证明首帧或真实 8K 播放。
- **测试修正**　[首次发布检查](https://github.com/TheWiseWolfHolo/viewarc-ios/actions/runs/48998483150) 因 iPad 临时编码 MOV 超时、重写时文件移除失败而停止。改用测试包内的固定合成短片，保留视频轨默认禁用、启用与解码断言及超时时限。修订后该用例在两台模拟器均通过，样片未进入 IPA。
- **发布**　Xcode 26.6 编译通过，Linux 和 macOS 各通过 107 项核心测试，两台模拟器各通过 109 项常规测试，截图用例单独通过，各生成 20 张图。发布前必须通过全屏进入和退出检查。手动只打包的默认行为不变。
- **下载核对**　[v0.3.1-b16](https://github.com/TheWiseWolfHolo/viewarc-ios/releases/tag/v0.3.1-b16) 指向 `46b6e80`。应用更新地址返回的清单、发布附件、构建日志及下载的无签名 IPA 一致，20,663,613 字节，SHA-256 为 `050193265cec9dbdbb8f9d85165c67b6b6e2707c82db476ac9026a74ebd9aa88`。真机冷启动后首次打开 VR、返回再打开另一段仍待复测。

## 2026-12-12 0.3.0（15） 续播、对白与空间书签

- **发布**　[发布任务 48992825294](https://github.com/TheWiseWolfHolo/viewarc-ios/actions/runs/48992825294) 从 `main` 的 `e385941` 构建并发布了 [v0.3.0-b15](https://github.com/TheWiseWolfHolo/viewarc-ios/releases/tag/v0.3.0-b15)。标签和 IPA 中的提交号一致。
- **观看体验**　按账号保存待同步的进度，按轨道特征恢复剧集音轨和字幕。拖动进度条支持精细定位和返回。全景播放时可以按住回正按钮换握姿，书签保留时间与取景。
- **对白**　支持逐句重听、两句校准、手动保存到本机对白库与跨片检索。外挂字幕可在确认后联网翻译，译文可以缓存、修改和导出。
- **自动测试**　Linux 和 macOS 各通过 107 项 SwiftPM 测试。iPhone 和 iPad 模拟器各运行 110 项，109 项通过，1 项截图用例按设计跳过，零失败。覆盖本机续播、过期回调、字幕校准、对白账号隔离、空间书签及翻译保存失败等情况。Linux 缺少 Pillow，图标像素检查已在本地静态检查中通过。
- **截图**　[运行 48988888976](https://github.com/TheWiseWolfHolo/viewarc-ios/actions/runs/48988888976) 在 `f164163` 上单独执行了截图用例，使用演示数据，iPhone 和 iPad 各 19 张。之后仅调整打包、版本和文档，发布时未重复截图。
- **包体核对**　Xcode 26.6 编译无签名 arm64 设备版，最低系统 18.0，支持 iPhone 和 iPad。通过应用使用的公开地址读取 `latest.json` 并下载 IPA，核对更新说明、ZIP、包内版本、架构与渲染资源。下载的 IPA 为 20,785,079 字节，大小与摘要均和构建日志、发布附件、更新清单一致。SHA-256 为 `61a00d484b3967c15478bfdaf458c473b6097cde239192856ec62eefc7b9b6ba`。
- **验证边界**　未签名或安装，未连接真实 Jellyfin 或 AI 服务。真机 8K、HDR、音画同步、陀螺仪手感、画中画与长时耗电仍待验证。NativeVR 音频时钟沿用现有变速算法，Xcode 仍报告 `lowQualityZeroLatency` 弃用警告。

## 2026-12-11 0.2.0（14）：陀螺仪静止抖动与换段按钮

- **抖动**：真机反馈手机静置、画面暂停时仍左右晃动，关陀螺仪后消失。原因是画面朝向接近正下或正上时偏航角由接近零的水平分量算出，现改为在极点附近用屏幕右向量推算。另给视角留 0.15° 余量，吸收传感器噪声。
- **复现**：用同一公式模拟 0.05° 噪声，手持平视时偏航摆幅 0.26°，平放桌面约 7°，朝正上方约 9°。
- **换段**：分段影片和剧集在播放画面中央显示上一段、下一段，抽屉列表保留。
- **验证与发布**：运行 48767745033（`d3a7785`）通过 SwiftPM 测试、模拟器测试和打包，发布 `v0.2.0-b14`；下载 `latest.json` 和 IPA 核对大小、SHA-256、包内版本号与提交号一致。本次未跑截图，也未做异家审查。
- **未验证**：真机静置与慢速转动手感；中央换段按钮在各尺寸屏幕上的排布。

## 2026-12-11 0.2.0（13）：浏览界面、缓存与全景格式

- **界面**：纯黑白底色，首页与详情页改用大图，片库筛选与排序收进工具栏菜单；修复加载中筛选栏跑到屏幕中间。
- **缓存**：缩略图内存缓存改链表实现，滚动回看时保留在途请求；剧集页先显示快照再刷新，首页大图预取。
- **全景与 3D**：补充中文片名写法与内嵌元数据读取，新增前后双鱼眼和 180° 柱面投影；陀螺仪按重力方向换算偏航和俯仰，拖动幅度按视场角换算。
- **验证**：GitHub Actions 运行 48755230031（`b799ef2`）通过静态检查、SwiftPM 测试、模拟器测试、无签名 IPA 打包和 iPhone、iPad 截图。
- **发布**：运行 48758833804（`b799ef2`）发布了 `v0.2.0-b13`。从应用使用的地址下载 `latest.json` 和 IPA，大小、SHA-256、包内版本号与提交号均核对一致。
- **审查**：Antigravity Gemini 对 `64c5d0a..HEAD` 做过一轮只读审查，确认项已处理。VR360/VR180 标签盖不过文件名鱼眼线索一条沿用原行为。
- **已知情况**：iPad 模拟器首页冷启动时，6 秒截图里图片仍在淡入，14 秒截图已全部出现；加载耗时没有单独测量。
- **未验证**：真机安装与更新；陀螺仪方向和手感；各投影用真实片源的观看效果。自定义网格的 SV3D、容器初始旋转和隔行立体不支持。

## 2026-12-10 0.2.0（12）：本机视频、应用内更新与发布流程

- **本机视频**：应用文件夹、添加文件或文件夹、从其他应用打开。平面片走 AVPlayer 或 mpv，全景片走 Direct Metal，续播进度记在本机，播完可原地重播。
- **应用内更新**：读取最新 Release 附带的 `latest.json`，下载 IPA 后核对大小与 SHA-256，再交给分享面板。清单走下载链接，不占 GitHub 匿名 API 的访问额度。
- **发布**：工作流手动勾选 `release` 后，测试与打包通过才建 Release。
- **界面**：修复退出播放时的画中画回调闪退、横向列表裁切、筛选栏灰底、设置页图标不一致，新增 iPad 的 ⌘, 快捷键。
- **验证**：GitHub Actions 运行 48576850225（`bc7d942`）通过静态检查、SwiftPM 测试、模拟器测试（92 项，截图用例按设计跳过，0 失败）、无签名 IPA 打包和 iPhone、iPad 截图。`DirectVideoTrackRecoveryTests` 在生成样本时偶发失败（`fdcedae`、`918ac83` 各一次，后一次让首次发版中止），`f3ca136` 起样本写入失败会重写一次，重写路径尚未实际触发过。
- **发布**：运行 48585634928（`f3ca136`）发布了 `v0.2.0-b12`。从应用使用的地址下载 `latest.json` 和 IPA，大小、SHA-256、包内版本号与提交号均核对一致。
- **审查**：OpenCode Gemini 对本机播放与更新下载做过一轮只读审查，4 项阻断和 3 项提醒均已处理。
- **未验证**：真机安装；mpv 与 Direct Metal 的本机播放和 VR 观看；更新包在真机上下载并交给签名工具。回退到 mpv 后改投影、认出立体格式后换引擎这两处修复只核对过代码。

## 2026-12-10 界面重构、Liquid Glass 与操作逻辑打磨

围绕播放器操控效率、信息层级、深浅色一致性与开源文档完成新一轮全量界面重构：

- **共享设计底座与资产**：在 `ArcComponents` 中新增 `arcGlass(in:interactive:darkFallback:)` 与 `ArcGlassGroup`（iOS 26 使用原生 Liquid Glass，iOS 18 回退毛玻璃与高光描边）；统一 `ArcBadge` 的叠加与内联样式；修复 `ArcShimmerModifier` 为真实的透明度呼吸动效并补齐 `ArcSkeletonGrid`、`ArcSkeletonRows`；新增共享 `ArcDelayControl`（滑块 + `±0.1` 微调 + 归零）与 `ArcLanguagePicker`；新增独立 `BrandMark` 图像资产；`ArcTheme.homeHeroScrim` 改为自适应浅深色页面底色；`JellyfinClient.nextUp` 增加可选 `seriesID` 参数。
- **播放器 HUD 与四页实时抽屉**：底栏重构为分组玻璃胶囊并加入 `ViewThatFits` 兼容 343pt 窄屏；投影、字幕与音轨、翻译、倍速统一采用带勾选态的 1-Tap 菜单，投影收口为两级模型消除 `.mkx200` 与通用鱼眼冲突；统一中央按钮、图标、键盘、方向键、VoiceOver 与锁屏远程控制的快进快退步长；进度条新增精细定位胶囊、章节名与进出触感反馈；画中画提拔至顶栏、跳过片头改实心白底、「即将播放」改为右下角卡片；抽屉拆出 `PlayerDrawerOptions.swift` 并改为「画面 / 字幕 / 翻译 / 播放」四页，打开抽屉时隐藏 HUD 并暂停自动连播倒计时，横屏侧栏不加暗幕以保留画面调参真实亮度。
- **媒体库、详情、登录与设置**：首页大图去重并适配浅色模式，继续观看卡片一键直放续播，长按菜单经 `AppModel.open` 提供可靠播放与从头播放入口；修复多分段影片 `autoplay` 时序竞态并补齐等待提示；详情页主操作区收口为单行，轨道选项改为自然宽度横向胶囊并隐藏单音轨菜单；剧集页追踪整剧下一集、保留全看完重播兜底并补齐进度与简介；目录、搜索、演员与收藏页补齐骨架屏并统一 4 个 iPhone 根 Tab 的 `gearshape` 设置入口；登录页使用真实 `BrandMark`、已保存账号置顶并长按确认移除、局域网发现保持手动并上移至地址框下；设置页重排为 6 组，AI 翻译设置拆分为分级导航。
- **当前验证边界**：Windows 本机已通过 `scripts/static-audit.py`（0 警告）、`git diff --check` 及跨模型只读编译与交互审查（5 条 WARN 均已修复），待 macOS / Xcode 26 编译与真机实测确认。

## 2026-12-09 全量加固、音频止卡与视觉翻新

已将 `feature/ai-live-translation` 合入 `main` 并对齐远端，当前工作基线切回 `main`。本轮围绕 iPhone 音频卡顿根治、系统隐含不变量修复、性能热点优化、深浅色与 iPad／iPhone 界面翻新、新图标替换及自动化静态门禁完成重构。

- **三引擎播放与 iPhone 音频止卡**：保留 AVPlayer（普通直放）、NativeVR（FFmpeg + VideoToolbox 硬解 + Direct Metal 渲染）和 libmpv（广格式与回退）三引擎架构。NativeVR 仅在首轮预卷等待视频帧，播放中不再因视频掉队暂停音频时钟；音频缓冲区下限改为 30 ms 滞回至 350 ms 恢复，预卷增至 250 ms，音频解码线程提升至 `.userInteractive` QoS，修复 FFmpeg seek 越界符号反转与自动 flush 后音频失声。配置 48 kHz 音频会话与 20 ms I/O 缓冲，为 libmpv 补齐音频缓冲与 iPhone 内存上限，并统一单源 `CMMotionManager`。
- **渲染、VR 数学与协议不变量**：`DirectMetalVRRenderer` 画面与参数未变化时跳过 `nextDrawable()`，`CAMetalLayer` 属性变更回归主线程；修正 Metal 与 GLSL 的 EAC 3×2 边缘采样与标量 PQ 传递函数；修正持续偏航、极点、VR180 边界与校平数学；中继缓存按 AI 翻译开启按需采集，允许同路径与强 ETag 的 CDN 节点切换；替换全仓逐字节 HTTP 读流为块读，修复时间轴损坏静默清空、外挂字幕 UUID 归一化、目录回放缓存失效及 Keychain 重复写入。
- **界面翻新与图标**：统一 `ArcTheme` 与响应式 `ArcLayout`，补齐浅色模式可读性、移除媒体卡片 `GeometryReader` 与 9 层叠加字幕描边、拆分播放器高频状态宿主并节流锁屏 Now Playing 刷新、升级播放器抽屉分段滑块与卡片按压微动效，并替换 1024×1024 应用图标。
- **可自动执行约束与测试**：新增 `scripts/static-audit.py` 静态门禁；在 `Packages/ViewArcCore/Tests` 新增 20 组固定种子属性测试，在 `Tests/ViewArcTests` 修复旧测试并补齐音频缓冲、中继按需缓存、VR 边界、EAC 采样和播放生命周期回归测试；打包脚本改为按 `identity == "mpvkit"` 读取 `Package.resolved`。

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
