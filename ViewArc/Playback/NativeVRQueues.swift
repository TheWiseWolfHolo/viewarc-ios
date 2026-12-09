import CoreVideo
import Foundation

final class NativeVRQueue<Element: Sendable>: @unchecked Sendable {
    private struct Entry {
        let element: Element
        let cost: Int
        let duration: Double
    }

    private let condition = NSCondition()
    private var slots = [Entry?](repeating: nil, count: 8)
    private var head = 0
    private var count = 0
    private var cost = 0
    private var duration = 0.0
    private var limit: Int
    private var aborted = false
    private var finished = false
    private var writerWaiting = false

    init(limit: Int) { self.limit = limit }

    var bufferedCost: Int { condition.withLock { cost } }
    var bufferedDuration: Double { condition.withLock { duration } }
    var isFinished: Bool { condition.withLock { finished } }
    var isDrained: Bool { condition.withLock { finished && count == 0 } }
    var isBackpressured: Bool { condition.withLock { writerWaiting } }

    @discardableResult
    func push(_ element: Element, cost weight: Int = 1, duration seconds: Double = 0) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while !aborted && cost > 0 && weight > limit - cost {
            writerWaiting = true
            condition.wait()
        }
        writerWaiting = false
        guard !aborted else { return false }
        if count == slots.count {
            let previous = slots
            slots = [Entry?](repeating: nil, count: count * 2)
            for index in 0..<count { slots[index] = previous[(head + index) % count] }
            head = 0
        }
        slots[(head + count) % slots.count] = Entry(element: element, cost: weight, duration: seconds)
        count += 1
        cost += weight
        duration += seconds
        condition.broadcast()
        return true
    }

    func pop(wait: Bool = true) -> Element? {
        condition.lock()
        defer { condition.unlock() }
        while wait && !aborted && !finished && count == 0 { condition.wait() }
        return count == 0 ? nil : removeHead()
    }

    func pop(while predicate: (Element) -> Bool) -> (element: Element?, skipped: Int) {
        condition.withLock {
            var latest: Element?
            var skipped = 0
            while let first = slots[head], predicate(first.element) {
                if latest != nil { skipped += 1 }
                latest = removeHead()
            }
            return (latest, skipped)
        }
    }

    func popSkippingToLatest(matching predicate: (Element) -> Bool) -> (element: Element?, skipped: Int) {
        condition.withLock {
            var targetOffset: Int?
            for offset in 0..<count {
                if let entry = slots[(head + offset) % slots.count], predicate(entry.element) {
                    targetOffset = offset
                }
            }
            guard let targetOffset else { return (nil, 0) }
            for _ in 0..<targetOffset {
                _ = removeHead()
            }
            return (removeHead(), targetOffset)
        }
    }

    func setLimit(_ value: Int, discardingNewest: Bool = false) {
        condition.withLock {
            limit = value
            if discardingNewest {
                while count > 0 && cost > limit {
                    discard(at: (head + count - 1) % slots.count)
                }
            }
            condition.broadcast()
        }
    }

    func finish() {
        condition.withLock {
            finished = true
            condition.broadcast()
        }
    }

    func abort() {
        condition.withLock {
            aborted = true
            slots = [Entry?](repeating: nil, count: 8)
            head = 0
            count = 0
            cost = 0
            duration = 0
            condition.broadcast()
        }
    }

    private func removeHead() -> Element {
        let entry = discard(at: head)
        head = (head + 1) % slots.count
        condition.broadcast()
        return entry.element
    }

    @discardableResult
    private func discard(at index: Int) -> Entry {
        let entry = slots[index]!
        slots[index] = nil
        count -= 1
        cost -= entry.cost
        duration = max(0, duration - entry.duration)
        return entry
    }
}

final class NativeVRPacket: @unchecked Sendable {
    let pointer: OpaquePointer
    let pts: Double
    let isKeyframe: Bool

    init(_ pointer: OpaquePointer, pts: Double = .nan, isKeyframe: Bool = false) {
        self.pointer = pointer
        self.pts = pts
        self.isKeyframe = isKeyframe
    }

    deinit { VANativeVRFreePacket(pointer) }
}

struct NativeVRDecodedFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let timing: VANativeVRVideoInfo
    let serial: UInt64
    let isSeekPreview: Bool
}

struct NativeVRPCM: Sendable {
    let data: Data
    let pts: Double
    let samples: Int
}
