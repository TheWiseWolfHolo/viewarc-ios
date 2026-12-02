# 构建、签名和 IPA 导出

构建主机使用能运行 Xcode 26 的 macOS。最低工具链为 Xcode 26.0、Swift 6.2、iOS 26.0 SDK。App 的部署目标为 iOS / iPadOS 18.0。核心包使用 Swift 6 语言模式，App 与宿主测试使用 Swift 5 语言模式并开启 `targeted` 并发检查。

仓库包含完整的 `.xcodeproj`、共享方案、资源与本地 SwiftPM 包。Xcode 直接以仓库内的 `Packages/ViewArcCore` 作为依赖，无远程 SwiftPM 依赖需要锁定。无需安装 XcodeGen、CocoaPods 或 Homebrew 包。

## 无签名构建与测试

在仓库根目录、选定 Xcode 后执行：

```bash
xcodebuild -version
xcrun swift --version
xcodebuild -showsdks
bash scripts/check-macos.sh
```

脚本解析本地包、跑 Swift 包测试、选择已安装的最新 iPhone 模拟器运行 App 测试，再编译无签名 Release 真机产物。可切换到 iPad 或指定系统，例如 `VIEWARC_TEST_DESTINATION='platform=iOS Simulator,id=<UDID>' bash scripts/check-macos.sh`。使用 `xcrun simctl list devices available` 查看本机 UDID。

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

脚本写入 `build/DerivedData/Build/Products/Release-iphoneos/ViewArc.app` 和 `build/ViewArc-*.xcresult`。无签名 `.app` 可用于检查设备架构、资源和链接结果，真机安装需要下述签名步骤。

## 签名、归档与导出

在有权使用证书和描述文件的环境执行。签名材料由构建机钥匙串和 Xcode 管理。设备调试、已登记设备分发和 App Store Connect 分别需要对应证书和 Provisioning Profile。先确认团队拥有 `app.viewarc.ios`，如需使用自己的 Bundle ID，在 Xcode 或签名命令中指定，App ID 和 profile 必须匹配。个人开发或已登记设备分发还要确认测试设备的 UDID 已包含在 profile 中。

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

`.github/workflows/macos.yml` 使用 `macos-26`，在 Actions 页手动启动 **Xcode unsigned build and tests**。工作流仅需读取源码权限，不传入 Jellyfin 账号或 Apple 凭据。开发者可在自己的 Mac 上执行同一脚本。交接时记录提交哈希、Xcode/SDK 版本、模拟器类型、测试结果和无签名编译结果；签名、安装与人工验收分别填写。
