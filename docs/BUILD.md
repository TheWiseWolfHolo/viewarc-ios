# 构建与无签名 IPA 打包

构建主机使用支持所选 Xcode 的 macOS。最低工具链为 Xcode 26.0、Swift 6.2、iOS 26.0 SDK，对应 macOS 15.6 起。较新的 Xcode 可能需要更新的 macOS。App 的部署目标为 iOS / iPadOS 18.0。核心包使用 Swift 6 语言模式，App 与宿主测试使用 Swift 5 语言模式并开启 `targeted` 并发检查。 [Apple Xcode 系统要求](https://developer.apple.com/xcode/system-requirements)

仓库包含完整的 `.xcodeproj`、共享方案、资源与本地 SwiftPM 包。应用链接本地 `Packages/ViewArcCore` 和 `MPVKit` 1.0.0。Xcode 首次解析时需要访问 GitHub 仓库及该版本的发布资产。共享 `Package.resolved` 固定源码提交，SwiftPM 按上游清单的校验和验证下载的 XCFramework。首次解析可以更新锁文件格式，须保留原有版本和提交。无需安装 XcodeGen、CocoaPods 或 Homebrew 包。 [依赖与校验和](THIRD-PARTY.md)

## 交付无签名 IPA

打包交接只需编译设备版 Release，并把 `ViewArc.app` 放入 IPA 的 `Payload` 目录。用户自行签名、安装和验收。选定 Xcode 后，在仓库根目录执行：

```bash
xcodebuild -project ViewArc.xcodeproj -scheme ViewArc -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "$PWD/build/DerivedData" \
  CODE_SIGNING_ALLOWED=NO build
```

构建成功后，将 `.app` 打包成 `build/ViewArc-unsigned.ipa`：

```bash
stage="$(mktemp -d "${TMPDIR:-/tmp}/viewarc-ipa.XXXXXXXX")" &&
  mkdir "$stage/Payload" &&
  ditto "$PWD/build/DerivedData/Build/Products/Release-iphoneos/ViewArc.app" "$stage/Payload/ViewArc.app" &&
  ditto -c -k --keepParent "$stage/Payload" "$PWD/build/ViewArc-unsigned.ipa"
```

交付 IPA 时附上实际提交哈希与包内 `CFBundleVersion`。测试由用户另外安排。

## 按需运行无签名构建与自动测试

此节用于单独安排的构建与测试。选定 Xcode 后，在仓库根目录运行脚本：

```bash
xcodebuild -version
xcrun swift --version
xcodebuild -showsdks
bash scripts/check-macos.sh
```

脚本先解析 SwiftPM 包，再运行核心包测试及 iPhone、iPad 模拟器上的 App 宿主测试，最后编译无签名 Release 真机产物。若其中一台模拟器测试失败，脚本仍会尝试另一台和真机构建。

```bash
xcrun simctl list runtimes
xcrun simctl list devices available
xcodebuild -project ViewArc.xcodeproj -scheme ViewArc -showdestinations

# 在已安装的最新 18.x runtime 中覆盖 iPhone 和 iPad。
VIEWARC_SIMULATOR_RUNTIME=18 bash scripts/check-macos.sh

# 仅测试一台选定的模拟器，方便复现错误或指定 iPad 机型。
VIEWARC_TEST_DESTINATION='platform=iOS Simulator,id=<UDID>' bash scripts/check-macos.sh
```

`VIEWARC_SIMULATOR_RUNTIME` 可填系统主版本或更具体的版本，例如 `18.0` 或 `26.5`。`VIEWARC_TEST_DESTINATION` 优先。构建脚本使用已安装的 runtime。需要补齐 18.x 时，可从 Xcode Settings 的 Components 下载，或按 Apple 说明通过 `xcodebuild -downloadPlatform iOS -exportPath "$PWD/build" -buildVersion 18.0` 下载并使用 `-importPlatform` 安装。运行前确认 Xcode 已列出对应的 iPhone 与 iPad。 [Apple 模拟器组件安装](https://developer.apple.com/documentation/xcode/downloading-and-installing-additional-xcode-components)

可以单独执行以下步骤，从第一条报错开始排查：

```bash
xcodebuild -project ViewArc.xcodeproj -scheme ViewArc -list
xcodebuild -project ViewArc.xcodeproj -scheme ViewArc -resolvePackageDependencies
xcrun swift test --package-path Packages/ViewArcCore
xcodebuild -project ViewArc.xcodeproj -scheme ViewArc -configuration Debug \
  -destination 'platform=iOS Simulator,id=<UDID>' CODE_SIGNING_ALLOWED=NO test
xcodebuild -project ViewArc.xcodeproj -scheme ViewArc -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO build
```

脚本写入 `build/DerivedData/Build/Products/Release-iphoneos/ViewArc.app`，以及分别标记 `iPhone`、`iPad` 或 `explicit` 的 `build/ViewArc-*.xcresult`。可读取构建产物的 `Info.plist` 核对设备族 `UIDeviceFamily` 包含 `1` 和 `2`，`MinimumOSVersion` 为 `18.0`。

## 私有仓库的 macOS 工作流

源码、构建记录和无签名产物在私有仓库和获准的构建环境内交接。 [第三方组件与许可证](THIRD-PARTY.md)

`.github/workflows/macos.yml` 使用 `macos-26`。需要单独运行自动测试时，可在 Actions 页手动启动 **Xcode unsigned build and tests**。它运行上述脚本，使用 runner 自带的 iPhone 与 iPad 模拟器和只读仓库权限。 [GitHub runner 镜像清单](https://github.com/actions/runner-images/blob/bfa56466d87e05f31ccc335204f25655d2626395/images/macos/macos-26-arm64-Readme.md#installed-simulators)
