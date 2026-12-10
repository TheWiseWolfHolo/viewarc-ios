![ViewArc](docs/assets/icon.png)

# ViewArc

ViewArc 是面向自有 Jellyfin 服务器的原生 iPhone 与 iPad 播放器，采用 SwiftUI 与 Metal 构建。它在同一个原生界面里同时处理普通影视、高码率 VR180 / 360° 与鱼眼全景播放，并提供可选的 AI 实时翻译与配音能力。应用界面为简体中文。

## 核心特性

- **三引擎原生播放**：普通 H.264 / `hvc1` MP4 优先使用 AVPlayer；VR180、360° 全景与鱼眼片源优先使用自研 NativeVR 管线（FFmpeg 解封装、VideoToolbox 异步硬件解码直出 `CVPixelBuffer`、Direct Metal 独立渲染，高刷视角变动不重置解码队列）；MKV、WebM 等广格式容器与异常回退交由 libmpv（VideoToolbox + Vulkan / MoltenVK）接管。符合条件的直放失败自动平滑切换一次引擎并保留当前进度，服务端视频转码仅在用户明确同意的兼容播放中触发。
- **全景投影与双目体验**：自动识别并按片源持久化保存投影偏好，支持普通平面、VR180、360° 等距柱状、多镜头鱼眼（含镜头预设与校准）、曲面影院、Cubemap 与 EAC 3×2，支持单目、左右、上下立体及手机双目模式。内置单源陀螺仪姿态追踪、三档躺看姿势、极点保护与一键校平，并支持 Direct Metal HDR / EDR 屏幕亮度余量采样。
- **精细化播放交互**：支持 iOS 26 Liquid Glass 分组胶囊底栏（iOS 18 自动回退系统毛玻璃材质），提供投影、字幕与音轨、AI 翻译与倍速的一步菜单；内置向上滑动触发 `0.25×` 精细进度定位与触感反馈、自定义快进快退步长、章节标记、画中画、跳过片头片尾、右下角自动连播卡片、硬件键盘快捷键及防误触锁屏。
- **字幕与音频调节**：支持内嵌字幕、Jellyfin 外挂字幕（SRT、VTT、ASS、PGS）及从系统「文件」导入本机字幕；支持 VR 头锁、空间固定与双目字幕渲染，并提供带 `±0.1` 秒微调与一键归零的音频和字幕延迟控制。
- **可选 AI 实时翻译与配音**：按播放会话按需启用，支持接入用户自有模型接口（OpenAI 兼容接口或 Gemini Live），将翻译时间轴缓存在本地，支持可选实时语音配音，并可通过 iCloud Drive、WebDAV、Cloudflare R2 或 AWS S3 在多设备间同步配置。
- **原生 iPhone 与 iPad 浏览**：支持深色影院与跟随系统浅色外观、iPad 宽窗侧边栏与分屏自适应、继续观看一键续播、剧集整剧下一集追踪、多分段影片连续播放、全局分类探索与搜索、演员作品页及按账号隔离的本地图片缓存。

## 隐私与安全边界

- 应用不内置遥测、统计或第三方中转服务，所有媒体请求直连用户自建的 Jellyfin 服务器。
- Jellyfin 登录 Token 与 AI 接口密钥仅保存在本机系统 Keychain，不写入普通配置文件或诊断日志。
- 公网服务器强制使用 HTTPS；仅局域网地址允许在用户显式确认后使用明文 HTTP。
- 外部媒体直链重定向通过独立匿名会话发出，不转发 Jellyfin 认证头、Cookie 或 Referer。
- 播放诊断报告仅记录播放阶段、模式与数字错误码，不包含凭据、服务器地址或片名。

## 系统要求与构建

- **运行环境**：iOS / iPadOS 18.0 或更高版本（iPhone 与 iPad 通用工程）
- **构建工具**：macOS 15.6+、Xcode 26.0+、Swift 6.2 工具链与 iOS 26.0 SDK

应用通过仓库内的 `ViewArc.xcodeproj`（共享方案 `ViewArc`）构建，链接本地 SwiftPM 包 `Packages/ViewArcCore` 以及固定版本的远程二进制包 `MPVKit 1.0.0`。首次解析依赖需访问 GitHub 发布资产，SwiftPM 会按锁文件核验校验和。

### 本地生成无签名 IPA

在 macOS 上克隆仓库后，于根目录执行：

```bash
bash scripts/package-unsigned-ipa.sh
```

脚本会编译设备版 Release，校验包内架构（`arm64`）、最低系统版本、着色器与隐私清单，并在 `build/` 下产出 `ViewArc-<版本>-b<构建号>-<提交哈希>-unsigned.ipa`，由用户自行签名并安装。

### 通过 GitHub Actions 构建

仓库提供手动触发的工作流 [`.github/workflows/macos.yml`](.github/workflows/macos.yml)（**Xcode unsigned build and tests**）：

1. 在 GitHub 仓库的 **Actions** 页面选择该工作流并点击 **Run workflow**。
2. 默认构建无签名设备版 IPA 并上传为 `ViewArc-unsigned` 产物；勾选 `run_tests` 可同时运行 Linux SwiftPM 测试与 macOS 模拟器测试。

### 运行本地测试与静态门禁

```bash
# 运行独立于 iOS SDK 的核心协议与数学属性测试（支持 macOS / Linux）
swift test --package-path Packages/ViewArcCore

# 在 macOS 上同时运行 SwiftPM 测试、iOS 模拟器测试与设备版编译
bash scripts/check-macos.sh

# 运行仓库静态审计门禁（跨平台，需 Python 3）
python3 scripts/static-audit.py
```

详细构建选项与模拟器环境变量见 [构建说明](docs/BUILD.md)。

## 工程结构

| 路径 | 职责 |
| --- | --- |
| `ViewArc/App` | App 入口、路由与状态协调、登录、设置、播放器界面、实时抽屉与 AI 翻译配置 |
| `ViewArc/Library` | 首页、媒体库目录、影片与剧集详情、分段连播、全局搜索、演员与收藏 |
| `ViewArc/Design` | 主题色板、响应式布局、Liquid Glass 封装、通用组件、骨架屏与缩略图缓存 |
| `ViewArc/Playback` | AVPlayer、NativeVR（FFmpeg + VideoToolbox + Direct Metal）、libmpv、本地流转发、AI 实时翻译与配音、字幕与诊断 |
| `ViewArc/VR` | 全景投影映射、Direct Metal 渲染器、单源陀螺仪姿态、手势与单片偏好 |
| `ViewArc/Security` | 本机 Keychain 账号与密钥存取 |
| `Packages/ViewArcCore` | 独立 SwiftPM 包：Jellyfin 协议与模型、播放协议解析、AI 翻译核心与 VR 投影参考 |
| `Tests/ViewArcTests` | 依赖 iOS SDK 的回归与播放器单元测试 |
| `scripts` | 静态门禁（`static-audit.py`）、macOS 测试与无签名 IPA 打包脚本 |
| `docs` | 构建、实现边界、Jellyfin 协议约定、技术调研、真机验收清单与第三方组件记录 |

## 文档索引

- [构建与无签名 IPA 打包](docs/BUILD.md)
- [当前实现与验证边界](docs/STATUS.md)
- [Jellyfin 接口与播放协商](docs/JELLYFIN.md)
- [技术调研与架构选型](docs/TECHNICAL-RESEARCH.md)
- [人工真机验收清单](docs/DEVICE-ACCEPTANCE.md)
- [第三方组件与许可证记录](docs/THIRD-PARTY.md)

## 第三方依赖与许可说明

- ViewArc 自有源码采用 [MIT License](LICENSE) 开源。
- 本项目通过 SwiftPM 链接固定版本 [`MPVKit` 1.0.0](https://github.com/mpvkit/MPVKit/releases/tag/1.0.0)（根许可证 LGPL-3.0，所选产品为 `MPVKit`，不含 GPL 产品）。具体提交哈希、校验和与分发合规要求见 [第三方组件与许可证记录](docs/THIRD-PARTY.md)。
