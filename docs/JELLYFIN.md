# Jellyfin 接口与播放协商

实现位于 [ViewArcCore](../Packages/ViewArcCore)，系统 Keychain 接入位于 [AccountVault](../ViewArc/Security/AccountVault.swift)。客户端测例使用生成数据和本地 URLProtocol 响应。实际服务器的结果由[人工真机验收](DEVICE-ACCEPTANCE.md)记录。

## 登录与地址

支持 HTTPS、自定义端口和反向代理路径。粘贴 Jellyfin Web 登录页地址时会清掉 `/web/index.html` 和页面参数。省略协议时，局域网地址和端口 8096 默认使用 HTTP，其余默认使用 HTTPS。`Config/Info.plist` 启用 `NSAllowsLocalNetworking = true`（不开启 `NSAllowsArbitraryLoads`），仅局域网明文 HTTP 可经用户确认后连接，公网地址须使用 HTTPS。访问 HTTP 需要在发送凭据前确认。iOS 按系统策略验证 TLS 和允许的请求。密码通过 POST JSON 交给服务器，Quick Connect 轮询按协议发送短期 secret。两个请求拒绝重定向。普通 GET 和 HEAD 允许原协议、原主机、原端口及原反向代理前缀内的重定向。 [用户端点](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Api/Controllers/UserController.cs)、[Quick Connect](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Api/Controllers/QuickConnectController.cs)

Token 放入设备专用 Keychain 项，API 请求为新旧服务器提供 `Authorization` 和 `X-Emby-Authorization` 两种请求头。账号移除会删除本机凭据。Jellyfin 在权限不足时也会返回 401，应用此时会向同一服务器请求当前用户身份。身份仍有效就提示权限不足，身份失效才重新登录。 [授权头解析](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Server.Implementations/Security/AuthorizationContext.cs)、[目录可见性](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Api/Controllers/ItemsController.cs)

## 分页与媒体源

首页从 UserViews 读取用户可见媒体库。进入目录后按父 ID 请求直属子项，搜索才递归到子目录。App 以条目 ID 去重，页偏移按服务器返回的原始条数累加。缺 ID 的条目单独计数。目录采用服务器排序；搜索保留服务器返回顺序。Jellyfin 12.4 的搜索服务会在分页前限制候选条目，ViewArc 单页请求 200 条时，该搜索分支最多返回 600 个候选。匹配很多时可以改用更具体的关键词。Xcode 构建之外还需要用真实混合媒体库核对支撑范围。 [12.4 条目端点](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Api/Controllers/ItemsController.cs)、[10.11.11 条目端点](https://github.com/jellyfin/jellyfin/blob/1fbd8739292cce610231be93daf43368733edf63/Jellyfin.Api/Controllers/ItemsController.cs)

普通目录单页最多 200 条，JSON 上限为 8 MiB。目录可按用户状态、分辨率、类型、流派、标签、年份等条件筛选。收藏和已看状态使用 Jellyfin 返回的用户数据。Jellyfin 10.11 将带 ID 的流派和年份、标签、分级分别放在 `Items/Filters2` 和 `Items/Filters`。 [筛选端点](https://github.com/jellyfin/jellyfin/blob/v10.11.8/Jellyfin.Api/Controllers/FilterController.cs)、[观看状态](https://github.com/jellyfin/jellyfin/blob/v10.11.8/Jellyfin.Api/Controllers/PlaystateController.cs)

客户端同时最多下载 8 张图，封面上限为 3 MiB，背景和进度预览图上限为 5 MiB。图片按显示尺寸下采样，内存按设备容量限制图片大小和数量，磁盘按账号隔离并按最近使用时间淘汰。磁盘默认上限为 256 MiB 和 8,192 张图。

## 播放路径

- 详情优先使用条目附带的片源和轨道。服务端省略这些选项时，用户可以点「读取片源选项」。打开详情本身不调用 PlaybackInfo，点击播放和重试时才协商播放会话。
- 向 PlaybackInfo 提交 AVFoundation 和 libmpv 可直放的媒体配置、媒体源及所选音轨和字幕。支持声明 MP4、MKV、WebM、TS 等常见容器及 H.264、HEVC、VP9、AV1 视频。能否直放取决于服务器协商结果、实际媒体内容和设备解码。
- Direct Play 走 Jellyfin 的文件流端点，附带真实媒体源和 PlaySessionId。重新协商时允许关闭 Direct Play，取得服务器生成的 HLS 路由。部分 Jellyfin 版本在选择 Direct Play 后会省略 HLS URL。
- 直放主视频默认跟随已配置 Jellyfin 服务器返回的外部 HTTPS 443 跳转。可在设置中按服务器关闭。中继使用独立的匿名会话，保留 Range 和原地址的签名，由首跳限定后继外部主机。登录、API、字幕和 HLS 继续执行同源限制。
- 转封装走服务器提供的 HLS 路由，显式要求复制音视频。文字字幕可使用 Jellyfin 协商的 HLS 字幕或由 App 读取同源的外挂字幕。需要烧录图形字幕或无法验证字幕传输方式时，由用户明确选择兼容播放。 [字幕端点](https://github.com/jellyfin/jellyfin/blob/v10.11.8/Jellyfin.Api/Controllers/SubtitleController.cs)
- 兼容播放在获得许可后查验当前账号权限，向服务器重新协商 H.264／AAC，并在请求和实际流地址禁止自动音视频复制。按总码率 20 Mbps、最高 3840 × 2160 和 30 帧／秒协商。请求保留服务端给出的更低上限，视频目标上限为 19.5 Mbps，并给音轨留出余量。宽高用上限表达，由服务器按比例缩放。仍需用服务器 Dashboard 和 FFmpeg 日志核对最终编码、位深、参数和负载。 [Jellyfin HLS 参数](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Api/Controllers/DynamicHlsController.cs)、[Jellyfin 协商限制](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/MediaBrowser.Model/Dlna/StreamBuilder.cs)
- 应用从 URL 清理认证参数，由本地播放器转发层为同一原点及路径添加请求头。播放开始、进度和结束走 Sessions/Playing 系列端点，可带实际选中的轨道索引。无法可靠匹配系统轨道时可省略相应字段。
- 主视频或 HLS 收到 HTTP 429 时结束本次播放尝试。播放诊断可从错误页面分享，包含构建号、失败阶段、HTTP 状态及系统错误码。诊断只记录固定分类和数字，保留的签名地址与凭据仅用于请求。

服务端当前实现和参考客户端用于核对行为。 [文件流](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Api/Controllers/VideosController.cs)、[播放信息](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Api/Helpers/MediaInfoHelper.cs)、[会话报告](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Api/Controllers/PlaystateController.cs)、[Swiftfin 播放配置](https://github.com/jellyfin/Swiftfin/blob/e1f78c656c0284f11a7d35a14bd8bbf3072cd718/Shared/Objects/MediaPlayerManager/MediaPlayerItem/MediaPlayerItemResolver.swift)

官方 Swift SDK 3.3.0 实际依赖 Get 及 NIOTransportServices。它提供生成的 API 模型及 URLSession 委托接入口，还附带用于重新生成 API 的独立 SwiftPM 插件。当前端点范围较小，应用用系统 URLSession 统一限制重定向和流式响应大小。SDK 可随接口范围扩大重新评估。 [SDK 包配置](https://github.com/jellyfin/jellyfin-sdk-swift/blob/8ce10a167ad0b4145b2bc005acf8bebcfe6ebe46/Package.swift)、[SDK 客户端](https://github.com/jellyfin/jellyfin-sdk-swift/blob/8ce10a167ad0b4145b2bc005acf8bebcfe6ebe46/Sources/JellyfinClient.swift)
