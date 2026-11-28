import Foundation

/// Reads a WashTower relay for the Mac app and widget. The relay merges LG laundry with
/// whatever else it watches (a Home Connect dishwasher, Bluetooth meat probes), so a
/// paired Mac sees everything the phone's Live Activity does.
enum RelayFeed {
    static func snapshot(from config: RelayConfig) async throws -> LaundrySnapshot {
        var request = URLRequest(url: config.url.appending(path: "v1/state"))
        request.timeoutInterval = 15
        request.setValue("Bearer \(config.key)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw RelayError.unauthorized }
        guard (200..<300).contains(status) else { throw RelayError.http(status) }
        let body = try JSONDecoder().decode(RelayStateResponse.self, from: data)
        guard let state = body.state else { throw RelayError.noState(body.error) }
        return LaundrySnapshot(relayState: state)
    }
}

extension LaundrySnapshot {
    /// Turns the relay's Live Activity state back into drums. Minutes are counted from
    /// the relay's own update time, which is when it read LG's minute timers, so they
    /// come out as LG reported them.
    init(relayState state: LaundryActivityState) {
        drums = state.drums.map { DrumStatus(relayDrum: $0, updatedAt: state.updatedAt) }
        fetchedAt = state.updatedDate
    }
}

extension DrumStatus {
    init(relayDrum drum: LaundryActivityState.Drum, updatedAt: Double) {
        func minutes(_ from: Double, _ to: Double) -> Int { Int(((to - from) / 60).rounded()) }
        // The raw ThinQ state each phase reads back as (see `phase`).
        let state = switch drum.phase {
        case .off: "POWER_OFF"
        case .idle: "STANDBY"
        case .running: "RUNNING"
        case .paused: "PAUSE"
        case .scheduled: "RESERVED"
        case .finished: "END"
        case .error: "ERROR"
        }
        self.init(
            id: drum.id,
            kind: drum.kind,
            name: drum.name,
            state: state,
            remainingMinutes: drum.phase == .paused ? drum.pausedMinutes : drum.endsAt.map { minutes(updatedAt, $0) },
            totalMinutes: drum.startedAt.flatMap { start in drum.endsAt.map { minutes(start, $0) } },
            startsInMinutes: drum.startsAt.map { minutes(updatedAt, $0) },
            fetchedAt: Date(timeIntervalSince1970: updatedAt),
            temperature: drum.temperature.map(Double.init),
            targetTemperature: drum.target.map(Double.init),
            label: drum.label,
            icon: drum.icon
        )
    }
}
