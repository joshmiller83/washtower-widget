import SwiftUI

struct MenuContentView: View {
    let model: LaundryModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("WashTower").font(.headline)
                Spacer()
                Button {
                    Task { await model.refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .symbolEffect(.pulse, isActive: model.isRefreshing)
                }
                .buttonStyle(.borderless)
                .help("Refresh now")
                .disabled(!model.isConnected)
            }

            if !model.isConnected {
                Text("Connect your LG ThinQ account, or pair with a WashTower relay, to see your appliances.")
                    .foregroundStyle(.secondary)
            } else if let drums = model.snapshot?.drums, !drums.isEmpty {
                ForEach(drums) { DrumRow(drum: $0) }
            } else if model.snapshot != nil {
                Text(model.relayHost == nil ? "No LG washer or dryer found on this account." : "The relay isn't reporting any appliances.")
                    .foregroundStyle(.secondary)
            } else if model.lastError == nil {
                ProgressView().controlSize(.small)
            }

            if let error = model.lastError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Divider()

            HStack {
                if let fetched = model.snapshot?.fetchedAt {
                    Text("Updated \(fetched, style: .time)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Settings…") {
                    openWindow(id: "settings")
                    NSApp.activate()
                }
                Button("Quit") { NSApp.terminate(nil) }
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 300)
    }
}

private struct DrumRow: View {
    let drum: DrumStatus

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Group {
                if let icon = drum.icon, !icon.isEmpty {
                    Text(icon)
                } else {
                    Image(systemName: drum.kind.symbol)
                        .foregroundStyle(drum.isActive ? drum.kind.tint : .secondary)
                }
            }
            .font(.title2)
            .frame(width: 28)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(drum.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(drum.stateLabel).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    countdown
                }
                if let start = drum.startDate, let end = drum.endDate, end > Date() {
                    ProgressView(timerInterval: min(start, end)...end, countsDown: false) {
                        EmptyView()
                    } currentValueLabel: {
                        EmptyView()
                    }
                    .tint(drum.kind.tint)
                    Text(drum.kind == .probe ? "\(targetText)Done around \(end, style: .time)" : "Done around \(end, style: .time)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let start = drum.scheduledStart {
                    Text("Starts at \(start, style: .time)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if drum.kind == .probe, let target = drum.targetTemperature {
                    Text(drum.phase == .finished ? "Reached \(Int(target.rounded()))°" : "Target \(Int(target.rounded()))°")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// "Target 165° · " in front of a probe's finish time.
    private var targetText: String {
        drum.targetTemperature.map { "Target \(Int($0.rounded()))° · " } ?? ""
    }

    @ViewBuilder private var countdown: some View {
        if drum.kind == .probe, let temperature = drum.temperature {
            // A probe's reading matters more than its estimated finish, which is in the caption.
            Text("\(Int(temperature.rounded()))°")
                .font(.title3.monospacedDigit().weight(.medium))
                .foregroundStyle(drum.isActive || drum.phase == .finished ? .primary : .secondary)
        } else if let start = drum.startDate, let end = drum.endDate, end > Date() {
            Text(timerInterval: min(start, end)...end, countsDown: true)
                .font(.title3.monospacedDigit().weight(.medium))
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 90, alignment: .trailing)
        } else if let text = drum.remainingText() {
            Text(text).font(.title3.monospacedDigit().weight(.medium))
        }
    }
}
