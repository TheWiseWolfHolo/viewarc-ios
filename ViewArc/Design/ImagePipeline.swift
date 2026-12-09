import Combine
import Foundation
import ImageIO
import UIKit
import ViewArcCore

@MainActor
final class ThumbnailStore {
    private struct MemoryEntry {
        let image: UIImage
        let bytes: Int
        var accessed: UInt64
    }

    private struct Flight {
        let id: UUID
        let task: Task<UIImage, any Error>
        var consumers: Set<UUID>
    }

    private struct KeyInput: Hashable {
        let accountID: String
        let reference: ImageReference
        let width: Int
    }

    private let disk: ThumbnailDiskCache
    private let memoryLimit: Int
    private let countLimit = 400
    private let placeholders = NSCache<NSString, UIImage>()
    private var memory: [ThumbnailCacheKey: MemoryEntry] = [:]
    private var keys: [KeyInput: ThumbnailCacheKey] = [:]
    private var memoryBytes = 0
    private var accessOrder: UInt64 = 0
    private var inFlight: [ThumbnailCacheKey: Flight] = [:]
    private var generation = 0
    private var pendingClear: Task<Bool, Never>?
    private var memoryWarnings: AnyCancellable?

    init() {
        let storedLimit = UserDefaults.standard.integer(forKey: "artwork.diskMiB")
        let diskLimit = [128, 256, 512, 1_024].contains(storedLimit) ? storedLimit : 256
        disk = ThumbnailDiskCache(byteLimit: diskLimit * 1_048_576)
        let bytesPerMiB: UInt64 = 1_048_576
        let suggestedLimit = ProcessInfo.processInfo.physicalMemory / 32
        let lowerLimit = 96 * bytesPerMiB
        let upperLimit = 256 * bytesPerMiB
        memoryLimit = Int(min(upperLimit, max(lowerLimit, suggestedLimit)))
        placeholders.countLimit = 100
        memoryWarnings = NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.clearMemory() }
            }
        if UIApplication.shared.isProtectedDataAvailable {
            Task(priority: .utility) { [disk] in await disk.prewarm() }
        }
    }

    static func widthBucket(_ width: Int) -> Int {
        [240, 400, 640, 960, 1_600].first { $0 >= width } ?? 1_600
    }

    func cachedImage(for key: ThumbnailCacheKey) -> UIImage? {
        guard let entry = memory[key] else { return nil }
        accessOrder += 1
        memory[key]?.accessed = accessOrder
        return entry.image
    }

    func cachedImage(for account: JellyfinAccount, item: MediaItem, width: Int,
                     preferred: [ImageKind] = [.primary]) -> UIImage? {
        for reference in item.images(preferred: preferred) {
            if let image = cachedImage(for: account, reference: reference, width: width) { return image }
        }
        return nil
    }

    func cachedImage(for account: JellyfinAccount, reference: ImageReference, width: Int) -> UIImage? {
        cachedImage(for: key(for: account, image: reference, width: Self.widthBucket(width)))
    }

    func image(client: JellyfinClient, account: JellyfinAccount, reference: ImageReference, width: Int) async throws -> UIImage {
        try await load(client: client, account: account, image: reference, width: Self.widthBucket(width))
    }

    func cachedPlaceholder(for hash: String) -> UIImage? {
        placeholders.object(forKey: hash as NSString)
    }

    func placeholder(for hash: String) async -> UIImage? {
        let cacheKey = hash as NSString
        if let image = placeholders.object(forKey: cacheKey) { return image }
        let generation = generation
        let bitmap = await Task.detached(priority: .utility) {
            BlurHashDecoder.image(for: hash).map(ThumbnailBitmap.init(image:))
        }.value
        guard !Task.isCancelled, self.generation == generation, let bitmap else { return nil }
        let image = UIImage(cgImage: bitmap.image)
        placeholders.setObject(image, forKey: cacheKey)
        return image
    }

    func image(client: JellyfinClient, account: JellyfinAccount, item: MediaItem, width: Int,
               preferred: [ImageKind] = [.primary]) async throws -> UIImage {
        let width = Self.widthBucket(width)
        if let cached = cachedImage(for: account, item: item, width: width, preferred: preferred) { return cached }
        let candidates = item.images(preferred: preferred)
        for (index, candidate) in candidates.enumerated() {
            do {
                return try await load(client: client, account: account, image: candidate, width: width)
            } catch JellyfinError.notFound where index < candidates.count - 1 {
                continue
            }
        }
        throw JellyfinError.notFound
    }

    @discardableResult
    func clear(for accountID: String? = nil) -> Task<Bool, Never> {
        let accountDigest = accountID.map { ThumbnailCacheKey.digest([$0]) }
        generation += 1
        let staleFlights = inFlight.keys.filter { accountDigest == nil || $0.accountDigest == accountDigest }
        for key in staleFlights { inFlight.removeValue(forKey: key)?.task.cancel() }
        if let accountDigest {
            keys = keys.filter { $0.value.accountDigest != accountDigest }
            let keys = memory.keys.filter { $0.accountDigest == accountDigest }
            for key in keys { memoryBytes -= memory.removeValue(forKey: key)?.bytes ?? 0 }
            // BlurHash entries have no account ID and may be reused by several accounts.
            placeholders.removeAllObjects()
        } else {
            keys.removeAll(keepingCapacity: true)
            clearMemory()
        }
        let previous = pendingClear
        let generation = generation
        let operation = Task { [disk] in
            _ = await previous?.value
            return await disk.clear(for: accountDigest, through: generation)
        }
        pendingClear = operation
        return operation
    }

    func totalBytes() async -> Int {
        _ = await pendingClear?.value
        return await disk.totalBytes()
    }

    func setDiskLimit(_ bytes: Int) async {
        _ = await pendingClear?.value
        await disk.setByteLimit(bytes)
    }

    private func key(for account: JellyfinAccount, image: ImageReference, width: Int) -> ThumbnailCacheKey {
        let input = KeyInput(accountID: account.profile.id, reference: image, width: width)
        if let known = keys[input] { return known }
        let key = ThumbnailCacheKey(accountID: input.accountID, itemID: image.itemID, width: width,
                                    artworkIdentity: ThumbnailCacheKey.digest([image.kind.rawValue, image.tag, image.index.map { String($0) } ?? ""]))
        if keys.count >= 2_048 { keys.removeAll(keepingCapacity: true) }
        keys[input] = key
        return key
    }

    private func load(client: JellyfinClient, account: JellyfinAccount, image: ImageReference, width: Int) async throws -> UIImage {
        try Task.checkCancellation()
        let key = key(for: account, image: image, width: width)
        if let image = cachedImage(for: key) { return image }
        let consumer = UUID()
        let flight: Flight
        if var existing = inFlight[key] {
            existing.consumers.insert(consumer)
            flight = existing
        } else {
            flight = startLoad(client: client, account: account, image: image, width: width, key: key, consumer: consumer)
        }
        inFlight[key] = flight
        let flightID = flight.id
        return try await withTaskCancellationHandler {
            defer { finished(consumer, flightID: flightID, key: key) }
            let result = try await flight.task.value
            try Task.checkCancellation()
            return result
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in self?.finished(consumer, flightID: flightID, key: key) }
        }
    }

    private func startLoad(client: JellyfinClient, account: JellyfinAccount, image: ImageReference, width: Int,
                           key: ThumbnailCacheKey, consumer: UUID) -> Flight {
        let generation = generation
        let clear = pendingClear
        let task = Task { [weak self, disk] in
            _ = await clear?.value
            try Task.checkCancellation()
            if let data = await disk.data(for: key, generation: generation) {
                if let cached = await Self.downsample(data, width: width) {
                    try Task.checkCancellation()
                    guard let self else { throw CancellationError() }
                    return remember(cached, for: key)
                }
                await disk.remove(key, generation: generation)
            }
            try Task.checkCancellation()
            let data = try await client.image(for: account, itemID: image.itemID, kind: image.kind, tag: image.tag,
                                              width: width, index: image.index)
            guard let fetched = await Self.downsample(data, width: width) else { throw JellyfinError.invalidResponse }
            try Task.checkCancellation()
            guard let self else { throw CancellationError() }
            let image = remember(fetched, for: key)
            Task.detached(priority: .utility) {
                let storeData: Data
                if data.count > 120_000, Self.isOpaque(fetched.image),
                   let compressed = UIImage(cgImage: fetched.image).jpegData(compressionQuality: 0.85),
                   compressed.count < data.count {
                    storeData = compressed
                } else {
                    storeData = data
                }
                await disk.store(storeData, for: key, generation: generation)
            }
            return image
        }
        return Flight(id: UUID(), task: task, consumers: [consumer])
    }

    private func finished(_ consumer: UUID, flightID: UUID, key: ThumbnailCacheKey) {
        guard var flight = inFlight[key], flight.id == flightID else { return }
        flight.consumers.remove(consumer)
        if flight.consumers.isEmpty {
            inFlight.removeValue(forKey: key)
            flight.task.cancel()
        } else {
            inFlight[key] = flight
        }
    }

    private func remember(_ bitmap: ThumbnailBitmap, for key: ThumbnailCacheKey) -> UIImage {
        let image = bitmap.image
        let result = UIImage(cgImage: image)
        let cost = image.bytesPerRow * image.height
        guard cost <= memoryLimit else { return result }
        memoryBytes -= memory.removeValue(forKey: key)?.bytes ?? 0
        while memory.count >= countLimit || memoryBytes + cost > memoryLimit {
            guard let oldest = memory.min(by: { $0.value.accessed < $1.value.accessed }) else { break }
            memoryBytes -= oldest.value.bytes
            memory.removeValue(forKey: oldest.key)
        }
        accessOrder += 1
        memory[key] = MemoryEntry(image: result, bytes: cost, accessed: accessOrder)
        memoryBytes += cost
        return result
    }

    private func clearMemory() {
        memory.removeAll()
        memoryBytes = 0
        placeholders.removeAllObjects()
    }

    private struct ThumbnailBitmap: @unchecked Sendable {
        // ImageIO produces immutable thumbnails.
        let image: CGImage
    }

    private nonisolated static func isOpaque(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: true
        default: false
        }
    }

    private nonisolated static func downsample(_ data: Data, width: Int) async -> ThumbnailBitmap? {
        await Task.detached(priority: .utility) { () -> ThumbnailBitmap? in
            guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
            let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let sourceWidth = metadata?[kCGImagePropertyPixelWidth] as? Double ?? Double(width)
            let sourceHeight = metadata?[kCGImagePropertyPixelHeight] as? Double ?? Double(width)
            let orientation = metadata?[kCGImagePropertyOrientation] as? Int ?? 1
            let rotated = (5...8).contains(orientation)
            let displayWidth = max(1, rotated ? sourceHeight : sourceWidth)
            let displayHeight = max(1, rotated ? sourceWidth : sourceHeight)
            let maxPixelSize = Int(min(2_400, ceil(Double(width) * max(1, displayHeight / displayWidth))))
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                  ] as CFDictionary) else { return nil }
            return ThumbnailBitmap(image: image)
        }.value
    }
}

enum BlurHashDecoder {
    private static let lookup: [Int8] = {
        var table = [Int8](repeating: -1, count: 128)
        let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz#$%*+,-.:;=?@[]^_{|}~".utf8)
        for (index, byte) in alphabet.enumerated() where byte < 128 {
            table[Int(byte)] = Int8(index)
        }
        return table
    }()

    static func image(for hash: String) -> CGImage? {
        let bytes = Array(hash.utf8)
        func decode(_ start: Int, _ count: Int) -> Int? {
            guard start + count <= bytes.count else { return nil }
            var value = 0
            for character in bytes[start..<(start + count)] {
                guard character < 128 else { return nil }
                let digit = Int(lookup[Int(character)])
                guard digit >= 0 else { return nil }
                value = value * 83 + digit
            }
            return value
        }
        guard (6...166).contains(bytes.count), let size = decode(0, 1), size < 81,
              let strength = decode(1, 1), let dc = decode(2, 4), dc <= 0xff_ff_ff else { return nil }
        let xCount = size % 9 + 1
        let yCount = size / 9 + 1
        let components = xCount * yCount
        guard bytes.count == 4 + components * 2 else { return nil }
        let maximum = Double(strength + 1) / 166
        func srgbToLinear(_ value: Int) -> Double {
            let v = Double(value) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        func linearToSRGB(_ value: Double) -> UInt8 {
            let v = min(1, max(0, value))
            let converted = v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
            return UInt8(clamping: Int((converted * 255).rounded()))
        }
        func ac(_ value: Int) -> Double {
            let v = Double(value - 9) / 9
            return v * abs(v) * maximum
        }
        var colors = [(srgbToLinear(dc >> 16), srgbToLinear((dc >> 8) & 255), srgbToLinear(dc & 255))]
        for index in 1..<components {
            guard let value = decode(4 + index * 2, 2), value < 19 * 19 * 19 else { return nil }
            colors.append((ac(value / (19 * 19)), ac((value / 19) % 19), ac(value % 19)))
        }
        let width = 16, height = 12
        let xTerms = (0..<width).map { x in (0..<xCount).map { cos(.pi * Double(x * $0) / Double(width)) } }
        let yTerms = (0..<height).map { y in (0..<yCount).map { cos(.pi * Double(y * $0) / Double(height)) } }
        var pixels = [UInt8]()
        pixels.reserveCapacity(width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                var red = 0.0, green = 0.0, blue = 0.0
                for (index, color) in colors.enumerated() {
                    let basis = xTerms[x][index % xCount] * yTerms[y][index / xCount]
                    red += color.0 * basis
                    green += color.1 * basis
                    blue += color.2 * basis
                }
                pixels.append(linearToSRGB(red))
                pixels.append(linearToSRGB(green))
                pixels.append(linearToSRGB(blue))
                pixels.append(255)
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let cgImage = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                    space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        return cgImage
    }
}
