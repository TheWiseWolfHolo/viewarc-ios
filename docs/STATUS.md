# 实现与验证记录

## 当前阶段

这是 0.1.0 第一轮源码交付，目标是从 Jellyfin 登录与按原始层级浏览，走到普通播放和手持全景播放。工程同时包含第二阶段的 VR180、左右和上下立体片源、单眼选择、手势、陀螺仪与单片设置。

| 交付环节 | 记录 |
| --- | --- |
| 源码 | SwiftUI 主界面、Jellyfin 本地包、Keychain、AVFoundation、Metal 和回环串流的首轮实现。 |
| Windows 静态检查 | 2026-12-02 通过。34 个 Swift 文件通过语法解析，同时核对了工程与资源配置。 |
| Swift 运行测试 | 已编写 24 个 XCTest 方法，待在具备 Swift 工具链的环境执行。 |
| Xcode 实际编译 | 待执行 `bash scripts/check-macos.sh`。 |
| 真机安装和功能 | 待签名、安装和运行。 |
| 人工体验 | 待按 [人工验收清单](DEVICE-ACCEPTANCE.md) 走查。 |

## 验证边界

- 静态检查使用 tree-sitter 解析 Swift，核对了 31 个 Xcode 工程对象与共享 scheme 引用、本地包路径、plist、隐私清单、资源 JSON、图标 PNG、GitHub Actions YAML、Bash 语法和文档相对链接。Swift 类型检查、Metal 编译和 iOS 运行留在对应的构建与验收阶段。
- Jellyfin 的请求、分页及串流路由包含自动化用例。尚待真实反向代理、超过万条的真实目录，以及用户服务器上的 Direct Play、Remux、HLS 转码和观看进度往返测试。
- VR 贴图、左右眼采样及 HLS 重写有用例。Metal 编译、纹理像素布局、横竖屏的 Core Motion 朝向、8-bit 与 10-bit / HDR 转换、不同设备的零拷贝路径和回环请求均待 Apple 平台验证。HDR 的显示效果和高分辨率的性能需要对应真机与样片。
- 格式取决于 AVFoundation、设备的解码器及 Jellyfin 串流路径。仅有设备级 codec 查询和媒体流元数据。MKV／WebM、AV1／VP9、特殊音频及 SRT／ASS／VTT 在各路由上的外显行为均待实测，尤其是独立字幕、字幕样式和选择音轨后的 Direct Play 行为。
- 手机头显的双目同屏、瞳距及镜片畸变、双鱼眼和 Cubemap 当前未实现。WebDAV、Files、SMB、Emby 未接入。缩略图仅使用内存缓存，未实现离线媒体或持久化浏览缓存。
- 需要服务端预先打开的直播流、DVD／Blu-ray／ISO 直放当前未接入。移除账号会删除本机凭据，服务端 Token 由 Jellyfin 账号管理。
- macOS 首轮交接应完成包测试、模拟器测试和 unsigned device build；再用可信环境签名 IPA。真实服务器只在设备验收时连接。
