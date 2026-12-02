# 实现与验证记录

## 当前阶段

这是 0.1.0（构建 7）的源码修订。mpv 路径使用 VideoToolbox 直接硬解，`gpu-next` 将原尺寸硬解表面导入 Metal 纹理，libplacebo 从完整输入采样到 `CAMetalLayer` 的视口。已撤掉构建 6 的降采样、CPU 帧转换和像素缓冲池。远程高分辨率片源按关键帧跳转，Jellyfin `Tags` 参与 VR 识别，中继在播放器断开时取消对应的旧上游请求。

| 交付环节 | 记录 |
| --- | --- |
| 源码 | SwiftUI、Jellyfin 本地包、AVFoundation、libmpv、Metal 和回环串流已完成当前修订。 |
| Windows 源码查阅 | 已核对 MPVKit 1.0.0 的 GPU 上下文和 mpv 0.41.0 的硬解表面导入源码。 |
| Swift 单测 | 已补跳转事件、着色器资源与参数、Jellyfin 标签与布局、中继暂停任务取消用例。尚未执行。 |
| Xcode 实际编译 | `92e613f` 的首次编译报硬解格式诊断的可选值错误。已显式解包，待重新无签名编译。 |
| 真机安装和功能 | 交付无签名 IPA，由用户自行签名、安装和验证。 |
| 人工体验 | 待按 [人工验收清单](DEVICE-ACCEPTANCE.md) 走查。iPad 单列 18.x、26.x 的窗口表现和真机功能。 |

## 验证边界

- 当前工程包含 34 个 Xcode 对象。已核对 MPVKit 产品和固定提交，也已核对 `Libmpv` 发布包的校验和、iOS 真机 arm64 及模拟器切片。SwiftPM 实际解析、完整依赖链接、Swift 类型检查、Metal 编译和 iOS 运行待 Xcode 验证。
- Jellyfin 的请求、分页及串流路由包含自动化用例。尚待真实反向代理、超过万条的真实目录，以及用户服务器上的 Direct Play、Remux、HLS 转码和观看进度往返测试。
- 搜索呈现 Jellyfin 返回的顺序，部分服务端版本会限制候选数量。实际 AV 轨道无法唯一匹配时，播放诊断与上报保留未知，需要用带可辨别音轨和字幕的样片核对映射。
- VR 贴图、左右眼采样及 HLS 重写有用例。Metal 编译、纹理像素布局、横竖屏的 Core Motion 朝向、8-bit 与 10-bit / HDR 转换、不同设备的零拷贝路径和回环请求均待 Apple 平台验证。HDR 的显示效果和高分辨率的性能需要对应真机与样片。
- mpv 使用 VideoToolbox 表面导入和 Vulkan／MoltenVK 的 GPU 呈现。实际支持的 HEVC 档次、NV12／P010、HDR、8192 × 4096 持续 60 fps、关键帧恢复耗时和窗口缩放需在目标 iPhone、iPad 上确认。硬件配置不支持指定片源时，mpv 直放报告失败。远程直放的落点受关键帧间隔影响。 [mpv 表面导入](https://github.com/mpv-player/mpv/blob/v0.41.0/video/out/hwdec/hwdec_vt_pl.m)
- 手机头显的双目同屏、瞳距及镜片畸变、双鱼眼和 Cubemap 当前未实现。WebDAV、Files、SMB、Emby 未接入。目录和详情使用账户隔离的内存快照，图片使用有容量和寿命上限的本机缓存。视频本体按需读取。
- 需要服务端预先打开的直播流、DVD／Blu-ray／ISO 直放当前未接入。移除账号会删除本机凭据，服务端 Token 由 Jellyfin 账号管理。
- 按 [无签名 IPA 打包说明](BUILD.md) 交付。Jellyfin／OpenList／115 连接、真实片源和设备表现由用户验收。
