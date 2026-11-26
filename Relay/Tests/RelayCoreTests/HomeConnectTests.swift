import Foundation
import Testing
@testable import RelayCore

/// Answers Home Connect requests from a script keyed by "METHOD path", and records them.
actor FakeHomeConnect: HomeConnectHTTP {
    private var replies: [String: (status: Int, body: String)] = [:]
    private(set) var requests: [String] = []
    private(set) var bodies: [String] = []

    func reply(_ route: String, status: Int = 200, _ body: String) { replies[route] = (status, body) }

    func send(_ request: URLRequest) async throws -> HomeConnectResponse {
        let route = "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"
        requests.append(route)
        bodies.append(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
        guard let reply = replies[route] else {
            return HomeConnectResponse(status: 500, data: Data(#"{"error":{"key":"test","description":"no reply for \#(route)"}}"#.utf8))
        }
        return HomeConnectResponse(status: reply.status, data: Data(reply.body.utf8))
    }

    func drain() -> [String] {
        defer { requests = [] }
        return requests
    }
}

@Suite struct HomeConnectTests {
    let t0 = Fixture.t0
    let http = FakeHomeConnect()
    let file = Fixture.temporaryDirectory().appending(path: "homeconnect.json")

    static let list = "GET /api/homeappliances"
    static let status = "GET /api/homeappliances/HA1/status"
    static let program = "GET /api/homeappliances/HA1/programs/active"

    func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }

    func signIn(expiresIn hours: Double = 20) throws {
        try HomeConnectCredentials(
            clientID: "client", clientSecret: nil, accessToken: "access-1", refreshToken: "refresh-1",
            expiresAt: t0.addingTimeInterval(hours * 3600)
        ).save(to: file)
    }

    func appliances(connected: Bool = true) -> String {
        """
        {"data":{"homeappliances":[
          {"haId":"HA1","name":"Dishwasher","type":"Dishwasher","brand":"Bosch","connected":\(connected)},
          {"haId":"OV1","name":"Oven","type":"Oven","brand":"Bosch","connected":true}]}}
        """
    }

    func status(_ operation: String) -> String {
        #"{"data":{"status":[{"key":"BSH.Common.Status.DoorState","value":"BSH.Common.EnumType.DoorState.Closed"},"#
            + #"{"key":"BSH.Common.Status.OperationState","value":"BSH.Common.EnumType.OperationState.\#(operation)"}]}}"#
    }

    func program(remaining: Int, progress: Int) -> String {
        """
        {"data":{"key":"Dishcare.Dishwasher.Program.Eco50","options":[
          {"key":"BSH.Common.Option.RemainingProgramTime","value":\(remaining),"unit":"seconds"},
          {"key":"BSH.Common.Option.ProgramProgress","value":\(progress),"unit":"%"}]}}
        """
    }

    func event(_ type: String, _ items: String = "") -> ServerSentEventParser.Event {
        .init(type: type, data: #"{"haId":"HA1","items":[\#(items)]}"#, id: "HA1")
    }

    @Test func notSignedInMeansNoDrumsAndNoRequests() async throws {
        let source = HomeConnectSource(file: file, http: http, stream: false)
        #expect(try await source.snapshot(now: t0).drums.isEmpty)
        #expect(await source.warning() == nil)
        #expect(await http.requests.isEmpty)
    }

    @Test func runningDishwasherBecomesADrum() async throws {
        try signIn()
        await http.reply(Self.list, appliances())
        await http.reply(Self.status, status("Run"))
        await http.reply(Self.program, program(remaining: 5400, progress: 25))
        let source = HomeConnectSource(file: file, http: http, stream: false)

        let drum = try #require(try await source.snapshot(now: t0).drums.first)
        #expect(await http.drain() == [Self.list, Self.status, Self.program])
        #expect(drum.id == "hc:HA1")
        #expect(drum.kind == .dishwasher)
        #expect(drum.name == "Dishwasher")
        #expect(drum.phase == .running)
        #expect(drum.stateLabel == "Washing")
        #expect(drum.remainingMinutes == 90)
        #expect(drum.totalMinutes == 120)  // 25 % done with 90 minutes left
        #expect(drum.endDate == at(90))

        // A minute later nothing is due: answered from memory, with the same finish time.
        let later = try #require(try await source.snapshot(now: at(1)).drums.first)
        #expect(await http.drain().isEmpty)
        #expect(later.remainingMinutes == 89)
        #expect(later.endDate == at(90))
        #expect(later.startDate == drum.startDate)

        // Without the event stream, a running program is polled again after two minutes.
        await http.reply(Self.program, program(remaining: 5000, progress: 30))
        _ = try await source.snapshot(now: at(2))
        #expect(await http.drain() == [Self.status, Self.program])
    }

    @Test func idleDishwasherIsPolledSparingly() async throws {
        try signIn()
        await http.reply(Self.list, appliances())
        await http.reply(Self.status, status("Ready"))
        let source = HomeConnectSource(file: file, http: http, stream: false)
        var requests = 0
        for minute in 0..<60 {
            let drum = try #require(try await source.snapshot(now: at(Double(minute))).drums.first)
            #expect(drum.phase == .idle)
            requests += await http.drain().count
        }
        // The list once, then the status every five minutes: far inside 1,000 a day.
        #expect(requests == 13)
    }

    @Test func eventsStartAndFinishACycle() async throws {
        try signIn()
        await http.reply(Self.list, appliances())
        await http.reply(Self.status, status("Ready"))
        let source = HomeConnectSource(file: file, http: http, stream: false)
        _ = try await source.snapshot(now: t0)
        _ = await http.drain()

        // The program starts: the event marks it, and the next tick fetches the time left.
        await source.handle(event("STATUS", #"{"key":"BSH.Common.Status.OperationState","value":"BSH.Common.EnumType.OperationState.Run"}"#), now: at(1))
        await http.reply(Self.status, status("Run"))
        await http.reply(Self.program, program(remaining: 7200, progress: 0))
        var drum = try #require(try await source.snapshot(now: at(1)).drums.first)
        #expect(await http.drain() == [Self.status, Self.program])
        #expect(drum.phase == .running)
        #expect(drum.endDate == at(121))

        // The appliance revises its estimate over the stream.
        await http.reply(Self.program, program(remaining: 3000, progress: 50))
        await source.handle(event("NOTIFY", #"{"key":"BSH.Common.Option.RemainingProgramTime","value":3000,"unit":"seconds"}"#), now: at(60))
        drum = try #require(try await source.snapshot(now: at(60)).drums.first)
        #expect(drum.endDate == at(110))

        // It finishes and switches itself off before the next tick: the finish still shows once.
        await source.handle(event("EVENT", #"{"key":"BSH.Common.Event.ProgramFinished","value":"BSH.Common.EnumType.EventPresentState.Present"}"#), now: at(110))
        await source.handle(event("STATUS", #"{"key":"BSH.Common.Status.OperationState","value":"BSH.Common.EnumType.OperationState.Inactive"}"#), now: at(110.2))
        await source.handle(event("DISCONNECTED"), now: at(110.3))
        await http.reply(Self.list, appliances(connected: false))
        drum = try #require(try await source.snapshot(now: at(110.5)).drums.first)
        #expect(drum.phase == .finished)
        drum = try #require(try await source.snapshot(now: at(111.5)).drums.first)
        #expect(drum.phase == .off)
        #expect(drum.stateLabel == "Offline")
    }

    @Test func offlineDishwasherIsNotAnError() async throws {
        try signIn()
        await http.reply(Self.list, appliances())
        await http.reply(Self.status, status: 409, #"{"error":{"key":"SDK.Error.HomeAppliance.Connection.Initialization.Failed","description":"HomeAppliance is offline"}}"#)
        let source = HomeConnectSource(file: file, http: http, stream: false)
        let drum = try #require(try await source.snapshot(now: t0).drums.first)
        #expect(drum.phase == .off)
        #expect(await source.warning() == nil)

        // Back online, per the list: its status is read on the same tick.
        _ = await http.drain()
        await http.reply(Self.status, status("Ready"))
        let back = try #require(try await source.snapshot(now: at(5)).drums.first)
        #expect(await http.drain() == [Self.list, Self.status])
        #expect(back.stateLabel == "Ready")
    }

    @Test func refreshesAndSavesTheTokens() async throws {
        try signIn(expiresIn: 0.5)
        await http.reply("POST /security/oauth/token", #"{"access_token":"access-2","refresh_token":"refresh-2","expires_in":86400,"token_type":"Bearer"}"#)
        await http.reply(Self.list, appliances())
        await http.reply(Self.status, status("Ready"))
        let source = HomeConnectSource(file: file, http: http, stream: false)
        _ = try await source.snapshot(now: t0)

        #expect(await http.requests.first == "POST /security/oauth/token")
        #expect(await http.bodies.first == "client_id=client&grant_type=refresh_token&refresh_token=refresh-1")
        let saved = try #require(HomeConnectCredentials.load(from: file))
        #expect(saved.accessToken == "access-2")
        #expect(saved.refreshToken == "refresh-2")
        #expect(saved.expiresAt == t0.addingTimeInterval(86400))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func rejectedSignInIsReportedAndNotRetried() async throws {
        try signIn(expiresIn: 0)
        await http.reply("POST /security/oauth/token", status: 400, #"{"error":"invalid_grant","error_description":"invalid refresh_token"}"#)
        let source = HomeConnectSource(file: file, http: http, stream: false)
        await #expect(throws: (any Error).self) { try await source.snapshot(now: t0) }
        #expect(await source.warning()?.contains("homeconnect-login") == true)
        for minute in 1...30 { _ = try? await source.snapshot(now: at(Double(minute))) }
        #expect(await http.requests.count == 1)
    }

    @Test func errorsBackOffAndKeepTheLastState() async throws {
        try signIn()
        await http.reply(Self.list, appliances())
        await http.reply(Self.status, status("Run"))
        await http.reply(Self.program, program(remaining: 3600, progress: 50))
        let source = HomeConnectSource(file: file, http: http, stream: false)
        _ = try await source.snapshot(now: t0)
        _ = await http.drain()

        await http.reply(Self.status, status: 503, #"{"error":{"key":"503","description":"busy"}}"#)
        var requests = 0
        for minute in 2...20 {
            let drum = try #require(try await source.snapshot(now: at(Double(minute))).drums.first)
            #expect(drum.endDate == at(60))
            requests += await http.drain().count
        }
        #expect(await source.warning()?.contains("503") == true)
        #expect(requests <= 5)  // 1, 2, 4, 8 minutes apart, not every tick

        // Half an hour without an answer: stop vouching for the old state.
        await #expect(throws: (any Error).self) { try await source.snapshot(now: at(45)) }
    }

    @Test func deviceFlowSignsIn() async throws {
        await http.reply("POST /security/oauth/device_authorization", """
            {"device_code":"dev","user_code":"ABCD-1234","verification_uri":"https://api.home-connect.com/security/oauth/device_verify",
             "verification_uri_complete":"https://api.home-connect.com/security/oauth/device_verify?user_code=ABCD-1234","expires_in":300,"interval":5}
            """)
        let authorization = try await HomeConnectAPI.startDeviceFlow(clientID: "client", http: http)
        #expect(authorization.userCode == "ABCD-1234")
        #expect(await http.bodies.last == "client_id=client&scope=IdentifyAppliance%20Dishwasher-Monitor")

        await http.reply("POST /security/oauth/token", status: 400, #"{"error":"authorization_pending","error_description":"waiting"}"#)
        #expect(try await HomeConnectAPI.pollDeviceFlow(clientID: "client", clientSecret: nil, deviceCode: "dev", http: http) == .pending)
        #expect(await http.bodies.last == "client_id=client&device_code=dev&grant_type=device_code")

        await http.reply("POST /security/oauth/token", #"{"access_token":"a","refresh_token":"r","expires_in":86400}"#)
        let poll = try await HomeConnectAPI.pollDeviceFlow(clientID: "client", clientSecret: nil, deviceCode: "dev", http: http, now: t0)
        guard case .signedIn(let credentials) = poll else { Issue.record("expected tokens, got \(poll)"); return }
        #expect(credentials.refreshToken == "r")

        await http.reply("POST /security/oauth/token", status: 400, #"{"error":"access_denied"}"#)
        await #expect(throws: HomeConnectError.oauth(error: "access_denied", description: nil)) {
            try await HomeConnectAPI.pollDeviceFlow(clientID: "client", clientSecret: nil, deviceCode: "dev", http: http)
        }
    }

    @Test func parsesServerSentEvents() {
        var parser = ServerSentEventParser()
        var events: [ServerSentEventParser.Event] = []
        for line in ["event: KEEP-ALIVE", "data:", "", ": comment", "", "event: NOTIFY", #"data: {"haId":"HA1","items":[]}"#, "id: HA1", ""] {
            if let event = parser.feed(line) { events.append(event) }
        }
        #expect(events == [
            .init(type: "KEEP-ALIVE", data: "", id: ""),
            .init(type: "NOTIFY", data: #"{"haId":"HA1","items":[]}"#, id: "HA1"),
        ])
    }

    @Test func delayedStartAndPause() {
        var dishwasher = Dishwasher(info: .init(haId: "HA1", name: "", type: "Dishwasher", connected: true))
        dishwasher.apply([
            .init(key: "BSH.Common.Status.OperationState", value: .string("BSH.Common.EnumType.OperationState.DelayedStart")),
            .init(key: "BSH.Common.Option.StartInRelative", value: .number(3600)),
        ], now: t0)
        var drum = dishwasher.drum(now: at(10))
        #expect(drum.name == "Dishwasher")
        #expect(drum.phase == .scheduled)
        #expect(drum.scheduledStart == at(60))

        dishwasher.apply([
            .init(key: "BSH.Common.Status.OperationState", value: .string("BSH.Common.EnumType.OperationState.Pause")),
            .init(key: "BSH.Common.Option.RemainingProgramTime", value: .number(1800)),
        ], now: at(60))
        drum = dishwasher.drum(now: at(75))
        #expect(drum.phase == .paused)
        #expect(drum.remainingMinutes == 30)  // a paused program doesn't count down
    }
}

@Suite struct CombinedSourceTests {
    let t0 = Fixture.t0

    @Test func mergesSourcesAndSurvivesOneFailing() async throws {
        let thinq = FakeLaundrySource()
        let homeConnect = FakeLaundrySource()
        let combined = CombinedSource([("ThinQ", thinq), ("Home Connect", homeConnect)])
        let dishwasher = DrumStatus(id: "hc:HA1", kind: .dishwasher, name: "Dishwasher", state: "RUNNING",
                                    remainingMinutes: 40, totalMinutes: 120, startsInMinutes: nil, fetchedAt: t0)
        await thinq.set(Fixture.snapshot(washer: "RUNNING", washerLeft: 30, at: t0))
        await homeConnect.set(LaundrySnapshot(drums: [dishwasher], fetchedAt: t0))

        var snapshot = try await combined.snapshot(now: t0)
        #expect(snapshot.drums.map(\.kind) == [.washer, .dryer, .dishwasher])
        #expect(await combined.warning() == nil)

        // Home Connect fails: the dishwasher stays as last seen, with a warning.
        await homeConnect.fail(HomeConnectError.http(status: 503, key: nil, description: "busy"))
        snapshot = try await combined.snapshot(now: t0.addingTimeInterval(600))
        #expect(snapshot.drums.count == 3)
        #expect(await combined.warning()?.hasPrefix("Home Connect: ") == true)

        // Still failing half an hour on: the dishwasher is dropped, the laundry stays.
        snapshot = try await combined.snapshot(now: t0.addingTimeInterval(2400))
        #expect(snapshot.drums.map(\.kind) == [.washer, .dryer])

        // Everything failing is an error, as it was with ThinQ alone.
        await thinq.fail(ThinQError.http(status: 503, code: nil, message: "busy"))
        await #expect(throws: CombinedSource.AllFailed.self) { try await combined.snapshot(now: t0.addingTimeInterval(2460)) }
    }

    @Test func dishwasherDrivesTheLiveActivity() async throws {
        let source = FakeLaundrySource()
        let sender = FakePushSender()
        let stateFile = StateFile(url: Fixture.temporaryDirectory().appending(path: "state.json"))
        let relay = Relay(state: RelayState(), stateFile: stateFile, source: source, sender: sender, composer: Fixture.composer())
        await relay.upsertDevice(id: "phone", name: "iPhone", pushToStartToken: Fixture.deviceToken, now: t0)

        func dishwasher(_ state: String, left: Int? = nil, at: Date) -> LaundrySnapshot {
            LaundrySnapshot(drums: [DrumStatus(id: "hc:HA1", kind: .dishwasher, name: "Dishwasher", state: state,
                                               remainingMinutes: left, totalMinutes: left, startsInMinutes: nil, fetchedAt: at)], fetchedAt: at)
        }
        await source.set(dishwasher("RUNNING", left: 120, at: t0))
        await relay.tick(now: t0)
        var sent = await sender.drain()
        #expect(sent.first?.push.event == .start)
        #expect(sent.first?.push.alert?.title == "Dishwasher started")
        #expect(sent.first?.push.alert?.body.hasPrefix("Washing · done around") == true)

        await relay.registerActivity(deviceId: "phone", activityId: "A1", pushToken: Fixture.activityToken, now: t0)
        _ = await sender.drain()
        let end = t0.addingTimeInterval(7200)
        await source.set(dishwasher("END", at: end))
        await relay.tick(now: end)
        sent = await sender.drain()
        #expect(sent.first?.push.event == .end)
        #expect(sent.first?.push.alert?.title == "Dishwasher is done")
    }

    @Test func dishwasherIsNotAWasher() {
        #expect(DrumKind(deviceType: "DEVICE_DISH_WASHER") == .dishwasher)
        #expect(DrumKind(deviceType: "Dishwasher") == .dishwasher)
        #expect(DrumKind(deviceType: "DEVICE_WASHTOWER_DRYER") == .dryer)
        #expect(DrumKind(deviceType: "DEVICE_WASHTOWER_WASHER") == .washer)
    }
}
