// washtower-probes: listens for a Govee H5198 meat thermometer's Bluetooth
// advertisements and hands them to the relay on this Mac, which does the decoding.
//
// It is a separate program because macOS only lets an app in someone's login session
// use Bluetooth, and the relay is a launchd daemon. deploy/install-probes.sh wraps this
// binary in a signed app (so the Bluetooth permission survives updates) and starts it
// at login. Settings, from the environment:
//
//     WT_PROBES_RELAY_URL   http://127.0.0.1:8792
//     WT_PROBES_KEY_FILE    ~/WashTowerRelay/relay-key
@preconcurrency import CoreBluetooth
import Foundation

func log(_ message: String) {
    FileHandle.standardError.write(Data("\(Date().formatted(.iso8601)) \(message)\n".utf8))
}

struct Advertisement: Encodable {
    var device: String
    var name: String?
    var data: String
    var rssi: Int
}

final class Listener: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    /// The service the H5198 advertises.
    nonisolated(unsafe) static let service = CBUUID(string: "9851")
    /// Send what has changed this often, and everything at least every `heartbeat`,
    /// so the relay can tell "same reading" from "gone quiet".
    static let flushEvery: TimeInterval = 5
    static let heartbeat: TimeInterval = 30

    private let relayURL: URL
    private let keyFile: URL
    private var central: CBCentralManager!
    private let queue = DispatchQueue(label: "washtower-probes")
    /// The newest packet per thermometer and group of probes (the two header bytes just
    /// before the readings say which group a packet carries).
    private var latest: [String: Advertisement] = [:]
    private var sent: [String: (data: String, at: Date)] = [:]
    private var lastFailure: String?

    init(relayURL: URL, keyFile: URL) {
        self.relayURL = relayURL
        self.keyFile = keyFile
        super.init()
        central = CBCentralManager(delegate: self, queue: queue)
        queue.asyncAfter(deadline: .now() + Self.flushEvery) { [weak self] in self?.flush() }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            log("Bluetooth is on; listening for the meat thermometer")
            // Duplicates on: every advertisement is a fresh reading.
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        case .unauthorized:
            log("Not allowed to use Bluetooth. Allow WashTower Probes in System Settings > Privacy & Security > Bluetooth.")
        case .poweredOff:
            log("Bluetooth is off")
        default:
            log("Bluetooth state \(central.state.rawValue)")
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        guard services.contains(Self.service) || name?.contains("H5198") == true,
              let data = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data, data.count >= 16
        else { return }
        let key = peripheral.identifier.uuidString + ":" + data.prefix(10).dropFirst(8).map { String(format: "%02x", $0) }.joined()
        latest[key] = Advertisement(
            device: peripheral.identifier.uuidString, name: name,
            data: data.map { String(format: "%02x", $0) }.joined(), rssi: rssi.intValue)
    }

    private func flush() {
        let now = Date()
        let due = latest.filter { key, value in
            guard let last = sent[key] else { return true }
            return last.data != value.data || now.timeIntervalSince(last.at) >= Self.heartbeat
        }
        latest = [:]  // only what is heard again counts as still there
        if !due.isEmpty { post(due, at: now) }
        queue.asyncAfter(deadline: .now() + Self.flushEvery) { [weak self] in self?.flush() }
    }

    private func post(_ due: [String: Advertisement], at now: Date) {
        guard let key = try? String(contentsOf: keyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            return report("can't read the relay key at \(keyFile.path)")
        }
        var request = URLRequest(url: relayURL.appending(path: "v1/probes"))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(["advertisements": Array(due.values)])
        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            guard let self else { return }
            self.queue.async {
                if let error { return self.report(error.localizedDescription) }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200 else { return self.report("the relay answered \(status)") }
                if self.lastFailure != nil || self.sent.isEmpty { log("Sending readings to the relay") }
                self.lastFailure = nil
                for (key, value) in due { self.sent[key] = (value.data, now) }
            }
        }.resume()
    }

    /// Log a failure once, not every five seconds.
    private func report(_ failure: String) {
        if lastFailure != failure { log("Couldn't reach the relay: \(failure)") }
        lastFailure = failure
    }
}

let environment = ProcessInfo.processInfo.environment
let relayURL = URL(string: environment["WT_PROBES_RELAY_URL"] ?? "http://127.0.0.1:8792")!
let keyFile = URL(fileURLWithPath: NSString(string: environment["WT_PROBES_KEY_FILE"] ?? "~/WashTowerRelay/relay-key").expandingTildeInPath)
let listener = Listener(relayURL: relayURL, keyFile: keyFile)
withExtendedLifetime(listener) { RunLoop.main.run() }
