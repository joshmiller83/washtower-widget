import Foundation

/// One Home Connect dishwasher as the relay last heard about it, from polls and events.
/// It turns Home Connect's state into the same `DrumStatus` a ThinQ washer produces, so
/// the Live Activity treats the dishwasher as one more drum.
struct Dishwasher: Equatable, Sendable {
    var haId: String
    var name: String
    var connected: Bool
    /// The last word of BSH.Common.Status.OperationState, e.g. "Run".
    var operation: String?
    /// Seconds left, and when the appliance said so (it counts down by itself after that).
    var remainingSeconds: Double?
    var remainingAt: Date?
    var progressPercent: Double?
    /// Seconds until a delayed start, and when the appliance said so.
    var startInSeconds: Double?
    var startInAt: Date?
    /// When this run began: reported, or worked out once from the progress.
    var runStartedAt: Date?
    /// A finish that hasn't been reported yet. A dishwasher can switch itself off right
    /// after it finishes; this keeps the "done" from getting lost between two polls.
    var pendingFinish = false

    static let runningStates: Set<String> = ["Run", "Pause", "ActionRequired", "Aborting"]

    var isRunning: Bool { operation.map(Self.runningStates.contains) ?? false }
    /// Worth polling often: a program is running or waiting to start.
    var isActive: Bool { connected && (isRunning || operation == "DelayedStart") }

    init(info: HomeConnectApplianceInfo) {
        haId = info.haId
        name = info.name
        connected = info.connected
    }

    mutating func apply(_ items: [HomeConnectItem], now: Date) {
        for item in items {
            switch item.key {
            case "BSH.Common.Status.OperationState":
                guard let value = item.value.string?.split(separator: ".").last.map(String.init) else { continue }
                let wasRunning = isRunning
                operation = value
                if value == "Finished" { pendingFinish = true }
                if isRunning {
                    if !wasRunning { runStartedAt = nil; pendingFinish = false }
                } else {
                    runStartedAt = nil
                    remainingSeconds = nil
                    remainingAt = nil
                    progressPercent = nil
                }
                if value != "DelayedStart" { startInSeconds = nil; startInAt = nil }
            case "BSH.Common.Option.RemainingProgramTime":
                guard let seconds = item.value.number else { continue }
                remainingSeconds = seconds
                remainingAt = now
            case "BSH.Common.Option.ProgramProgress":
                progressPercent = item.value.number
            case "BSH.Common.Option.ElapsedProgramTime":
                if let seconds = item.value.number { runStartedAt = now.addingTimeInterval(-seconds) }
            case "BSH.Common.Option.StartInRelative":
                guard let seconds = item.value.number else { continue }
                startInSeconds = seconds
                startInAt = now
            case "BSH.Common.Event.ProgramFinished":
                if item.value.string?.hasSuffix(".Present") == true { pendingFinish = true }
            default:
                continue
            }
        }
    }

    /// The dishwasher as a drum. Reporting a finish uses it up, hence `mutating`.
    mutating func drum(now: Date) -> DrumStatus {
        var state: String
        switch (connected, operation) {
        case (false, _): state = "OFFLINE"
        case (true, "Inactive"): state = "POWER_OFF"
        case (true, "Ready"), (true, nil): state = "INITIAL"
        case (true, "DelayedStart"): state = "RESERVED"
        case (true, "Run"): state = "RUNNING"
        case (true, "Pause"): state = "PAUSE"
        case (true, "ActionRequired"): state = "ACTION_REQUIRED"
        case (true, "Finished"): state = "END"
        case (true, "Error"): state = "ERROR"
        case (true, let other?): state = other.uppercased()
        }
        if pendingFinish, !isActive {
            state = "END"
            pendingFinish = false
        }

        var remaining: Int?
        var total: Int?
        if connected, isRunning, let seconds = remainingSeconds, let at = remainingAt {
            // Only a running program counts down; a paused one keeps its time.
            let left = operation == "Run" ? max(0, seconds - now.timeIntervalSince(at)) : seconds
            let minutes = Int((left / 60).rounded())
            remaining = minutes
            if runStartedAt == nil {
                if let progress = progressPercent, progress > 0, progress < 100 {
                    let elapsedThen = seconds * progress / (100 - progress)
                    runStartedAt = at.addingTimeInterval(-elapsedThen)
                } else {
                    runStartedAt = at
                }
            }
            if let start = runStartedAt {
                total = minutes + max(0, Int((now.timeIntervalSince(start) / 60).rounded()))
            }
        }

        var startsIn: Int?
        if connected, operation == "DelayedStart", let seconds = startInSeconds, let at = startInAt {
            let left = max(0, seconds - now.timeIntervalSince(at))
            startsIn = left > 0 ? max(1, Int((left / 60).rounded())) : 0
        }

        return DrumStatus(
            id: "hc:\(haId)", kind: .dishwasher, name: name.isEmpty ? DrumKind.dishwasher.defaultName : name,
            state: state, remainingMinutes: remaining, totalMinutes: total, startsInMinutes: startsIn, fetchedAt: now)
    }
}
