# 实现与验证记录

## 当前阶段

这是 0.1.0（构建 5）的源码修订。构建 3 在用户真机识别到一条视频轨，原生层仍未获得首帧。构建 5 加入 libmpv 本地播放后端，远程原片和已识别的全景或立体原片从打开时使用该后端。其他原片先由 AVPlayer 播放，出现首帧超时或符合条件的本机开流、解码错误时自动切换一次，保留播放位置、回环中继和原片路线。服务器转封装与转码继续由 AVPlayer 播放。

| 交付环节 | 记录 |
| --- | --- |
| 源码 | SwiftUI、Jellyfin 本地包、AVFoundation、libmpv、Metal 和回环串流已完成当前修订。 |
| Windows 静态检查 | 2026-12-03，已核对 56 个 Swift 文件的语法、工程引用、包锁、App 构建号、plist、Bash 语法和文档链接。 |
| Swift 运行测试 | 构建 5 的核心包及 App 宿主测试待在具备 Swift 和 Xcode 的环境执行。 |
| Xcode 实际编译 | 待执行 `bash scripts/check-macos.sh`，分别记录 iPhone、iPad 模拟器宿主测试和无签名通用真机构建。 |
| 真机安装和功能 | 待签名，并分别在 iPhone、iPad 上安装和验证。 |
| 人工体验 | 待按 [人工验收清单](DEVICE-ACCEPTANCE.md) 走查。iPad 单列 18.x、26.x 的窗口表现和真机功能。 |

## 验证边界

- 当前工程包含 34 个 Xcode 对象。已核对 MPVKit 产品和固定提交，也已核对 `Libmpv` 发布包的校验和、iOS 真机 arm64 及模拟器切片。SwiftPM 实际解析、完整依赖链接、Swift 类型检查、Metal 编译和 iOS 运行待 Xcode 验证。
- Windows 桌面 FFmpeg 已从禁用了视频轨的合成 H.264 MOV 中解出非黑像素。App 宿主测试 `testMPVOutputsVisiblePixelsFromOriginalAsset` 用合成片检查 iOS libmpv 交付的 BGRA 帧及像素值，将随构建脚本运行。
- Jellyfin 的请求、分页及串流路由包含自动化用例。尚待真实反向代理、超过万条的真实目录，以及用户服务器上的 Direct Play、Remux、HLS 转码和观看进度往返测试。
- 搜索呈现 Jellyfin 返回的顺序，部分服务端版本会限制候选数量。实际 AV 轨道无法唯一匹配时，播放诊断与上报保留未知，需要用带可辨别音轨和字幕的样片核对映射。
- VR 贴图、左右眼采样及 HLS 重写有用例。Metal 编译、纹理像素布局、横竖屏的 Core Motion 朝向、8-bit 与 10-bit / HDR 转换、不同设备的零拷贝路径和回环请求均待 Apple 平台验证。HDR 的显示效果和高分辨率的性能需要对应真机与样片。
- 格式取决于实际后端、设备的解码能力和 Jellyfin 提供的串流。libmpv 优先尝试 VideoToolbox copy-back，软件渲染输出 8 位 RGB 后交给 Metal。已识别的内建立体布局可补充 Jellyfin 与文件名信息。验证首帧、拷贝成本、实际硬件解码、暂停和跳转、音轨与内嵌字幕，并记录 MKV／WebM、AV1／VP9、特殊音频、高位深和外置字幕在各路由的真实结果。libmpv 会话缓存有内存上限，播放结束后释放。
- 手机头显的双目同屏、瞳距及镜片畸变、双鱼眼和 Cubemap 当前未实现。WebDAV、Files、SMB、Emby 未接入。目录和详情使用账户隔离的内存快照，图片使用有容量和寿命上限的本机缓存。视频本体按需读取。
- 需要服务端预先打开的直播流、DVD／Blu-ray／ISO 直放当前未接入。移除账号会删除本机凭据，服务端 Token 由 Jellyfin 账号管理。
- macOS 交接脚本默认覆盖两个设备族。现用 GitHub 镜像预装 26.x runtime，18.x 单独选已安装的 runtime 或真机。宿主测试覆盖项目代码，iPad 的分屏、可缩放窗口、Stage Manager、局域网权限和设备解码按各自环境验收。无签名构建通过后，通过可信环境签名 IPA。真实服务器只在设备验收时连接。
