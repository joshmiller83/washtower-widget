import SwiftUI

/// Live countdown for a running drum, or a short status otherwise. Used by the app and the Live Activity.
struct DrumCountdown: View {
    let drum: LaundryActivityState.Drum
    var font: Font = .title2
    /// Timer text reserves room for its widest value, so say which edge it hugs.
    var alignment: TextAlignment = .trailing

    var body: some View {
        Group {
            if let start = drum.startDate, let end = drum.endDate, end > .now {
                Text(timerInterval: min(start, end)...end, countsDown: true)
                    .multilineTextAlignment(alignment)
            } else if drum.phase == .running, drum.endDate != nil {
                Text("0:00")
            } else if drum.phase == .paused, let minutes = drum.pausedMinutes {
                Text(String(format: "%d:%02d", minutes / 60, minutes % 60))
                    .foregroundStyle(.secondary)
            } else if drum.phase == .finished {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            } else if let temperature = drum.temperature {
                // A probe with no finish time yet (or no target): its reading.
                Text("\(temperature)°").foregroundStyle(drum.isActive ? .primary : .secondary)
            } else {
                Text(drum.label).foregroundStyle(.secondary)
            }
        }
        .font(font.monospacedDigit().weight(.semibold))
    }
}

/// A thin progress bar that animates on its own while the timer runs.
struct DrumProgressBar: View {
    let drum: LaundryActivityState.Drum

    var body: some View {
        Group {
            if let start = drum.startDate, let end = drum.endDate, end > .now {
                ProgressView(timerInterval: min(start, end)...end, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
            } else {
                ProgressView(value: drum.phase == .finished || drum.endDate != nil ? 1.0 : 0.0)
            }
        }
        .progressViewStyle(.linear)
        .tint(drum.kind.tint)
    }
}

/// "Rinsing · done 8:45 PM", "Starts 7:30 PM", "Paused", "Done".
struct DrumCaption: View {
    let drum: LaundryActivityState.Drum
    /// Drops "done" for tight spots like the expanded Dynamic Island.
    var compact = false

    var body: some View {
        if drum.kind == .probe, let temperature = drum.temperature {
            ProbeCaption(drum: drum, temperature: temperature, compact: compact)
        } else if let end = drum.endDate, end > .now {
            Text(compact ? "\(drum.label) · \(Text(end, style: .time))" : "\(drum.label) · done \(Text(end, style: .time))")
        } else if drum.phase == .running, drum.endDate != nil {
            Text("Finishing…")
        } else if let start = drum.scheduledStart {
            Text("Starts \(Text(start, style: .time))")
        } else {
            Text(drum.label)
        }
    }
}

/// Icon, name, caption, countdown and progress for one drum.
struct DrumRow: View {
    let drum: LaundryActivityState.Drum
    var countdownFont: Font = .title2
    /// Off where rows are tight: three appliances on the Lock Screen.
    var showsProgress = true

    var body: some View {
        VStack(spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                DrumIcon(drum: drum)
                    .font(.title3)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(drum.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    DrumCaption(drum: drum)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if drum.kind == .probe, drum.temperature != nil {
                    ProbeReadout(drum: drum, font: countdownFont)
                } else {
                    DrumCountdown(drum: drum, font: countdownFont)
                        .frame(maxWidth: 110, alignment: .trailing)
                }
            }
            if showsProgress, drum.isActive || drum.phase == .finished {
                DrumProgressBar(drum: drum)
            }
        }
    }
}

/// The drum's icon: the emoji its owner picked, or the symbol for its kind.
struct DrumIcon: View {
    let drum: LaundryActivityState.Drum

    var body: some View {
        if let icon = drum.icon, !icon.isEmpty {
            Text(icon)
        } else {
            Image(systemName: drum.kind.symbol)
                .foregroundStyle(drum.isActive ? drum.kind.tint : .secondary)
        }
    }
}

/// A probe's caption: "Target 154° · done 1:15 PM", "Target 154°", "Reached 154°", "No target".
/// The reading itself is in the readout next to it.
struct ProbeCaption: View {
    let drum: LaundryActivityState.Drum
    let temperature: Int
    var compact = false

    var body: some View {
        if let target = drum.target {
            if drum.phase == .finished {
                Text("Reached \(target)°")
            } else if !drum.isActive {
                // Losing heat instead of heading for the target.
                Text("\(drum.label) · target \(target)°")
            } else if let end = drum.endDate, end > .now, !compact {
                Text("Target \(target)° · done \(Text(end, style: .time))")
            } else {
                Text("Target \(target)°")
            }
        } else {
            Text("No target")
        }
    }
}

/// A probe's numbers: always the reading, with the countdown under it once there is one.
struct ProbeReadout: View {
    let drum: LaundryActivityState.Drum
    var font: Font = .title2
    var alignment: HorizontalAlignment = .trailing

    var body: some View {
        VStack(alignment: alignment, spacing: 0) {
            HStack(spacing: 4) {
                if drum.phase == .finished {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.subheadline)
                }
                Text(drum.temperature.map { "\($0)°" } ?? "–")
                    .font(font.monospacedDigit().weight(.semibold))
                    .foregroundStyle(drum.isActive || drum.phase == .finished ? .primary : .secondary)
            }
            if let start = drum.startDate, let end = drum.endDate, end > .now {
                Text(timerInterval: min(start, end)...end, countsDown: true)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(alignment == .leading ? .leading : .trailing)
                    .frame(maxWidth: 70, alignment: alignment == .leading ? .leading : .trailing)
            }
        }
        .lineLimit(1)
    }
}

/// One probe in a small space, for when several share the Lock Screen: icon, name,
/// reading and target, and the countdown when there is one. Lays out the same whether
/// there is one of these in a row or four.
struct ProbeCell: View {
    let drum: LaundryActivityState.Drum
    /// Stacks everything in a column: four across.
    var narrow = false

    /// "Probe 3" is just "3" where room is short; a name someone chose stays whole.
    private var shortName: String {
        drum.name.hasPrefix("Probe ") ? String(drum.name.dropFirst("Probe ".count)) : drum.name
    }

    var body: some View {
        if narrow {
            VStack(spacing: 1) {
                HStack(spacing: 2) {
                    DrumIcon(drum: drum).imageScale(.small)
                    Text(shortName).fontWeight(.bold)
                }
                .font(.caption2)
                .lineLimit(1)
                reading.font(.callout.monospacedDigit().weight(.semibold))
                trailing(font: .caption2)
            }
            .frame(maxWidth: .infinity)
        } else {
            HStack(spacing: 6) {
                DrumIcon(drum: drum).font(.body).frame(width: 22)
                VStack(alignment: .leading, spacing: 0) {
                    Text(drum.name).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        reading.font(.callout.monospacedDigit().weight(.semibold))
                        if let target = drum.target {
                            Text("/\(target)°").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                }
                Spacer(minLength: 2)
                trailing(font: .footnote)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var reading: some View {
        Text(drum.temperature.map { "\($0)°" } ?? "–")
    }

    @ViewBuilder private func trailing(font: Font) -> some View {
        if drum.phase == .finished {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(font)
        } else if let start = drum.startDate, let end = drum.endDate, end > .now {
            Text(timerInterval: min(start, end)...end, countsDown: true)
                .font(font.monospacedDigit())
                .multilineTextAlignment(narrow ? .center : .trailing)
                .frame(maxWidth: narrow ? .infinity : 58)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        } else if narrow, let target = drum.target {
            Text("→\(target)°").font(font).foregroundStyle(.secondary)
        }
    }
}

/// Any number of probes as a grid of cells, `columns` across.
struct ProbeGrid: View {
    let probes: [LaundryActivityState.Drum]
    let columns: Int

    var body: some View {
        let rows = stride(from: 0, to: probes.count, by: max(1, columns)).map {
            Array(probes[$0..<min($0 + max(1, columns), probes.count)])
        }
        VStack(spacing: 6) {
            ForEach(rows, id: \.first?.id) { row in
                HStack(spacing: columns > 2 ? 4 : 14) {
                    ForEach(row) { ProbeCell(drum: $0, narrow: columns > 2) }
                    // Keep a short last row's cells the same width as the rows above.
                    ForEach(0..<(max(1, columns) - row.count), id: \.self) { _ in Color.clear.frame(maxWidth: .infinity, maxHeight: 1) }
                }
            }
        }
    }
}

/// The Lock Screen gives an activity about 160 points: room for three lines, or two
/// with progress bars. Appliances get a full row each. One or two probes on their own
/// get full rows too; more than that, or probes next to appliances, become a grid of
/// small cells, however many probes there are.
struct LockScreenLayout: View {
    let drums: [LaundryActivityState.Drum]
    static let lines = 3

    var body: some View {
        let appliances = drums.filter { $0.kind != .probe }
        let probes = drums.filter { $0.kind == .probe }
        if probes.isEmpty || (appliances.isEmpty && probes.count <= 2) {
            let tight = drums.count > 2
            VStack(spacing: tight ? 8 : 12) {
                ForEach(drums.prefix(Self.lines)) { drum in
                    DrumRow(drum: drum, countdownFont: tight ? .title3 : .title2, showsProgress: !tight)
                }
            }
            .padding(tight ? 12 : 16)
        } else {
            // Two cells across while that fits in the lines left over; otherwise four.
            let shownAppliances = Array(appliances.prefix(Self.lines - 1))
            let free = Self.lines - shownAppliances.count
            let columns = (probes.count + 1) / 2 <= free ? 2 : 4
            let shownProbes = Array(probes.prefix(columns * free))
            VStack(spacing: 8) {
                ForEach(shownAppliances) { DrumRow(drum: $0, countdownFont: .title3, showsProgress: false) }
                ProbeGrid(probes: shownProbes, columns: columns)
            }
            .padding(12)
        }
    }
}
