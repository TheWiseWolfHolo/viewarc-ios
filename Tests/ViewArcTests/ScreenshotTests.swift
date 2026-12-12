import AVFoundation
import SwiftUI
import UIKit
import ViewArcCore
import XCTest
@testable import ViewArc

/// 界面截图生成器，只在截图任务里运行。服务器端是 scripts/demo-server.py。
@MainActor
final class ScreenshotTests: XCTestCase {
    private static let server = "http://127.0.0.1:8096"
    private var output = URL(fileURLWithPath: "/")
    private var window: UIWindow?
    private var extra: UIWindow?
    private var prefix = ""

    func testCaptureScreens() async throws {
        guard let directory = ProcessInfo.processInfo.environment["VIEWARC_SCREENSHOT_DIR"] else {
            throw XCTSkip("只在截图任务里运行。")
        }
        output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        prefix = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        UserDefaults.standard.set(false, forKey: AppUpdater.automaticKey)

        let server = try ServerAddress(Self.server)
        let videos = try await writeSampleVideos()
        let fixture = try XCTUnwrap(ProcessInfo.processInfo.environment["VIEWARC_DEMO_VIDEO"])
        try Data(contentsOf: XCTUnwrap(videos.last)).write(to: URL(fileURLWithPath: fixture), options: .atomic)
        // 直接驱动测试宿主里正在运行的应用，页签和场景状态都按真实生命周期走。
        for _ in 0..<100 where ViewArcApp.debugModel == nil { try await pause(0.1) }
        let model = try XCTUnwrap(ViewArcApp.debugModel)
        for profile in model.profiles { model.forget(profile) }
        model.allowHTTP(to: server)
        let windows = try scene().windows
        window = try XCTUnwrap(windows.first(where: \.isKeyWindow))
        try await capture("01-login")

        let account = try await model.client.authenticate(server: server, username: "demo", password: "demo")
        try model.finishLogin(account)
        try await capture("02-home", settle: 6)
        // 与上一张对照，能分清海报只是加载得慢还是一直没出来。
        try await capture("02-home-later", settle: 8)

        // 第一次展示播放器从 Jellyfin 详情页进入，让全屏弹层和首轮布局走正式路径。
        let root = try XCTUnwrap(window?.rootViewController)
        model.open(.play(item: try await item("v1")))
        try await waitForPlayer(in: root)
        try await capture("02-vr-player", settle: 2)
        XCTAssertTrue(containsPlayer(root.presentedViewController?.viewIfLoaded))
        root.dismiss(animated: false)
        try await pause(1)
        XCTAssertNil(root.presentedViewController)
        XCTAssertNotNil(model.latestPlaybackDiagnostic)

        model.requestedTab = "libraries"
        try await capture("03-libraries", settle: 4)
        model.open(try await item("lib-movies"))
        try await capture("04-library-grid", settle: 4)

        for (name, id) in [("05-movie", "m1"), ("06-series", "show1"), ("07-vr-movie", "v1")] {
            // 重选当前页签会回到根页面。
            model.requestedTab = "home"
            try await pause(0.8)
            model.open(try await item(id))
            try await capture(name, settle: 4)
            if name == "05-movie" {
                scrollToBottom()
                try await capture("05-movie-lower")
            }
        }

        model.requestedTab = "home"
        try await pause(0.8)
        model.open(.person(id: "p1", name: "林晚秋", initial: nil, tag: "t"))
        try await capture("08-person", settle: 4)

        for (name, tab) in [("09-people", "people"), ("10-favorites", "favorites")] {
            model.requestedTab = tab
            try await capture(name, settle: 4)
        }
        model.openSearch(.keyword("山"))
        try await capture("11-search", settle: 8)

        model.requestedTab = "home"
        try await pause(1)
        model.updates.announcement = try XCTUnwrap(AppRelease(githubJSON: Self.release, repository: "demo/viewarc"))
        try await capture("12-update")
        model.updates.announcement = nil
        try await pause(1.5)

        let local = await model.local.video(opening: try XCTUnwrap(videos.first))
        model.openedVideo = LocalPlayRequest(video: try XCTUnwrap(local))
        try await waitForPlayer(in: root)
        try await capture("13-player", settle: 2)
        model.openedVideo = nil
        try await pause(2)
        XCTAssertNil(root.presentedViewController)

        // iPhone 上设置是一张弹出页，放在最后，避免挡住后面的画面。
        model.requestedTab = "settings"
        try await capture("14-settings")
        scrollToBottom()
        try await capture("14-settings-lower")

        let appWindow = try XCTUnwrap(window)
        try show(NavigationStack { ServerLoginView(model: model) })
        try await capture("15-add-server")
        try show(NavigationStack { LocalLibraryView(model: model) })
        try await capture("16-local", settle: 4)
        window?.isHidden = true
        appWindow.makeKeyAndVisible()
    }

    private func containsPlayer(_ view: UIView?) -> Bool {
        guard let view else { return false }
        if view is PlayerWindowReader.SceneView, view.window != nil { return true }
        return view.subviews.contains { containsPlayer($0) }
    }

    private func waitForPlayer(in root: UIViewController) async throws {
        for _ in 0..<150 {
            if containsPlayer(root.presentedViewController?.viewIfLoaded) { return }
            try await pause(0.1)
        }
        throw NSError(domain: "ViewArcTests.Player", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "15 秒内未在全屏播放器里找到窗口视图。"
        ])
    }

    private func scene() throws -> UIWindowScene {
        try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    }

    /// 单独渲染一个页面，盖在应用窗口之上。
    private func show(_ view: some View) throws {
        if let extra { extra.isHidden = true }
        let next = UIWindow(windowScene: try scene())
        next.rootViewController = UIHostingController(rootView: AnyView(view.tint(ArcPalette.accent).preferredColorScheme(.dark)))
        next.makeKeyAndVisible()
        extra = next
        window = next
    }

    private func pause(_ seconds: Double) async throws {
        try await Task.sleep(for: .seconds(seconds))
    }

    private func capture(_ name: String, settle: Double = 2.5) async throws {
        try await pause(settle)
        let window = try XCTUnwrap(window)
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try XCTUnwrap(image.pngData()).write(to: output.appendingPathComponent("\(prefix)-\(name).png"))
    }

    /// 把当前页面里内容最高的滚动视图滚到底。
    private func scrollToBottom() {
        var root = window?.rootViewController
        while let presented = root?.presentedViewController { root = presented }
        var pending = [root?.view].compactMap { $0 }
        var scrolls: [UIScrollView] = []
        while let view = pending.popLast() {
            if let scroll = view as? UIScrollView { scrolls.append(scroll) }
            pending.append(contentsOf: view.subviews)
        }
        guard let scroll = scrolls.max(by: { $0.contentSize.height < $1.contentSize.height }) else { return }
        let bottom = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
        scroll.setContentOffset(CGPoint(x: 0, y: max(bottom, -scroll.adjustedContentInset.top)), animated: false)
    }

    private func item(_ id: String) async throws -> MediaItem {
        let url = try XCTUnwrap(URL(string: "\(Self.server)/Items/\(id)"))
        let (data, _) = try await URLSession.shared.data(from: url)
        return try JSONDecoder().decode(MediaItem.self, from: data)
    }

    /// 在应用的文稿目录里生成两段短片，给本机片库和播放页当素材。
    private func writeSampleVideos() async throws -> [URL] {
        let documents = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        var urls: [URL] = []
        for (name, width, height) in [("山间日出.mp4", 1280, 720), ("营地全景_180_SBS.mp4", 1440, 720)] {
            let url = documents.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: url)
            try await writeVideo(to: url, width: width, height: height)
            urls.append(url)
        }
        return urls
    }

    private nonisolated func writeVideo(to url: URL, width: Int, height: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for second in 0..<60 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(20)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            let frame = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(frame, [])
            if let base = CVPixelBufferGetBaseAddress(frame) {
                let stride = CVPixelBufferGetBytesPerRow(frame)
                for row in 0..<height {
                    // BGRA：自上而下由深蓝过渡到暖橙，缩略图和播放页能看出画面方向。
                    var pixel: [UInt8] = [UInt8(150 - 110 * row / height), UInt8(50 + 90 * row / height),
                                          UInt8(30 + 200 * row / height), 255]
                    memset_pattern4(base + row * stride, &pixel, width * 4)
                }
            }
            CVPixelBufferUnlockBaseAddress(frame, [])
            XCTAssertTrue(adaptor.append(frame, withPresentationTime: CMTime(value: Int64(second), timescale: 1)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    private static let release = Data("""
    {"tag_name":"v9.0.0-b99","html_url":"https://github.com/demo/viewarc/releases/tag/v9.0.0-b99",
     "body":"- 新增本机视频与本机 VR\\n- 应用内检查更新并下载安装包\\n- 修复若干播放问题",
     "assets":[{"name":"ViewArc-9.0.0-unsigned.ipa","size":48234496,
       "digest":"sha256:0000000000000000000000000000000000000000000000000000000000000000",
       "browser_download_url":"https://github.com/demo/viewarc/releases/download/v9.0.0-b99/ViewArc-9.0.0-unsigned.ipa"}]}
    """.utf8)
}
