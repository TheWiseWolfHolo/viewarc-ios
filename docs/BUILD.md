# 构建、签名和 IPA 导出

构建主机使用支持所选 Xcode 的 macOS。最低工具链为 Xcode 26.0、Swift 6.2、iOS 26.0 SDK，对应 macOS 15.6 起。较新的 Xcode 可能需要更新的 macOS。App 的部署目标为 iOS / iPadOS 18.0。核心包使用 Swift 6 语言模式，App 与宿主测试使用 Swift 5 语言模式并开启 `targeted` 并发检查。 [Apple Xcode 系统要求](https://developer.apple.com/xcode/system-requirements)

仓库包含完整的 `.xcodeproj`、共享方案、资源与本地 SwiftPM 包。应用链接本地 `Packages/ViewArcCore` 和 `MPVKit` 1.0.0。Xcode 首次解析时需要访问 GitHub 仓库及该版本的发布资产。共享 `Package.resolved` 固定源码提交，SwiftPM 按上游清单的校验和验证下载的 XCFramework。首次解析可以更新锁文件格式，须保留原有版本和提交。无需安装 XcodeGen、CocoaPods 或 Homebrew 包。 [依赖与校验和](THIRD-PARTY.md)

## 无签名构建与测试

在仓库根目录、选定 Xcode 后执行：

```bash
xcodebuild -version
xcrun swift --version
xcodebuild -showsdks
bash scripts/check-macos.sh
```

脚本先解析 SwiftPM 包，核对解析前后的 MPVKit 提交。随后运行核心包测试，在同时具备 iPhone 和 iPad 的最新已安装 iOS 18+ runtime 中各运行一次 App 宿主测试，最后编译无签名 Release 真机产物并检查 App 的 arm64 架构。若其中一台模拟器测试失败，脚本仍会尝试另一台和真机构建。宿主测试、应用架构、签名和播放体验分别记录。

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
  -disableAutomaticPackageResolution \
  -destination 'platform=iOS Simulator,id=<UDID>' CODE_SIGNING_ALLOWED=NO test
xcodebuild -project ViewArc.xcodeproj -scheme ViewArc -configuration Release \
  -disableAutomaticPackageResolution \
  -destination 'generic/platform=iOS' -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO build
```

脚本写入 `build/DerivedData/Build/Products/Release-iphoneos/ViewArc.app`，以及分别标记 `iPhone`、`iPad` 或 `explicit` 的 `build/ViewArc-*.xcresult`。无签名 `.app` 可用于检查设备架构、资源和链接结果，真机安装需要下述签名步骤。可读取构建产物的 `Info.plist` 核对设备族 `UIDeviceFamily` 包含 `1` 和 `2`，`MinimumOSVersion` 为 `18.0`。若链接的是静态库，`otool -L` 只列动态依赖，`Libmpv` 的链接结果以 App 的编译与宿主测试为准。

## 签名、归档与导出

在有权使用证书和描述文件的环境执行。签名材料由构建机钥匙串和 Xcode 管理。设备调试、已登记设备分发和 App Store Connect 分别需要对应证书和 Provisioning Profile。先确认团队拥有 `app.viewarc.ios`，如需使用自己的 Bundle ID，在 Xcode 或签名命令中指定，App ID 和 profile 必须匹配。同一通用 IPA 可安装于 iPhone 和 iPad。个人开发或已登记设备分发要确认每台受测 iPhone 和 iPad 的 UDID 均已包含在 profile 中。

- 图形界面打开 `ViewArc.xcodeproj`，选择 ViewArc 的 Signing & Capabilities，确认团队、Bundle ID 和签名方式。目标选 Any iOS Device，执行 **Product > Archive**，再从 Organizer 选择对应分发方式并导出 IPA。
- 命令行可以通过团队和 Bundle ID 环境变量归档。命令行执行前，本机已导入证书与描述文件，或已在 Xcode 登录并配置自动签名。需要 Xcode 联网更新签名资产时，可在受信机器上的归档命令追加 `-allowProvisioningUpdates`。

```bash
: "${VIEWARC_TEAM:?Set the Apple Developer Team ID}"
: "${VIEWARC_BUNDLE_ID:=app.viewarc.ios}"
xcodebuild -project ViewArc.xcodeproj -scheme ViewArc -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$PWD/build/ViewArc.xcarchive" \
  CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM="$VIEWARC_TEAM" \
  PRODUCT_BUNDLE_IDENTIFIER="$VIEWARC_BUNDLE_ID" archive
xcodebuild -exportArchive -archivePath "$PWD/build/ViewArc.xcarchive" \
  -exportPath "$PWD/build/export" -exportOptionsPlist "$PWD/ExportOptions.local.plist"
```

`ExportOptions.local.plist` 可复用 Organizer 导出时生成的配置。也可根据本机 `xcodebuild -help` 配置 `method`、`teamID` 和 `signingStyle`。例如已登记设备分发使用 `release-testing`，通过开发签名调试使用 `debugging`，手动签名需补上 Bundle ID 对应的 `provisioningProfiles`。正式导出后核对 `build/export` 中的 IPA、归档签名及设备 profile，确认安装后再记录真机结果。

## 私有仓库的 macOS 工作流

构建 5 的源码、构建记录和签名测试产物在私有仓库和获准的签名环境内交接。交接时附固定依赖清单和实际导出记录。 [第三方组件与许可证](THIRD-PARTY.md)

`.github/workflows/macos.yml` 使用 `macos-26`，在 Actions 页手动启动 **Xcode unsigned build and tests**。它执行同一脚本，在 runner 自带的 runtime 中跑 iPhone 和 iPad，使用只读仓库权限。工作流无需 Jellyfin 账号和 Apple 凭据。runner 镜像清单截至 2026-12-02 列有 26.x iPhone 与 iPad 模拟器，18.x 的最低版本覆盖另用具备该 runtime 的 Mac 或签名真机验证。交接时记录提交哈希、实际 Xcode／Swift／SDK 版本、两台模拟器的机型与 runtime、各自测试结果和无签名编译结果。签名、安装与人工验收分别记录。 [GitHub runner 镜像清单](https://github.com/actions/runner-images/blob/bfa56466d87e05f31ccc335204f25655d2626395/images/macos/macos-26-arm64-Readme.md#installed-simulators)
