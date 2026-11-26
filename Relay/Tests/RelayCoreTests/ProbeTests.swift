import Foundation
import Testing
@testable import RelayCore

/// Builds an H5198 advertisement: company id, header with the group byte, then
/// (reading, high alarm, low alarm) per slot in hundredths of a degree Celsius.
private func advertisement(group: UInt8, flags: UInt8 = 0xC0, _ slots: [(Int16, Int16)]) -> String {
    var bytes: [UInt8] = [0x38, 0x1d, 0x14, 0x41, 0x00, 0x02, 0x01, 0xc5, flags | group, 0x80]
    for (reading, target) in slots {
        for value in [reading, target, -1] {
            bytes.append(UInt8(truncatingIfNeeded: value >> 8))
            bytes.append(UInt8(truncatingIfNeeded: value))
        }
    }
    return Hex.encode(bytes)
}

private func decoded(group: UInt8, flags: UInt8 = 0xC0, _ slots: [(Int16, Int16)]) -> ProbePacket? {
    Data(hex: advertisement(group: group, flags: flags, slots)).flatMap(ProbePacket.init(manufacturerData:))
}

private func celsius(_ fahrenheit: Double) -> Int16 { Int16(((fahrenheit - 32) * 5 / 9 * 100).rounded()) }

@Suite struct ProbePacketTests {
    @Test func decodesARealAdvertisement() throws {
        // Heard from Josh's thermometer: probes 3 and 4, both heading for 154 °F.
        let data = try #require(Data(hex: "381d1441000201c5c28011941a7affff13241a7affff"))
        let packet = try #require(ProbePacket(manufacturerData: data))
        #expect(packet.group == 2)
        #expect(packet.readings.map(\.probe) == [3, 4])
        #expect(packet.readings[0].temperature == 113)
        let second = try #require(packet.readings[1].temperature)
        #expect(abs(second - 120.2) < 0.001)
        #expect(packet.readings.map { $0.target.map { Int($0.rounded()) } } == [154, 154])
    }

    @Test func numbersProbesByGroupWhateverTheGroupSize() throws {
        // A first group of two.
        let two = try #require(decoded(group: 1, [(2000, 7000), (2100, 7000)]))
        #expect(two.readings.map(\.probe) == [1, 2])
        // A third group: a base with more sockets than the one this was written against.
        let third = try #require(decoded(group: 3, [(2000, 7000), (2100, 7000)]))
        #expect(third.readings.map(\.probe) == [5, 6])
        // One probe per packet, and three per packet.
        let single = try #require(decoded(group: 4, [(2000, 7000)]))
        #expect(single.readings.map(\.probe) == [4])
        let three = try #require(decoded(group: 2, [(1, 1), (2, 2), (3, 3)]))
        #expect(three.readings.map(\.probe) == [4, 5, 6])
    }

    @Test func flagBitsDoNotChangeWhichProbesTheseAre() throws {
        // Seen on the real unit as probes neared their targets: 0x21, which a wider
        // mask read as "group 33" and showed as probes 65 and 66.
        for flags: UInt8 in [0x00, 0x20, 0x40, 0x60, 0x80, 0xA0, 0xC0, 0xE0, 0x10, 0xF0] {
            let first = try #require(decoded(group: 1, flags: flags, [(2000, 7000), (2100, 7000)]))
            #expect(first.readings.map(\.probe) == [1, 2])
            let second = try #require(decoded(group: 2, flags: flags, [(2000, 7000), (2100, 7000)]))
            #expect(second.readings.map(\.probe) == [3, 4])
        }
    }

    @Test func emptySocketsAndUnsetTargetsAreNil() throws {
        let packet = try #require(decoded(group: 1, [(-1, 7000), (2500, -1)]))
        #expect(packet.readings[0].temperature == nil)
        #expect(packet.readings[1].temperature == 77)
        #expect(packet.readings[1].target == nil)
    }

    @Test func rejectsWhatIsNotAThermometerPacket() {
        #expect(ProbePacket(manufacturerData: Data([0x4c, 0x00, 0x10, 0x05])) == nil)
        #expect(ProbePacket(manufacturerData: Data()) == nil)
        #expect(Data(hex: "zz") == nil)
        // Group 0 doesn't exist.
        #expect(decoded(group: 0, flags: 0, [(2000, 7000)]) == nil)
    }
}

@Suite struct ProbeTrackerTests {
    let t0 = Fixture.t0

    /// A probe climbing `rate` °F a minute from `start`, read every 30 s for `minutes`.
    func climb(from start: Double, rate: Double, target: Double?, minutes: Double) -> (ProbeTracker, Date) {
        var tracker = ProbeTracker(number: 1, temperature: start, target: target, now: t0)
        var now = t0
        for step in 1...Int(minutes * 2) {
            now = t0.addingTimeInterval(Double(step) * 30)
            tracker.update(temperature: start + rate * Double(step) / 2, target: target, now: now)
        }
        return (tracker, now)
    }

    @Test func noFinishTimeUntilThereIsARate() {
        let (tracker, now) = climb(from: 50, rate: 1, target: 165, minutes: 2)
        #expect(tracker.estimate == nil)
        let drum = tracker.drum(id: "p", name: "Probe 1", now: now)
        #expect(drum.phase == .running)
        #expect(drum.endDate == nil)
        #expect(drum.temperature == 52)
        #expect(drum.targetTemperature == 165)
    }

    @Test func estimatesFromTheClimb() throws {
        // 1 °F a minute, at 60 after ten minutes: 105 minutes to 165.
        let (tracker, now) = climb(from: 50, rate: 1, target: 165, minutes: 10)
        let estimate = try #require(tracker.estimate)
        #expect(abs(estimate.timeIntervalSince(now) - 105 * 60) < 120)
        let drum = tracker.drum(id: "p", name: "Probe 1", now: now)
        let remaining = try #require(drum.remainingMinutes)
        #expect(abs(remaining - 105) <= 2)
        #expect(drum.totalMinutes == remaining + 10)
    }

    @Test func holdsTheFinishTimeAgainstSmallWobbles() throws {
        var (tracker, now) = climb(from: 50, rate: 1, target: 165, minutes: 10)
        let first = try #require(tracker.estimate)
        // A slightly slow minute moves the fresh estimate a little; the shown one stays.
        now = now.addingTimeInterval(60)
        tracker.update(temperature: 60.9, target: 165, now: now)
        #expect(tracker.estimate == first)
    }

    @Test func noFinishTimeWhenNotClimbing() {
        let (tracker, _) = climb(from: 120, rate: 0, target: 165, minutes: 10)
        #expect(tracker.estimate == nil)
        let (falling, _) = climb(from: 120, rate: -0.5, target: 165, minutes: 10)
        #expect(falling.estimate == nil)
    }

    @Test func doneStaysDoneWhileTheMeatRests() {
        var (tracker, now) = climb(from: 150, rate: 2, target: 165, minutes: 8)
        #expect(tracker.done)
        #expect(tracker.drum(id: "p", name: "Probe 1", now: now).phase == .finished)
        // Pulled out of the oven: the reading falls back under the target.
        now = now.addingTimeInterval(600)
        tracker.update(temperature: 140, target: 165, now: now)
        #expect(tracker.done)
        // A new target starts over.
        tracker.update(temperature: 140, target: 180, now: now.addingTimeInterval(30))
        #expect(!tracker.done)
        #expect(tracker.drum(id: "p", name: "Probe 1", now: now).phase == .running)
    }

    @Test func movingAProbeStartsTheReckoningAgain() throws {
        // Climbing steadily with a finish time, then moved to a cooler spot.
        var (tracker, now) = climb(from: 120, rate: 1, target: 165, minutes: 10)
        #expect(tracker.estimate != nil)
        now = now.addingTimeInterval(30)
        tracker.update(temperature: 121, target: 165, now: now)
        #expect(tracker.estimate == nil)
        #expect(tracker.drum(id: "p", name: "Probe 1", now: now).phase == .running)
        // The old climb is forgotten: a finish time comes back from the new spot's own.
        for step in 1...8 {
            now = now.addingTimeInterval(30)
            tracker.update(temperature: 121 + Double(step) * 0.25, target: 165, now: now)
        }
        let estimate = try #require(tracker.estimate)
        #expect(abs(estimate.timeIntervalSince(now) - 84 * 60) < 6 * 60)
    }

    @Test func aDoneProbeMovedSomewhereCoolerIsCookingAgain() {
        var (tracker, now) = climb(from: 150, rate: 2, target: 165, minutes: 8)
        #expect(tracker.done)
        // Moved: within a minute it reads well under the target.
        now = now.addingTimeInterval(30)
        tracker.update(temperature: 163, target: 165, now: now)
        #expect(!tracker.done)
        #expect(tracker.drum(id: "p", name: "Probe 1", now: now).phase == .running)
        // And it can finish again.
        for step in 1...10 {
            now = now.addingTimeInterval(30)
            tracker.update(temperature: 163 + Double(step) * 0.5, target: 165, now: now)
        }
        #expect(tracker.done)
    }

    @Test func aProbePulledOutCoolsOffInsteadOfCooking() {
        // Done, then out of the meat: a sudden drop, and it keeps falling.
        var (tracker, now) = climb(from: 150, rate: 2, target: 165, minutes: 8)
        var temperature = 150.0
        for _ in 1...10 {
            now = now.addingTimeInterval(30)
            temperature -= 4
            tracker.update(temperature: temperature, target: 165, now: now)
        }
        let drum = tracker.drum(id: "p", name: "Probe 1", now: now)
        #expect(drum.phase == .idle)
        #expect(!drum.isActive)
        #expect(drum.stateLabel == "Cooling")
        #expect(drum.endDate == nil)
    }

    @Test func aSlowFallOrAGapInSignalIsNotAMove() {
        var (tracker, now) = climb(from: 150, rate: 2, target: 165, minutes: 8)
        // Resting: a degree a minute downwards. Still done.
        for step in 1...6 {
            now = now.addingTimeInterval(60)
            tracker.update(temperature: 166 - Double(step), target: 165, now: now)
        }
        #expect(tracker.done)
        // Ten minutes of silence, then a much lower reading: no way to know how it got there.
        now = now.addingTimeInterval(600)
        tracker.update(temperature: 140, target: 165, now: now)
        #expect(tracker.done)
    }

    @Test func noTargetIsIdle() {
        let (tracker, now) = climb(from: 70, rate: 1, target: nil, minutes: 10)
        let drum = tracker.drum(id: "p", name: "Probe 1", now: now)
        #expect(drum.phase == .idle)
        #expect(!drum.isActive)
        #expect(drum.stateLabel == "No target")
    }
}

@Suite struct ProbeSourceTests {
    let t0 = Fixture.t0

    func ad(_ device: String = "A", group: UInt8, _ slots: [(Int16, Int16)]) -> ProbeSource.Advertisement {
        .init(device: device, name: nil, data: advertisement(group: group, slots), rssi: -70)
    }

    @Test func anyNumberOfProbes() async {
        Log.mute()
        let source = ProbeSource()
        // Nothing heard: no drums, no error.
        #expect(await source.snapshot(now: t0).drums.isEmpty)

        // One group, one of its sockets empty: a single probe.
        await source.ingest([ad(group: 1, [(celsius(100), celsius(165)), (-1, -1)])], now: t0)
        #expect(await source.snapshot(now: t0).drums.map(\.name) == ["Probe 1"])

        // The second group shows up with one probe; then a third group.
        await source.ingest([ad(group: 2, [(-1, -1), (celsius(90), -1)]), ad(group: 3, [(celsius(80), celsius(150)), (-1, -1)])], now: t0)
        let drums = await source.snapshot(now: t0).drums
        #expect(drums.map(\.name) == ["Probe 1", "Probe 4", "Probe 5"])
        #expect(drums.map(\.phase) == [.running, .idle, .running])
        #expect(drums.allSatisfy { $0.kind == .probe })
    }

    @Test func unpluggingRemovesAProbe() async {
        Log.mute()
        let source = ProbeSource()
        await source.ingest([ad(group: 1, [(celsius(100), celsius(165)), (celsius(101), celsius(165))])], now: t0)
        await source.ingest([ad(group: 1, [(celsius(100), celsius(165)), (-1, celsius(165))])], now: t0.addingTimeInterval(30))
        #expect(await source.snapshot(now: t0.addingTimeInterval(30)).drums.map(\.name) == ["Probe 1"])
    }

    @Test func warnsThenForgetsWhenTheThermometerGoesQuiet() async {
        Log.mute()
        let source = ProbeSource()
        await source.ingest([ad(group: 1, [(celsius(100), celsius(165))])], now: t0)
        _ = await source.snapshot(now: t0.addingTimeInterval(60))
        #expect(await source.warning() == nil)
        #expect(await source.snapshot(now: t0.addingTimeInterval(4 * 60)).drums.count == 1)
        #expect(await source.warning()?.contains("No signal") == true)
        #expect(await source.snapshot(now: t0.addingTimeInterval(11 * 60)).drums.isEmpty)
        #expect(await source.warning() == nil)
    }

    @Test func twoThermometersAreToldApart() async {
        Log.mute()
        let source = ProbeSource()
        await source.ingest([ad("A", group: 1, [(celsius(100), -1)]), ad("B", group: 1, [(celsius(90), -1)])], now: t0)
        let drums = await source.snapshot(now: t0).drums
        #expect(drums.map(\.name) == ["Probe 1 (1)", "Probe 1 (2)"])
        #expect(Set(drums.map(\.id)).count == 2)
    }

    @Test func ignoresOtherAdvertisements() async {
        Log.mute()
        let source = ProbeSource()
        let understood = await source.ingest([.init(device: "X", name: "Speaker", data: "4c001005", rssi: nil), .init(device: "Y", name: nil, data: "nope", rssi: nil)], now: t0)
        #expect(understood == 0)
        #expect(await source.snapshot(now: t0).drums.isEmpty)
    }
}

@Suite struct ProbeRelayTests {
    let t0 = Fixture.t0

    func probe(_ temperature: Double, target: Double? = 165, state: String = "RUNNING", remaining: Int? = nil) -> DrumStatus {
        DrumStatus(id: "probe:A:1", kind: .probe, name: "Probe 1", state: state, remainingMinutes: remaining,
                   totalMinutes: remaining, startsInMinutes: nil, fetchedAt: t0, temperature: temperature, targetTemperature: target)
    }

    func state(_ drum: DrumStatus) -> LaundryActivityState {
        LaundryActivityState(snapshot: LaundrySnapshot(drums: [drum], fetchedAt: t0))
    }

    @Test func aCookingProbeIsAnActiveDrumWithTemperatures() {
        let cooking = state(probe(112.6, remaining: 40))
        #expect(cooking.isActive)
        #expect(cooking.drums[0].temperature == 113)
        #expect(cooking.drums[0].target == 165)
        #expect(cooking.drums[0].label == "Cooking")
        #expect(!state(probe(72, target: nil, state: "INITIAL")).isActive)
    }

    @Test func aDegreeIsNotNewsButTwoAre() {
        let base = state(probe(113))
        #expect(!state(probe(114)).differsVisibly(from: base))
        #expect(state(probe(115)).differsVisibly(from: base))
        #expect(state(probe(113, target: 170)).differsVisibly(from: base))
    }

    @Test func finishTimeDriftIsLooserForProbes() {
        let base = state(probe(113, remaining: 60))
        #expect(!state(probe(113, remaining: 64)).differsVisibly(from: base))
        #expect(state(probe(113, remaining: 66)).differsVisibly(from: base))
    }

    @Test func alertsSayWhatWasReached() throws {
        let composer = Fixture.composer()
        let cooking = state(probe(160, remaining: 5))
        let done = state(probe(165.2, state: "END"))
        let alert = try #require(composer.doneAlert(done.drumsFinished(since: cooking), now: t0))
        #expect(alert.title == "Probe 1 is done")
        #expect(alert.body.hasPrefix("Reached 165° at "))
        #expect(composer.summary(cooking.drums[0]).hasPrefix("160° of 165° · done around "))
        #expect(composer.summary(state(probe(120)).drums[0]) == "120° of 165°")
        #expect(composer.summary(done.drums[0]) == "Reached 165° (now 165°)")
        #expect(composer.summary(state(probe(72, target: nil, state: "INITIAL")).drums[0]) == "72°")
    }

    @Test func readingsArriveThroughTheAPI() async throws {
        let directory = Fixture.temporaryDirectory()
        let probes = ProbeSource()
        let relay = Relay(state: RelayState(), stateFile: StateFile(url: directory.appending(path: "state.json")),
                          source: CombinedSource([("Meat thermometer", probes)]), sender: nil, composer: Fixture.composer())
        let api = RelayAPI(relay: relay, key: "secret", probes: probes)
        let body = #"{"advertisements":[{"device":"A","name":"GVH5198","data":"381d1441000201c5c28011941a7affff13241a7affff","rssi":-73}]}"#
        func post(_ key: String?) async -> HTTPResponse {
            var head = "POST /v1/probes HTTP/1.1\r\nContent-Length: \(body.utf8.count)\r\n"
            if let key { head += "Authorization: Bearer \(key)\r\n" }
            guard case .complete(let request) = HTTPRequestParser.parse(Data((head + "\r\n" + body).utf8)) else {
                return .error(500, "test request didn't parse")
            }
            return await api.handle(request)
        }
        #expect(await post(nil).status == 401)
        #expect(await post("secret").status == 200)

        await relay.tick()
        let drums = try #require(await relay.state.lastState).drums
        #expect(drums.map(\.name) == ["Probe 3", "Probe 4"])
        #expect(drums.map(\.temperature) == [113, 120])
        #expect(await relay.state.session.active)
    }

    @Test func labelsRenameADrumUntilItHasBeenGoneAWhile() async throws {
        let directory = Fixture.temporaryDirectory()
        let source = FakeLaundrySource()
        let stateFile = StateFile(url: directory.appending(path: "state.json"))
        let relay = Relay(state: RelayState(), stateFile: stateFile, source: source, sender: nil, composer: Fixture.composer())
        let api = RelayAPI(relay: relay, key: "secret")
        await source.set(LaundrySnapshot(drums: [probe(120)], fetchedAt: t0))
        await relay.tick(now: t0)

        func put(_ body: String) async -> Int {
            let head = "PUT /v1/drums/probe:A:1/label HTTP/1.1\r\nAuthorization: Bearer secret\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
            guard case .complete(let request) = HTTPRequestParser.parse(Data((head + body).utf8)) else { return 0 }
            return await api.handle(request).status
        }
        #expect(await put(#"{"name":" Turkey breast ","icon":"🦃"}"#) == 200)
        var drum = try #require(await relay.state.lastState?.drums.first)
        #expect(drum.name == "Turkey breast")
        #expect(drum.icon == "🦃")
        // It is saved, and it survives the probe dropping out for a while.
        #expect(try stateFile.load().labels?["probe:A:1"]?.name == "Turkey breast")
        await source.set(LaundrySnapshot(drums: [], fetchedAt: t0))
        await relay.tick(now: t0.addingTimeInterval(3600))
        await source.set(LaundrySnapshot(drums: [probe(130)], fetchedAt: t0))
        await relay.tick(now: t0.addingTimeInterval(2 * 3600))
        #expect(await relay.state.lastState?.drums.first?.name == "Turkey breast")

        // An icon alone keeps the drum's own name; an empty body takes the label off.
        #expect(await put(#"{"icon":"🥩"}"#) == 200)
        drum = try #require(await relay.state.lastState?.drums.first)
        #expect(drum.name == "Probe 1")
        #expect(drum.icon == "🥩")
        #expect(await put("{}") == 200)
        #expect(await relay.state.lastState?.drums.first?.icon == nil)
        #expect(await put(#"{"name":"\#(String(repeating: "x", count: 41))"}"#) == 400)

        // Gone for longer than a cook: the label goes too.
        #expect(await put(#"{"name":"Ribs"}"#) == 200)
        await source.set(LaundrySnapshot(drums: [], fetchedAt: t0))
        await relay.tick(now: Date().addingTimeInterval(60))
        await source.set(LaundrySnapshot(drums: [probe(70)], fetchedAt: t0))
        await relay.tick(now: Date().addingTimeInterval(7 * 3600))
        #expect(await relay.state.lastState?.drums.first?.name == "Probe 1")
    }

    @Test func aStateFileFromBeforeLabelsStillLoads() throws {
        let directory = Fixture.temporaryDirectory()
        let url = directory.appending(path: "state.json")
        try Data(#"{"devices":{},"session":{"active":false,"activities":[]}}"#.utf8).write(to: url)
        #expect(try StateFile(url: url).load().labels == nil)
    }

    @Test func aNewNameOrIconIsNews() {
        let base = state(probe(113))
        var renamed = base
        renamed.drums[0].name = "Turkey"
        #expect(renamed.differsVisibly(from: base))
        var iconed = base
        iconed.drums[0].icon = "🦃"
        #expect(iconed.differsVisibly(from: base))
    }
}
