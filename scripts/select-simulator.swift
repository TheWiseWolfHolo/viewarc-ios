import Foundation

struct DeviceList: Decodable {
    let devices: [String: [Device]]
}

struct Device: Decodable {
    let name: String
    let udid: String
    let isAvailable: Bool
}

let list = try JSONDecoder().decode(DeviceList.self, from: FileHandle.standardInput.readDataToEndOfFile())
let iOS = list.devices.keys.filter { $0.hasPrefix("com.apple.CoreSimulator.SimRuntime.iOS-") }
    .sorted { $0.compare($1, options: .numeric) == .orderedDescending }

let selected = iOS.lazy.compactMap { version in
    list.devices[version]?.first { $0.isAvailable && $0.name.hasPrefix("iPhone") }
}.first

guard let selected else {
    FileHandle.standardError.write(Data("No available iPhone simulator. Install an iOS runtime or set VIEWARC_TEST_DESTINATION.\n".utf8))
    exit(1)
}
print(selected.udid)
