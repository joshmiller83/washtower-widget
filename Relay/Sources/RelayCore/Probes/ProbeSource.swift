import Foundation

/// Meat probes as a laundry source. The readings arrive from outside: a small helper
/// app in the login session listens for the thermometer's Bluetooth advertisements
/// (a launchd daemon isn't allowed to use Bluetooth) and posts them to /v1/probes.
/// With no helper, or the thermometer switched off, this source simply has no drums.
actor ProbeSource: LaundrySource {
    /// One advertisement as the helper posts it.
    struct Advertisement: Decodable, Sendable {
        /// The Mac's identifier for the thermometer (not its MAC address; macOS hides that).
        var device: String
        var name: String?
        /// The manufacturer data, hex.
        var data: String
        var rssi: Int?
    }

    /// A probe not heard from for this long is gone: unplugged, out of range or switched off.
    static let forgetAfter: TimeInterval = 10 * 60
    /// A cooking probe not heard from for this long is worth a warning.
    static let warnAfter: TimeInterval = 3 * 60

    private struct Key: Hashable {
        var device: String
        var probe: Int
    }

    private var trackers: [Key: ProbeTracker] = [:]
    private var known: Set<String> = []
    /// Group bytes already logged, per thermometer. Their flag bits aren't all understood,
    /// so each new one goes in the log with its packet, to work out later if need be.
    private var loggedGroupBytes: Set<String> = []
    private var problem: String?

    func warning() -> String? { problem }

    /// Takes in a batch of advertisements. Returns how many were thermometer packets.
    @discardableResult
    func ingest(_ advertisements: [Advertisement], now: Date = Date()) -> Int {
        var understood = 0
        for advertisement in advertisements {
            guard let data = Data(hex: advertisement.data), let packet = ProbePacket(manufacturerData: data) else { continue }
            understood += 1
            if known.insert(advertisement.device).inserted {
                Log.info("Meat thermometer heard\(advertisement.name.map { " (\($0))" } ?? "")\(advertisement.rssi.map { ", signal \($0) dBm" } ?? "")")
            }
            if loggedGroupBytes.insert("\(advertisement.device):\(packet.groupByte)").inserted {
                Log.info("Meat thermometer packet type 0x\(String(packet.groupByte, radix: 16)) (probes \(packet.readings.map { String($0.probe) }.joined(separator: ", "))): \(advertisement.data)")
            }
            for reading in packet.readings {
                let key = Key(device: advertisement.device, probe: reading.probe)
                guard let temperature = reading.temperature else {
                    trackers[key] = nil  // nothing plugged into this socket
                    continue
                }
                if trackers[key] == nil {
                    trackers[key] = ProbeTracker(number: reading.probe, temperature: temperature, target: reading.target, now: now)
                } else {
                    trackers[key]?.update(temperature: temperature, target: reading.target, now: now)
                }
            }
        }
        return understood
    }

    func snapshot() -> LaundrySnapshot { snapshot(now: Date()) }

    func snapshot(now: Date) -> LaundrySnapshot {
        trackers = trackers.filter { now.timeIntervalSince($0.value.lastHeard) < Self.forgetAfter }
        let quiet = trackers.values
            .filter { $0.target != nil && !$0.done && now.timeIntervalSince($0.lastHeard) >= Self.warnAfter }
            .map(\.lastHeard).min()
        problem = quiet.map { "No signal from the meat thermometer since \($0.formatted(date: .omitted, time: .shortened))" }

        // Probe numbers repeat across thermometers, so say which one when there are two.
        let devices = Set(trackers.keys.map(\.device)).sorted()
        let drums = trackers.sorted { ($0.key.device, $0.key.probe) < ($1.key.device, $1.key.probe) }.map { key, tracker in
            var name = "Probe \(key.probe)"
            if devices.count > 1, let index = devices.firstIndex(of: key.device) { name += " (\(index + 1))" }
            return tracker.drum(id: "probe:\(key.device):\(key.probe)", name: name, now: now)
        }
        return LaundrySnapshot(drums: drums, fetchedAt: now)
    }
}
