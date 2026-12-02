# 实现与验证记录

## 当前阶段

这是 0.1.0 首轮设备候选的源码修订。包含 Jellyfin 登录、按原始层级浏览、普通播放、手持全景播放和 iPad 分栏导航。此次修订集中处理了播放会话重开、轨道选择、转封装与转码、Metal 全景首帧、窗口与输入生命周期。

| 交付环节 | 记录 |
| --- | --- |
| 源码 | SwiftUI 主界面、Jellyfin 本地包、Keychain、AVFoundation、Metal 和回环串流已完成当前修订。 |
| Windows 静态检查 | 2026-12-02，38 个 Swift 文件通过语法解析，工程与资源配置通过静态核对。Bash 模拟了默认双设备、单设备覆盖、测试失败和没有模拟器时的构建行为。 |
| Swift 运行测试 | 核心包与 App 宿主共 35 个 XCTest 方法，待在具备 Swift 工具链的环境执行。 |
| Xcode 实际编译 | 待执行 `bash scripts/check-macos.sh`，分别记录 iPhone、iPad 模拟器宿主测试和无签名通用真机构建。 |
| 真机安装和功能 | 待签名，并分别在 iPhone、iPad 上安装和验证。 |
| 人工体验 | 待按 [人工验收清单](DEVICE-ACCEPTANCE.md) 走查。iPad 单列 18.x、26.x 的窗口表现和真机功能。 |

## 验证边界

- 静态检查使用 tree-sitter 解析 Swift，核对了 31 个 Xcode 工程对象与共享 scheme 引用、本地包路径、plist、隐私清单、资源 JSON、图标 PNG、GitHub Actions YAML、Bash 语法和文档相对链接。Swift 类型检查、Metal 编译和 iOS 运行留在对应的构建与验收阶段。
- Jellyfin 的请求、分页及串流路由包含自动化用例。尚待真实反向代理、超过万条的真实目录，以及用户服务器上的 Direct Play、Remux、HLS 转码和观看进度往返测试。
- 搜索呈现 Jellyfin 返回的顺序，部分服务端版本会限制候选数量。实际 AV 轨道无法唯一匹配时，播放诊断与上报保留未知，需要用带可辨别音轨和字幕的样片核对映射。
- VR 贴图、左右眼采样及 HLS 重写有用例。Metal 编译、纹理像素布局、横竖屏的 Core Motion 朝向、8-bit 与 10-bit / HDR 转换、不同设备的零拷贝路径和回环请求均待 Apple 平台验证。HDR 的显示效果和高分辨率的性能需要对应真机与样片。
- 格式取决于 AVFoundation、设备的解码器及 Jellyfin 串流路径。仅有设备级 codec 查询和媒体流元数据。MKV／WebM、AV1／VP9、特殊音频及 SRT／ASS／VTT 在各路由上的外显行为均待实测，尤其是独立字幕、字幕样式和选择音轨后的 Direct Play 行为。
- 手机头显的双目同屏、瞳距及镜片畸变、双鱼眼和 Cubemap 当前未实现。WebDAV、Files、SMB、Emby 未接入。缩略图仅使用内存缓存，未实现离线媒体或持久化浏览缓存。
- 需要服务端预先打开的直播流、DVD／Blu-ray／ISO 直放当前未接入。移除账号会删除本机凭据，服务端 Token 由 Jellyfin 账号管理。
- macOS 交接脚本默认覆盖两个设备族。现用 GitHub 镜像预装 26.x runtime，18.x 单独选已安装的 runtime 或真机。宿主测试覆盖项目代码，iPad 的分屏、可缩放窗口、Stage Manager、局域网权限和设备解码按各自环境验收。无签名构建通过后，通过可信环境签名 IPA。真实服务器只在设备验收时连接。
