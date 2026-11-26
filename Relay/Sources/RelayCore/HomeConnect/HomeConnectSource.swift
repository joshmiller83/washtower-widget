import Foundation

/// Reads the dishwasher from Home Connect. Home Connect allows 1,000 requests a day, so
/// this can't poll every minute like ThinQSource does: it keeps an event stream open
/// (one request, then the appliance's changes arrive by themselves) and polls only now
/// and then to stay honest, more often while the stream is down. `snapshot()` is called
/// every minute by the relay and mostly answers from memory.
///
/// Not signed in (no homeconnect.json) is not an error: the source just has no drums.
actor HomeConnectSource: LaundrySource {
    static let applianceListMaxAge: TimeInterval = 6 * 3600
    /// Refresh the access token (good for a day) this long before it runs out.
    static let refreshMargin: TimeInterval = 3600
    /// Keep answering from memory this long after the last good poll or event.
    static let staleAfter: TimeInterval = 30 * 60
    /// The stream sends a keep-alive about once a minute; silence this long means it's dead.
    static let streamSilence: TimeInterval = 180
    /// Stop short of Home Connect's 1,000 requests a day.
    static let dailyBudget = 900

    private let file: URL
    private let http: any HomeConnectHTTP
    private let streamEnabled: Bool

    private var credentials: HomeConnectCredentials?
    private var fileStamp: Date?
    /// The file whose refresh token was rejected; don't try it again until it changes.
    private var rejectedStamp: Date?

    private var dishwashers: [Dishwasher] = []
    private var listFetchedAt: Date?
    private var nextPoll: [String: Date] = [:]
    private var lastGoodAt: Date?
    private var problem: String?

    /// After an error: no requests until this time, doubling up to 15 minutes.
    private var retryAt: Date?
    private var failures = 0
    private var budgetStart: Date?
    private var budgetUsed = 0

    private var streamTask: Task<Void, Never>?
    private var streamHeardAt: Date?

    init(file: URL, http: any HomeConnectHTTP = URLSessionHomeConnectHTTP(), stream: Bool = true) {
        self.file = file
        self.http = http
        streamEnabled = stream
    }

    func snapshot() async throws -> LaundrySnapshot { try await snapshot(now: Date()) }

    func warning() -> String? { problem }

    func snapshot(now: Date) async throws -> LaundrySnapshot {
        loadCredentials()
        guard credentials != nil else {
            dishwashers = []
            listFetchedAt = nil
            problem = nil
            return LaundrySnapshot(drums: [], fetchedAt: now)
        }

        if let retryAt, now < retryAt {
            // Backing off after an error. The stream may be keeping things current meanwhile.
        } else {
            do {
                try await poll(now: now)
                if problem != nil { Log.info("Home Connect is answering again") }
                problem = nil
                failures = 0
                retryAt = nil
            } catch {
                let message = error.localizedDescription
                if problem != message { Log.warn("Home Connect: \(message)") }
                problem = message
                failures += 1
                var delay = min(60 * pow(2, Double(failures - 1)), 900)
                if case HomeConnectError.rateLimited(let retryAfter, _) = error { delay = max(delay, Double(retryAfter ?? 600)) }
                if case HomeConnectError.http(401, _, _) = error { credentials?.expiresAt = .distantPast }
                retryAt = now.addingTimeInterval(delay)
            }
        }
        // With a problem and nothing recent to show, say so; otherwise carry on from memory.
        if let problem {
            guard !dishwashers.isEmpty, let lastGoodAt, now.timeIntervalSince(lastGoodAt) < Self.staleAfter else {
                throw Waiting(message: problem)
            }
        }

        var drums: [DrumStatus] = []
        for index in dishwashers.indices { drums.append(dishwashers[index].drum(now: now)) }
        return LaundrySnapshot(drums: drums, fetchedAt: now)
    }

    // MARK: Polling

    private func poll(now: Date) async throws {
        guard rejectedStamp == nil || rejectedStamp != fileStamp else { throw HomeConnectError.signInExpired }

        let token = try await freshToken(now: now)
        startStream()

        let disconnectedDue = dishwashers.contains { !$0.connected && isDue($0, now) }
        if listFetchedAt.map({ now.timeIntervalSince($0) > Self.applianceListMaxAge }) ?? true || disconnectedDue {
            try await refreshList(token: token, now: now)
        }

        for index in dishwashers.indices where dishwashers[index].connected && isDue(dishwashers[index], now) {
            let haId = dishwashers[index].haId
            do {
                try spend(now)
                var items = try await HomeConnectAPI.status(haId: haId, token: token, http: http)
                // Awaiting let events in; apply to the current entry, found again by id.
                guard let current = dishwashers.firstIndex(where: { $0.haId == haId }) else { continue }
                dishwashers[current].apply(items, now: now)
                if dishwashers[current].isActive {
                    try spend(now)
                    items = try await HomeConnectAPI.activeProgram(haId: haId, token: token, http: http) ?? []
                    if let current = dishwashers.firstIndex(where: { $0.haId == haId }) {
                        dishwashers[current].apply(items, now: now)
                    }
                }
            } catch HomeConnectError.http(409, _, _) {
                // The appliance is off or out of reach. The list (or a CONNECTED event) says when it's back.
                if let current = dishwashers.firstIndex(where: { $0.haId == haId }) { dishwashers[current].connected = false }
            }
            lastGoodAt = now
            schedule(haId, now: now)
        }
    }

    private func refreshList(token: String, now: Date) async throws {
        try spend(now)
        let list = try await HomeConnectAPI.appliances(token: token, http: http).filter { $0.type == "Dishwasher" }
        let known = dishwashers
        dishwashers = list.map { info in
            guard var existing = known.first(where: { $0.haId == info.haId }) else { return Dishwasher(info: info) }
            // Just back online: ask for its status right away.
            if info.connected, !existing.connected { nextPoll[info.haId] = nil }
            existing.name = info.name
            existing.connected = info.connected
            return existing
        }
        if listFetchedAt == nil || dishwashers.map(\.haId) != known.map(\.haId) {
            Log.info(dishwashers.isEmpty ? "Home Connect: no dishwasher on this account"
                : "Home Connect dishwashers: \(dishwashers.map { "\($0.name) (\($0.connected ? "online" : "offline"))" }.joined(separator: ", "))")
        }
        listFetchedAt = now
        lastGoodAt = now
        for dishwasher in dishwashers where !dishwasher.connected { schedule(dishwasher.haId, now: now) }
    }

    private func isDue(_ dishwasher: Dishwasher, _ now: Date) -> Bool {
        nextPoll[dishwasher.haId].map { now >= $0 } ?? true
    }

    /// The stream carries the changes, so polls are a slow double-check while it's up.
    private func schedule(_ haId: String, now: Date) {
        let active = dishwashers.first { $0.haId == haId }?.isActive ?? false
        let interval: TimeInterval = switch (streamIsLive(now), active) {
        case (true, true): 10 * 60
        case (true, false): 30 * 60
        case (false, true): 2 * 60
        case (false, false): 5 * 60
        }
        nextPoll[haId] = now.addingTimeInterval(interval)
    }

    /// Counts a request against the daily budget, and refuses once it's gone.
    private func spend(_ now: Date) throws {
        if budgetStart.map({ now.timeIntervalSince($0) >= 86400 }) ?? true {
            budgetStart = now
            budgetUsed = 0
        }
        guard budgetUsed < Self.dailyBudget else {
            throw HomeConnectError.rateLimited(retryAfter: nil, description: "the relay has used its \(Self.dailyBudget) requests for today")
        }
        budgetUsed += 1
    }

    private struct Waiting: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    // MARK: Sign-in

    /// Picks up homeconnect.json when it appears or changes (a new sign-in), without a restart.
    private func loadCredentials() {
        let stamp = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        guard stamp != fileStamp else { return }
        let hadCredentials = credentials != nil
        fileStamp = stamp
        credentials = stamp == nil ? nil : HomeConnectCredentials.load(from: file)
        guard credentials != nil else {
            if hadCredentials { stopStream() }
            return
        }
        Log.info("Home Connect: using the sign-in in \(file.path)")
        // A new sign-in starts clean: no backoff, a new stream, a fresh list.
        retryAt = nil
        failures = 0
        listFetchedAt = nil
        stopStream()
    }

    private func freshToken(now: Date) async throws -> String {
        guard let current = credentials else { throw HomeConnectError.signInExpired }
        guard current.expiresAt.timeIntervalSince(now) < Self.refreshMargin else { return current.accessToken }
        try spend(now)
        do {
            let renewed = try await HomeConnectAPI.refresh(current, http: http, now: now)
            credentials = renewed
            // The old refresh token is spent, so losing the new one means signing in again.
            do {
                try renewed.save(to: file)
            } catch {
                Log.error("Couldn't save \(file.path): \(error). The Home Connect sign-in will be lost at the next restart.")
            }
            fileStamp = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            Log.info("Home Connect: refreshed the access token")
            stopStream()  // reconnect with the new token
            return renewed.accessToken
        } catch HomeConnectError.signInExpired {
            rejectedStamp = fileStamp
            stopStream()
            throw HomeConnectError.signInExpired
        }
    }

    // MARK: Event stream

    private func streamIsLive(_ now: Date) -> Bool {
        streamHeardAt.map { now.timeIntervalSince($0) < Self.streamSilence } ?? false
    }

    private func startStream() {
        guard streamEnabled, streamTask == nil else { return }
        streamTask = Task { await runStream() }
    }

    private func stopStream() {
        streamTask?.cancel()
        streamTask = nil
        streamHeardAt = nil
    }

    /// Holds GET /api/homeappliances/events open, reconnecting with a growing pause.
    private func runStream() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Self.streamSilence
        configuration.timeoutIntervalForResource = 7 * 86400
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        var pause: TimeInterval = 30
        var lastComplaint: String?
        while !Task.isCancelled {
            let began = Date()
            do {
                guard let token = credentials?.accessToken else { return }
                try spend(began)
                var request = HomeConnectAPI.request("api/homeappliances/events", token: token, accept: "text/event-stream")
                // The stream is quiet between keep-alives; the usual 20-second limit would cut it off.
                request.timeoutInterval = Self.streamSilence
                let (bytes, response) = try await session.bytes(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 401 { credentials?.expiresAt = .distantPast }
                guard status == 200 else { throw HomeConnectError.http(status: status, key: nil, description: "event stream refused") }
                Log.info("Home Connect: event stream open")
                lastComplaint = nil
                streamHeardAt = Date()

                var parser = ServerSentEventParser()
                var line: [UInt8] = []
                for try await byte in bytes {
                    guard byte == UInt8(ascii: "\n") else { line.append(byte); continue }
                    if line.last == UInt8(ascii: "\r") { line.removeLast() }
                    if let event = parser.feed(String(decoding: line, as: UTF8.self)) { handle(event, now: Date()) }
                    line.removeAll(keepingCapacity: true)
                }
                throw URLError(.networkConnectionLost)
            } catch {
                if Task.isCancelled { return }
                let complaint = error.localizedDescription
                if complaint != lastComplaint { Log.warn("Home Connect event stream: \(complaint) (reconnecting)") }
                lastComplaint = complaint
            }
            streamHeardAt = nil
            // Without the stream, fall back to the faster poll schedule now.
            for dishwasher in dishwashers { nextPoll[dishwasher.haId] = min(nextPoll[dishwasher.haId] ?? began, Date().addingTimeInterval(120)) }
            pause = Date().timeIntervalSince(began) > 300 ? 30 : min(pause * 2, 900)
            try? await Task.sleep(for: .seconds(pause))
        }
    }

    /// One event from the stream. Internal so tests can feed events without a network.
    func handle(_ event: ServerSentEventParser.Event, now: Date) {
        streamHeardAt = now
        lastGoodAt = now
        if event.type == "KEEP-ALIVE" { return }
        if event.type == "PAIRED" || event.type == "DEPAIRED" {
            listFetchedAt = nil
            return
        }
        let json = (try? JSONSerialization.jsonObject(with: Data(event.data.utf8))) as? [String: Any]
        let haId = json?["haId"] as? String ?? event.id
        guard let index = dishwashers.firstIndex(where: { $0.haId == haId }) else { return }

        switch event.type {
        case "CONNECTED":
            dishwashers[index].connected = true
            nextPoll[haId] = nil
        case "DISCONNECTED":
            dishwashers[index].connected = false
        default:  // STATUS, NOTIFY, EVENT
            let wasActive = dishwashers[index].isActive
            dishwashers[index].apply(HomeConnectItem.list(json?["items"]), now: now)
            // A program just started: fetch its options (time left) on the next tick.
            if dishwashers[index].isActive, !wasActive { nextPoll[haId] = nil }
        }
    }
}
