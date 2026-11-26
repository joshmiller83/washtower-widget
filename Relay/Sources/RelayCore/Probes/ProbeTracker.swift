import Foundation

/// One meat probe over time: its readings, whether it has reached its target, and a
/// guess at when it will. The thermometer's own estimate isn't in what it broadcasts,
/// so this one comes from how fast the reading has been climbing.
struct ProbeTracker: Equatable, Sendable {
    struct Sample: Equatable, Sendable {
        var at: Date
        var temperature: Double
    }

    /// Readings older than this are forgotten.
    static let history: TimeInterval = 20 * 60
    /// Keep at most one reading per this long.
    static let sampleSpacing: TimeInterval = 20
    /// The stretch of readings the climb rate is measured over, and the least of it
    /// that makes a rate worth trusting.
    static let rateWindow: TimeInterval = 15 * 60
    static let minimumSpan: TimeInterval = 4 * 60
    static let minimumSamples = 4
    /// Slower than this (°F per minute) and there is no honest finish time.
    static let minimumRate = 0.05
    static let longestEstimate: TimeInterval = 12 * 3600

    var number: Int
    var temperature: Double
    var target: Double?
    var lastHeard: Date
    private(set) var samples: [Sample] = []
    /// When this probe started towards its current target.
    private(set) var startedAt: Date?
    /// Reached the target. Stays set if the reading falls again (meat resting, probe
    /// pulled out) until the target changes or the probe goes away.
    private(set) var done = false
    /// The finish time being shown. Held steady against small wobbles in the rate.
    private(set) var estimate: Date?

    init(number: Int, temperature: Double, target: Double?, now: Date) {
        self.number = number
        self.temperature = temperature
        self.target = target
        lastHeard = now
        apply(temperature: temperature, target: target, now: now)
    }

    mutating func update(temperature: Double, target: Double?, now: Date) {
        let targetMoved: Bool
        switch (self.target, target) {
        case let (old?, new?): targetMoved = abs(old - new) >= 0.5
        case (nil, nil): targetMoved = false
        default: targetMoved = true
        }
        if targetMoved {
            done = false
            startedAt = nil
            estimate = nil
        }
        apply(temperature: temperature, target: target, now: now)
    }

    private mutating func apply(temperature: Double, target: Double?, now: Date) {
        self.temperature = temperature
        self.target = target
        lastHeard = now
        if samples.last.map({ now.timeIntervalSince($0.at) >= Self.sampleSpacing }) ?? true {
            samples.append(Sample(at: now, temperature: temperature))
        }
        samples.removeAll { now.timeIntervalSince($0.at) > Self.history }

        guard let target else {
            done = false
            startedAt = nil
            estimate = nil
            return
        }
        guard !done else { return }
        if temperature >= target {
            done = true
            estimate = nil
            return
        }
        if startedAt == nil { startedAt = now }
        refreshEstimate(target: target, now: now)
    }

    /// °F per minute over the last quarter hour, by least squares. Nil without enough readings.
    func rate(now: Date) -> Double? {
        let recent = samples.filter { now.timeIntervalSince($0.at) <= Self.rateWindow }
        guard recent.count >= Self.minimumSamples, let first = recent.first, let last = recent.last,
              last.at.timeIntervalSince(first.at) >= Self.minimumSpan else { return nil }
        let xs = recent.map { $0.at.timeIntervalSince(first.at) / 60 }
        let ys = recent.map(\.temperature)
        let meanX = xs.reduce(0, +) / Double(xs.count)
        let meanY = ys.reduce(0, +) / Double(ys.count)
        let spread = xs.reduce(0) { $0 + ($1 - meanX) * ($1 - meanX) }
        guard spread > 0 else { return nil }
        return zip(xs, ys).reduce(0) { $0 + ($1.0 - meanX) * ($1.1 - meanY) } / spread
    }

    private mutating func refreshEstimate(target: Double, now: Date) {
        guard let rate = rate(now: now) else {
            // Not enough readings yet: keep a finish time only while it is still ahead.
            if let estimate, estimate <= now { self.estimate = nil }
            return
        }
        guard rate >= Self.minimumRate else {
            estimate = nil  // not climbing: no honest finish time
            return
        }
        let left = (target - temperature) / rate * 60
        guard left <= Self.longestEstimate else {
            estimate = nil
            return
        }
        let fresh = now.addingTimeInterval(left)
        if let estimate, estimate > now.addingTimeInterval(60),
           abs(fresh.timeIntervalSince(estimate)) <= max(120, left * 0.1) {
            return  // close enough to what is showing
        }
        estimate = fresh
    }

    /// The probe as a drum: "running" while it climbs to a target, "finished" once there.
    func drum(id: String, name: String, now: Date) -> DrumStatus {
        var remaining: Int?
        var total: Int?
        if !done, target != nil, let estimate {
            let minutes = max(1, Int((estimate.timeIntervalSince(now) / 60).rounded()))
            remaining = minutes
            total = minutes + max(0, Int((now.timeIntervalSince(startedAt ?? now) / 60).rounded()))
        }
        return DrumStatus(
            id: id, kind: .probe, name: name,
            state: done ? "END" : target == nil ? "INITIAL" : "RUNNING",
            remainingMinutes: remaining, totalMinutes: total, startsInMinutes: nil, fetchedAt: now,
            temperature: temperature, targetTemperature: target)
    }
}
