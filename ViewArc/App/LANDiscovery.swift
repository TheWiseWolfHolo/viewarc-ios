import Darwin
import Foundation
import ViewArcCore

enum LANDiscovery {
    struct Server: Hashable, Identifiable, Sendable {
        let name: String
        let address: ServerAddress
        var id: URL { address.url }
    }

    enum Failure: LocalizedError {
        case unavailable, denied

        var errorDescription: String? {
            switch self {
            case .unavailable: "当前网络无法搜索 Jellyfin 服务器。"
            case .denied: "系统未允许局域网广播。请直接输入服务器地址。"
            }
        }
    }

    static func discover() async throws -> [Server] {
        let worker = Task.detached(priority: .userInitiated) { try receiveServers() }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private struct Response: Decodable {
        let Address: String
        let Name: String
    }

    private static func receiveServers() throws -> [Server] {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socket >= 0 else { throw Failure.unavailable }
        defer { Darwin.close(socket) }
        var enabled: Int32 = 1
        guard setsockopt(socket, SOL_SOCKET, SO_BROADCAST, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))) == 0 else {
            throw errno == EACCES || errno == EPERM ? Failure.denied : Failure.unavailable
        }

        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = UInt16(7359).bigEndian
        destination.sin_addr.s_addr = .max
        let probe = Data("who is JellyfinServer?".utf8)
        let sent = withUnsafePointer(to: &destination) { address in
            address.withMemoryRebound(to: sockaddr.self, capacity: 1) { target in
                probe.withUnsafeBytes { sendto(socket, $0.baseAddress, $0.count, 0, target, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        guard sent == probe.count else { throw errno == EACCES || errno == EPERM ? Failure.denied : Failure.unavailable }

        let clock = ContinuousClock()
        let expiry = clock.now.advanced(by: .milliseconds(1500))
        var results: [URL: Server] = [:]
        var pollSocket = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
        var bytes = [UInt8](repeating: 0, count: 4096)
        while clock.now < expiry, results.count < 24 {
            try Task.checkCancellation()
            let ready = Darwin.poll(&pollSocket, 1, 120)
            if ready < 0, errno == EINTR { continue }
            if ready < 0 { throw Failure.unavailable }
            guard ready > 0, pollSocket.revents & Int16(POLLIN) != 0 else { continue }
            let count = bytes.withUnsafeMutableBytes { Darwin.recv(socket, $0.baseAddress, $0.count, 0) }
            guard count > 0, count < bytes.count,
                  let response = try? JSONDecoder().decode(Response.self, from: Data(bytes.prefix(count))),
                  response.Address.utf8.count <= 512, let address = try? ServerAddress(response.Address) else { continue }
            results[address.url] = Server(name: String(response.Name.prefix(88)), address: address)
        }
        return results.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
