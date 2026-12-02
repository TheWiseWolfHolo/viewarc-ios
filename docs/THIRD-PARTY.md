# 第三方组件与许可证记录

查看日期为 2026-12-03。应用使用 Apple SDK 随系统提供的框架和 SF Symbols。`ViewArcCore` 是同仓库 Swift 包。App 通过 SwiftPM 引入一个远程运行时包，其他调研仓库仅作接口、技术与交互参考。GitHub Actions 的构建工具版本以工作流中的 `uses` 引用为准。

## 已引入依赖

`MPVKit` 1.0.0，提交 `288527dffbc6d3e63cce147fc7b520c64a791603`，上游根许可证为 LGPL-3.0。App 链接 SwiftPM 产品 `MPVKit` 并通过 `Libmpv` 调用播放器。共享 [依赖锁](../ViewArc.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved) 固定版本与提交。上游清单和发布记录为 `Libmpv.xcframework.zip` 给出相同的 SHA-256，`c381ceb4c1504efac12da95293e56585bbeb691634aa64e3a729f517169933ba`。其他二进制由同一清单指定来源和校验和。 [固定版本清单](https://github.com/mpvkit/MPVKit/blob/288527dffbc6d3e63cce147fc7b520c64a791603/Package.swift)、[上游发布](https://github.com/mpvkit/MPVKit/releases/tag/1.0.0)、[许可证](https://github.com/mpvkit/MPVKit/blob/288527dffbc6d3e63cce147fc7b520c64a791603/LICENSE)

对外分发前，核对实际链接的二进制、每项传递依赖和构建配置，并准备对应的源码、通知及 LGPL 所需的重新链接或替换方式。上游构建脚本和包清单是核对入口，许可结果须对应实际导出的 IPA。 [上游构建脚本](https://github.com/mpvkit/MPVKit/tree/288527dffbc6d3e63cce147fc7b520c64a791603/Sources/BuildScripts)

## 调研参考

| 上游 | 核对版本与许可证 | 将来引入时应履行的事项 |
| --- | --- | --- |
| Fisheye | [`71e8e93`，MIT](https://github.com/hanton/Fisheye/blob/71e8e9394a0af3b340ed8e0a59fa2d5a2852a9b8/LICENSE) | 复制源码或实质性片段时随分发保留版权及完整许可文本。 |
| Swiftfin | [`f73445d`，MPL-2.0](https://github.com/jellyfin/Swiftfin/blob/f73445de9be2e9d1918bab81b141d20448f43241/LICENSE.md) | 若分发包含上游受覆盖文件的可执行文件，依 MPL 条款提供那些受覆盖文件及其修改的源码，并保留通知。 |
| Jellyfin Swift SDK | [`ed63079`，MPL-2.0](https://github.com/jellyfin/jellyfin-sdk-swift/blob/ed63079fb1826129fd309f76cbbc0e29b9a736e2/LICENSE.md) | 适用 MPL 的文件须保留通知并依条款提供源码。依赖树和命令生成插件须各自核对许可、来源与锁定版本。 |
| Immuch360 | [`0a7cd28`，AGPL-3.0](https://github.com/freeKC/Immuch360/blob/0a7cd288a00949748e350c766b99cf65f106033d/LICENSE) | 若分发受覆盖作品或提供基于修改版的网络交互，按相关条款提供对应源码。第三方资产另查文件级授权。 |
| MPVKit | [`d919424`，根许可证 LGPL-3.0](https://github.com/mpvkit/MPVKit/blob/d9194243bdc68b87d8989376ab52aee7da6c8e0b/LICENSE)，[清单含 GPL 产品](https://github.com/mpvkit/MPVKit/blob/d9194243bdc68b87d8989376ab52aee7da6c8e0b/Package.swift) | 先核对实际选中的产品、二进制构建配置与传递依赖。LGPL 产品也要评估 iOS 分发时对应源码、通知与用户可替换或重新链接的要求。 |
| Google Cardboard | [`8bd424d`，核心 Apache-2.0，Unity 插件头文件另行许可](https://github.com/googlevr/cardboard/blob/8bd424da7f1e399255a1b6e7c02be8e281ecc974/LICENSE) | 光学与姿态组件按文件核对许可，分发时保留版权、许可和适用通知，注明修改。Unity 头文件、例程素材与其他依赖单独核对授权。 |
| LinPlayer | [`2bd406d`，根目录未找到明确许可](https://github.com/Devtll/LinPlayer/tree/2bd406dc01d72d0879797de52c4b6c3ddee86bc0)，[所附 KSPlayer GPLv3 文本](https://github.com/Devtll/LinPlayer/blob/2bd406dc01d72d0879797de52c4b6c3ddee86bc0/Vendor/KSPlayer/LICENSE) | 获取 LinPlayer 作者许可后才可纳入其源文件或资源。复用所附 KSPlayer 另行核对版权、上游版本及分发义务。 |
| Streamyfin | [`1207d79`，MPL-2.0](https://github.com/streamyfin/streamyfin/blob/1207d7938c6ba8fa4079cf162c2c204e1cb2468b/LICENSE.txt) | 若分发包含其受覆盖文件的可执行文件，按 MPL 处理这些文件和修改。原生模块的 MPVKit 及传递依赖按实际产物另审。 |

新增第三方制品时，在此记录发布版、源码提交、校验和、实际导入文件或产物、随分发附带的通知，以及许可证合规方式。对二进制播放器还应核对平台切片、开关、传递依赖和可从源码重建的方式。仓库访问范围与二进制分发方式应一并列入依法需提供源码的评估。
