![ViewArc](docs/assets/icon.png)

# ViewArc

ViewArc 是面向自有 Jellyfin 服务器的原生 iPhone 与 iPad 播放器，采用 SwiftUI 与 Metal 构建。它在同一个原生界面里播放普通影视、高码率 VR180 / 360° 与鱼眼全景片，也能直接播放设备上的视频文件，并提供可选的 AI 实时翻译与配音。应用界面为简体中文。

## 安装与更新

需要 iOS / iPadOS 18.0 或更高版本，以及一个能给 IPA 签名安装的工具。

1. 在本仓库的 [Releases](https://github.com/TheWiseWolfHolo/viewarc-ios/releases) 下载 `ViewArc-*-unsigned.ipa`。
2. 用自己的签名工具签名并安装。
3. 打开应用，填写 Jellyfin 服务器地址后登录。只想看本机视频时，在登录页点「播放本机视频」。

应用启动时会检查新版本，有更新时在设置入口显示提示。在设置页「关于」里可以查看更新说明、手动检查或关闭自动检查。点下载后，应用把 IPA 取到本机并核对大小与 SHA-256，随后弹出分享面板。请沿用原来的签名和应用标识覆盖安装，保留账号、偏好和观看进度。

## 能做什么

### 播放

- **三套引擎自动选路**：普通 H.264 / `hvc1` MP4 优先用 AVPlayer。VR180、360° 全景与鱼眼片源优先用自研 NativeVR 管线（FFmpeg 解封装、VideoToolbox 硬件解码、Direct Metal 渲染），转动视角时解码队列不重置。MKV、WebM 等容器和异常回退交给 libmpv。直放失败会换一次引擎并保留进度，服务器转码只在你同意兼容播放时发生。
- **全景投影**：自动识别并按片源记住投影偏好。支持平面、VR180、360° 等距柱状、鱼眼（含镜头预设与校准）、曲面影院、Cubemap 与 EAC 3×2，支持单目、左右、上下立体和手机双目模式。陀螺仪跟踪带三档躺看姿势、极点保护与一键校平。
- **操控**　拖动进度条时向上滑可精细定位，跳转后可点「回到」返回原处。全景播放时按住回正按钮可以换握姿，松手后保持取景。支持快进快退步长调整、章节、画中画、跳过片头片尾、自动连播、硬件键盘快捷键和防误触锁屏。
- **对白与书签**　按台词查找、逐句跳转，或用两句对白校正文字外挂字幕的时间漂移。书签可以同时记住播放位置和全景取景。选择「保存到本机对白库」后，还可以在多部影片里查找台词。
- **字幕与音频**：内嵌字幕、Jellyfin 外挂字幕（SRT、VTT、ASS、PGS）和从「文件」导入的字幕；VR 里可选头锁或空间固定；音频与字幕延迟都能按 `±0.1` 秒微调。

### 本机视频

- 入口在「媒体库」页顶部的「本机视频」，登录页也有。
- 三种添加方式：把文件放进系统「文件」应用的 ViewArc 文件夹；在应用内添加单个文件或整个文件夹（原文件留在原处）；在其他应用里选「用 ViewArc 打开」。
- 与服务器片源共用投影设置和播放界面。观看进度只存在本机。
- 同目录下与视频同名的外挂字幕（`片名.srt`、`片名.zh.ass` 等）会一起载入。单独添加某个文件时，系统可能不允许读取旁边的字幕，这种情况请添加整个文件夹。
- 文件或文件夹失去访问权限时，在本机视频页点「重新选择」。本机视频可以翻译文字外挂字幕，暂不支持音频同传。

### 浏览

深色影院与跟随系统两种外观，iPad 宽窗显示侧边栏并适配分屏。首页有继续观看与剧集下一集，支持多分段影片连播、分类浏览、全局搜索、演员作品页和收藏，图片缓存按账号隔离。

### AI 翻译与配音

按播放会话启用，接你自己的模型接口（OpenAI 兼容接口或 Gemini Live）。翻译时间轴缓存在本机，可选实时配音，配置可通过 iCloud Drive、WebDAV、Cloudflare R2 或 AWS S3 在设备间同步。

在「对白与书签」里也能单独翻译文字外挂字幕。确认前可以看到接收地址和请求次数上限。已有译文可以直接从本机缓存读取，支持双语显示、修改和导出 SRT。

## 隐私与安全边界

- 没有内置遥测、统计或第三方中转服务，媒体请求直连你自己的 Jellyfin 服务器。
- Jellyfin 登录 Token 与 AI 接口密钥只存在系统钥匙串，不写进普通配置文件和诊断日志。
- 公网服务器强制 HTTPS，明文 HTTP 只在局域网地址上经你确认后使用。
- 外部媒体直链用独立的匿名会话请求，不带 Jellyfin 认证头、Cookie 或 Referer。
- 检查和下载更新时访问 GitHub，请求不带任何账号信息。关掉自动检查后，只有手动操作才会访问。
- 本机视频的观看记录留在设备上。主动确认联网翻译外挂字幕时，会把字幕文本和选用的影片词表发给配置的服务，不上传音视频。
- 播放诊断只记录阶段、模式与数字错误码，不含凭据、服务器地址和片名。

## 自己构建

需要 macOS 15.6+、Xcode 26.0+（Swift 6.2、iOS 26.0 SDK）。工程是仓库里的 `ViewArc.xcodeproj`（共享方案 `ViewArc`），链接本地 SwiftPM 包 `Packages/ViewArcCore` 和固定版本的 `MPVKit 1.0.0`。

```bash
# 打无签名 IPA，产物在 build/ 下
bash scripts/package-unsigned-ipa.sh

# 核心包测试，macOS 和 Linux 都能跑
swift test --package-path Packages/ViewArcCore

# macOS 上跑全部测试并做设备版编译
bash scripts/check-macos.sh

# 仓库静态检查，只需要 Python 3
python3 scripts/static-audit.py
```

没有本机 Mac 时，可以在云端 macOS 按指定提交[单独打包](docs/BUILD.md)。GitHub Actions 在向 `main` 推送代码时会自动测试并打包。手动运行默认只打包，可另选测试、发布或生成界面截图。

## 工程结构

| 路径 | 职责 |
| --- | --- |
| `ViewArc/App` | 入口与路由、登录、设置、更新检查、播放器界面、抽屉与 AI 翻译配置 |
| `ViewArc/Library` | 首页、目录、影片与剧集详情、本机片库、搜索、演员与收藏 |
| `ViewArc/Design` | 色板、响应式布局、通用组件、骨架屏与缩略图缓存 |
| `ViewArc/Playback` | 三套引擎、本地流转发、本机视频探测、AI 翻译与配音、字幕与诊断 |
| `ViewArc/VR` | 投影映射、Direct Metal 渲染、陀螺仪姿态、手势与单片偏好 |
| `ViewArc/Security` | 钥匙串里的账号与密钥 |
| `Packages/ViewArcCore` | 独立 SwiftPM 包：Jellyfin 协议与模型、播放协议、版本比较、AI 翻译核心与投影参考 |
| `Tests/ViewArcTests` | 依赖 iOS SDK 的单元测试与截图生成器 |
| `scripts` | 静态检查、测试、打包、截图和演示服务器 |
| `docs` | 构建、实现记录、接口约定、技术调研、验收清单、待办与第三方组件 |

## 文档

- [更新记录](CHANGELOG.md)
- [构建、截图与发布](docs/BUILD.md)
- [当前实现与验证边界](docs/STATUS.md)
- [Jellyfin 接口与播放协商](docs/JELLYFIN.md)
- [技术调研与架构选型](docs/TECHNICAL-RESEARCH.md)
- [人工真机验收清单](docs/DEVICE-ACCEPTANCE.md)
- [待办](docs/TODO.md)
- [第三方组件与许可证记录](docs/THIRD-PARTY.md)

## 许可

ViewArc 自有源码采用 [MIT License](LICENSE)。项目链接固定版本的 [`MPVKit` 1.0.0](https://github.com/mpvkit/MPVKit/releases/tag/1.0.0)（根许可证 LGPL-3.0，所选产品为 `MPVKit`，不含 GPL 产品），提交哈希、校验和与分发要求见 [第三方组件与许可证记录](docs/THIRD-PARTY.md)。
