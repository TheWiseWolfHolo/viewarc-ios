# 构建与无签名 IPA 打包

最低工具链为 Xcode 26.0、Swift 6.2 和 iOS 26.0 SDK。Xcode 26.0 需要 macOS 15.6 或更新版本，较新的 Xcode 可能需要更新的 macOS。App 的部署目标为 iOS 和 iPadOS 18.0。SwiftPM 包采用 Swift 6，App 与宿主测试采用 Swift 5 语言模式并开启 `targeted` 并发检查。 [Apple Xcode 系统要求](https://developer.apple.com/xcode/system-requirements)

仓库包含完整的 `ViewArc.xcodeproj`、`ViewArc` 共享方案和资源。本地 SwiftPM 产品包含 Jellyfin 接口和模型、播放协议处理和全景投影三个模块。外部 SwiftPM 依赖为 MPVKit 1.0.0。首次构建需要访问 GitHub 和该版本的发布资产，SwiftPM 根据上游清单验证 XCFramework 校验和。 [依赖与校验和](THIRD-PARTY.md)

## 交付无签名 IPA

在指定源码提交的仓库根目录执行以下命令。脚本解析锁定的 MPVKit 版本，用设备版 Release 编译 `ViewArc.app`，并生成 `build/ViewArc-<版本>-b<构建号>-<短提交哈希>-unsigned.ipa`。脚本核对包内提交号、最低系统、设备族、arm64 架构及渲染资源，最后打印产物路径。用户自行签名、安装和验收。

```bash
bash scripts/package-unsigned-ipa.sh
```

交付 IPA 时附上实际提交哈希和包内 `CFBundleVersion`。设备编译、签名、安装和人工验收分别记录。

## 用户按需运行自动测试

准备好 Xcode 和已安装的 iOS 模拟器后，可在仓库根目录运行以下命令。脚本先运行 SwiftPM 测试和 iPhone 模拟器宿主测试，再编译无签名设备版 Release。使用 `--both-families` 可增加 iPad 模拟器，使用 `VIEWARC_TEST_DESTINATION` 可指定一台模拟器并覆盖默认选择。

```bash
xcodebuild -version
xcrun swift --version
xcodebuild -showsdks
bash scripts/check-macos.sh

# 在已安装的最新 iOS 18.x runtime 中覆盖 iPhone 和 iPad。
VIEWARC_SIMULATOR_RUNTIME=18 bash scripts/check-macos.sh --both-families

# 指定一台已安装的模拟器。
VIEWARC_TEST_DESTINATION='platform=iOS Simulator,id=<UDID>' bash scripts/check-macos.sh
```

`VIEWARC_SIMULATOR_RUNTIME` 可填系统主版本或更具体的版本，例如 `18` 或 `26.5`。可用 `xcrun simctl list runtimes` 和 `xcrun simctl list devices available` 查看当前安装的版本与设备。需要补齐 runtime 时，在 Xcode Settings 的 Components 中下载。 [Apple 模拟器组件安装](https://developer.apple.com/documentation/xcode/downloading-and-installing-additional-xcode-components)

SwiftPM 三个模块的测试可在 macOS 或 Linux 的 Swift 6 工具链中独立运行。宿主测试需要 Xcode。

```bash
swift test --package-path Packages/ViewArcCore
```

两个脚本共用 `build/SourcePackages` 的 SwiftPM 缓存和 `build/DerivedData` 的编译产物。设备版位于 `build/DerivedData/Build/Products/Release-iphoneos/ViewArc.app`，宿主测试结果位于 `build/ViewArc-*.xcresult`。

## GitHub Actions 的 macOS 工作流

`.github/workflows/macos.yml`（**Xcode unsigned build and tests**）在推送到 `main` 时自动运行，只改 Markdown、`docs/` 或 `LICENSE` 的提交除外。它跑 Linux 上的静态检查与 SwiftPM 测试，在 macOS 上打无签名 IPA（产物名 `ViewArc-unsigned`），再跑模拟器测试和设备版编译。手动运行时有两个开关：

| 开关 | 作用 |
| --- | --- |
| `release` | 仅限 `main`。测试和打包都通过后，创建 GitHub Release 并附上 IPA 与 `latest.json` |
| `screenshots` | 在 iPhone 与 iPad 模拟器上渲染界面截图，产物名 `ViewArc-screenshots` |

工作流默认只读仓库权限，只有发布任务申请 `contents: write`。它不使用任何签名证书或密钥。 [GitHub runner 镜像清单](https://github.com/actions/runner-images/blob/bfa56466d87e05f31ccc335204f25655d2626395/images/macos/macos-26-arm64-Readme.md#installed-simulators)

## 发布新版本

1. 改 `Config/App.xcconfig` 里的 `MARKETING_VERSION` 和 `CURRENT_PROJECT_VERSION`，构建号只增不减。
2. 在 `CHANGELOG.md` 顶部加一节，标题必须是 `## 版本号（构建号）`，括号用全角。
3. 提交并推送到 `main`，确认工作流通过。
4. 手动运行工作流并勾选 `release`。

```bash
gh workflow run macos.yml --ref main -f release=true
```

Release 的标签是 `v<版本号>-b<构建号>`。应用内的检查更新读取最新 Release 附带的 `latest.json`（标签、说明、IPA 地址、大小和 SHA-256，由发布任务生成），按版本号和构建号比较后下载并校验。手工建的 Release 没有这个文件，应用看不到它。

## 界面截图

`scripts/screenshots-macos.sh` 启动 `scripts/demo-server.py`（只监听回环地址的假 Jellyfin 服务器，片目和封面都是虚构的），再运行 `Tests/ViewArcTests/ScreenshotTests.swift`，把页面渲染到 `build/screenshots`。平时跑测试时这个用例会跳过。

```bash
bash scripts/screenshots-macos.sh
```

截图不含系统状态栏，视频画面本身可能是黑的，用来看布局和文字。
