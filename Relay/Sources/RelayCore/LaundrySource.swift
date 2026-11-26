import Foundation

/// Where the relay's appliance state comes from: ThinQ and Home Connect in production,
/// a fake in tests.
protocol LaundrySource: Sendable {
    func snapshot() async throws -> LaundrySnapshot
    /// A problem that didn't stop the last snapshot (one of several sources failing,
    /// or a source answering from memory), for the status screen.
    func warning() async -> String?
}

/// Several sources as one: the washer and dryer from ThinQ, the dishwasher from Home
/// Connect. One of them failing doesn't hide the others: its drums are shown as last
/// seen for a while, then dropped. Only when every source fails does the snapshot throw.
actor CombinedSource: LaundrySource {
    /// How long a failing source's last drums stand in for it.
    static let keepLastFor: TimeInterval = 30 * 60

    private struct Part {
        var name: String
        var source: any LaundrySource
        var last: (drums: [DrumStatus], at: Date)?
    }

    struct AllFailed: LocalizedError {
        var messages: [String]
        var errorDescription: String? { messages.joined(separator: "; ") }
    }

    private var parts: [Part]
    private var problems: [String] = []

    init(_ sources: [(name: String, source: any LaundrySource)]) {
        parts = sources.map { Part(name: $0.name, source: $0.source) }
    }

    func warning() -> String? { problems.isEmpty ? nil : problems.joined(separator: "; ") }

    func snapshot() async throws -> LaundrySnapshot { try await snapshot(now: Date()) }

    func snapshot(now: Date) async throws -> LaundrySnapshot {
        var drums: [DrumStatus] = []
        var failed: [String] = []
        var answered = 0
        for index in parts.indices {
            let part = parts[index]
            do {
                let snapshot = try await part.source.snapshot()
                parts[index].last = (snapshot.drums, now)
                drums += snapshot.drums
                answered += 1
                if let warning = await part.source.warning() { failed.append("\(part.name): \(warning)") }
            } catch {
                failed.append("\(part.name): \(error.localizedDescription)")
                if let last = part.last, now.timeIntervalSince(last.at) < Self.keepLastFor { drums += last.drums }
            }
        }
        problems = failed
        guard answered > 0 || parts.isEmpty else { throw AllFailed(messages: failed) }
        drums.sort { ($0.kind.sortOrder, $0.name) < ($1.kind.sortOrder, $1.name) }
        return LaundrySnapshot(drums: drums, fetchedAt: now)
    }
}

/// Reads the WashTower from ThinQ Connect. Caches the device list like the apps'
/// LaundryService: refreshed every 6 hours, or right away when a device 404s.
actor ThinQSource: LaundrySource {
    static let deviceListMaxAge: TimeInterval = 6 * 3600

    /// ThinQError.noToken talks about the apps' Settings; the relay reads a file.
    struct MissingToken: LocalizedError {
        var file: URL
        var errorDescription: String? { "No ThinQ token in \(file.path) (WT_THINQ_TOKEN_FILE)" }
    }

    private let tokenFile: URL
    private let country: String
    private let clientID: String
    private var devices: (list: [ThinQDevice], fetchedAt: Date)?

    init(tokenFile: URL, country: String, clientIDFile: URL) {
        self.tokenFile = tokenFile
        self.country = country
        clientID = Self.clientID(file: clientIDFile)
    }

    func warning() -> String? { nil }

    func snapshot() async throws -> LaundrySnapshot {
        // Read the token every time, so replacing the file needs no restart.
        guard let token = Files.readTrimmed(tokenFile) else { throw MissingToken(file: tokenFile) }
        let client = ThinQClient(token: token, countryCode: country, clientID: clientID)

        let list: [ThinQDevice]
        if let devices, Date().timeIntervalSince(devices.fetchedAt) < Self.deviceListMaxAge {
            list = devices.list
        } else {
            list = try await refreshDevices(client)
        }
        do {
            return try await client.snapshot(for: list)
        } catch ThinQError.http(404, _, _) {
            return try await client.snapshot(for: refreshDevices(client))
        }
    }

    private func refreshDevices(_ client: ThinQClient) async throws -> [ThinQDevice] {
        let list = try await client.devices()
        devices = (list, Date())
        let laundry = list.filter(\.isLaundry)
        Log.info("ThinQ devices: \(laundry.map { "\($0.alias.isEmpty ? $0.model : $0.alias) (\($0.type))" }.joined(separator: ", ")) — \(list.count - laundry.count) other(s) ignored")
        return list
    }

    /// A stable id for this install, kept next to the relay's state (LG asks clients
    /// not to make a new one per request).
    private static func clientID(file: URL) -> String {
        if let id = Files.readTrimmed(file) { return id }
        let id = "thinq-open-\(UUID().uuidString.lowercased())"
        do {
            try Files.writePrivate(Data((id + "\n").utf8), to: file)
        } catch {
            Log.warn("Couldn't save the ThinQ client id to \(file.path): \(error)")
        }
        return id
    }
}
