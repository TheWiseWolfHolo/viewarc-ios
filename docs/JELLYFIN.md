# Jellyfin 接口与播放协商

实现位于 [ViewArcCore](../Packages/ViewArcCore)，系统 Keychain 接入位于 [AccountVault](../ViewArc/Security/AccountVault.swift)。客户端测例使用生成数据和本地 URLProtocol 响应。实际服务器的结果由[人工真机验收](DEVICE-ACCEPTANCE.md)记录。

## 登录与地址

支持 HTTPS、自定义端口和反向代理路径。省略协议时使用 HTTPS。iOS 按系统策略验证 TLS，并决定纯 HTTP 地址是否可用。登录先读取公开系统信息，密码通过 POST JSON 交给服务器。Quick Connect 的轮询按协议发送短期 secret，拒绝转发此请求。密码交换请求也拒绝重定向。普通 GET 和 HEAD 允许原协议、原主机、原端口及原反向代理前缀内的重定向。 [用户端点](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Api/Controllers/UserController.cs)、[Quick Connect](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Api/Controllers/QuickConnectController.cs)

Token 使用 X-Emby-Authorization 请求头，放入设备专用 Keychain 项。账号移除会删除本机凭据。Jellyfin 的目录请求会在账号无权访问特定目录时返回 401，应用此时会另外向同一服务器请求当前用户身份。身份仍有效就提示权限不足，身份失效才重新登录。 [授权头解析](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Server.Implementations/Security/AuthorizationContext.cs)、[目录可见性](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Api/Controllers/ItemsController.cs)

## 分页与媒体源

首页从 UserViews 读取用户可见媒体库。进入目录后按父 ID 请求直属子项，搜索才递归到子目录。普通目录列表请求保留服务器返回的媒体类型。App 以条目 ID 去重，名称只用于展示和排序。页偏移按服务器返回的原始条数累加。缺 ID 的条目单独计数。两项内容连排序名称及创建日期都相同、翻页期间服务器库发生变化时，以服务器实际返回顺序为准。Xcode 构建之外还需要用真实混合媒体库核对支撑范围。 [12.4 条目端点](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Api/Controllers/ItemsController.cs)、[10.11.11 条目端点](https://github.com/jellyfin/jellyfin/blob/1fbd8739292cce610231be93daf43368733edf63/Jellyfin.Api/Controllers/ItemsController.cs)

缩略图每次响应上限是 3 MiB，客户端最多并行下载 4 张，解码后由界面按显示尺寸下采样并在内存缓存。普通目录单页最多 200 条，JSON 上限为 8 MiB。超限请求会提前报告错误。遇到错误时在当前视图重试，已加载的整页数据可以继续浏览。

## 播放路径

- 向 PlaybackInfo 提交 AVFoundation 的设备配置、媒体源及所选音轨和字幕。当前配置优先协商 H.264 或 HEVC 的 MP4、M4V 和 MOV。在其他容器和编码组合上优先评估可无损转封装的路线。
- Direct Play 走 Jellyfin 的文件流端点，附带真实媒体源和 PlaySessionId。重新协商时允许关闭 Direct Play，取得服务器生成的 HLS 路由。部分 Jellyfin 版本在选择 Direct Play 后会省略 HLS URL。
- 转封装走服务器提供的 HLS 路由，要求视频与音频都可复制，并限制不兼容的字幕处理。Copy 路由会显式请求两个流复制。仍需用服务器 Dashboard 和 FFmpeg 日志核对实际参数。需要重编码的路线等待用户许可。
- 应用从 URL 清理认证参数，由本地播放器转发层为同一原点及路径添加请求头。播放开始、进度和结束走 Sessions/Playing 系列端点，同步当前位置和媒体源。

服务端当前实现和参考客户端用于核对行为。 [文件流](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Api/Controllers/VideosController.cs)、[播放信息](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Api/Helpers/MediaInfoHelper.cs)、[会话报告](https://github.com/jellyfin/jellyfin/blob/83d0d0e7f76e23e2e085c8ff67d28b772d35967d/Jellyfin.Api/Controllers/PlaystateController.cs)、[Swiftfin 播放配置](https://github.com/jellyfin/Swiftfin/blob/e1f78c656c0284f11a7d35a14bd8bbf3072cd718/Shared/Objects/MediaPlayerManager/MediaPlayerItem/MediaPlayerItemResolver.swift)

官方 Swift SDK 3.3.0 实际依赖 Get 及 NIOTransportServices。它提供生成的 API 模型及 URLSession 委托接入口，还附带用于重新生成 API 的独立 SwiftPM 插件。当前端点范围较小，应用用系统 URLSession 统一限制重定向和流式响应大小。SDK 可随接口范围扩大重新评估。 [SDK 包配置](https://github.com/jellyfin/jellyfin-sdk-swift/blob/8ce10a167ad0b4145b2bc005acf8bebcfe6ebe46/Package.swift)、[SDK 客户端](https://github.com/jellyfin/jellyfin-sdk-swift/blob/8ce10a167ad0b4145b2bc005acf8bebcfe6ebe46/Sources/JellyfinClient.swift)
