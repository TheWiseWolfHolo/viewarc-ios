import Foundation

struct DeviceList: Decodable {
    let devices: [String: [Device]]
}

struct Device: Decodable {
    let name: String
    let udid: String
    let isAvailable: Bool
    let deviceTypeIdentifier: String?

    func belongs(to family: String) -> Bool {
        if let type = deviceTypeIdentifier?.split(separator: ".").last {
            return type.hasPrefix(family)
        }
        return name.hasPrefix(family)
    }
}

let requestedVersion = CommandLine.arguments.dropFirst().first ?? ""
let needsPad = CommandLine.arguments.dropFirst(2).first != "phone"
let versionParts = requestedVersion.split(separator: ".", omittingEmptySubsequences: false)
guard requestedVersion.isEmpty || versionParts.allSatisfy({ part in
    !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
}) else {
    FileHandle.standardError.write(Data("Set VIEWARC_SIMULATOR_RUNTIME to a numeric version such as 18 or 26.5.\n".utf8))
    exit(1)
}

let list = try JSONDecoder().decode(DeviceList.self, from: FileHandle.standardInput.readDataToEndOfFile())
let runtimePrefix = "com.apple.CoreSimulator.SimRuntime.iOS-"
let requestedRuntime = runtimePrefix + versionParts.joined(separator: "-")
let iOS = list.devices.keys.filter { runtime in
    guard runtime.hasPrefix(runtimePrefix),
          let majorVersion = runtime.dropFirst(runtimePrefix.count).split(separator: "-").first,
          let major = Int(majorVersion), major >= 18 else { return false }
    return requestedVersion.isEmpty || runtime == requestedRuntime || runtime.hasPrefix(requestedRuntime + "-")
}.sorted { $0.compare($1, options: .numeric) == .orderedDescending }

let selected = iOS.lazy.compactMap { runtime -> (phone: Device, pad: Device?)? in
    guard let devices = list.devices[runtime],
          let phone = devices.first(where: { $0.isAvailable && $0.belongs(to: "iPhone") }) else { return nil }
    let pad = needsPad ? devices.first(where: { $0.isAvailable && $0.belongs(to: "iPad") }) : nil
    guard !needsPad || pad != nil else { return nil }
    return (phone, pad)
}.first

guard let selected else {
    let scope = requestedVersion.isEmpty ? "any installed iOS 18+ runtime" : "iOS \(requestedVersion)"
    let family = needsPad ? "iPhone and iPad simulator pair" : "iPhone simulator"
    let message = "No available \(family) on \(scope). Check simctl or set VIEWARC_TEST_DESTINATION.\n"
    FileHandle.standardError.write(Data(message.utf8))
    exit(1)
}
print("iPhone\t\(selected.phone.udid)")
if let pad = selected.pad { print("iPad\t\(pad.udid)") }
