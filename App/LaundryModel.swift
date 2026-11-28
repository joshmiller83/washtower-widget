import AppKit
import Observation
import ServiceManagement
import WidgetKit

/// Polls ThinQ (or the paired relay) while the app runs and nudges the widget whenever
/// something visible changes.
@MainActor @Observable
final class LaundryModel {
    private(set) var snapshot: LaundrySnapshot? = SharedStore.snapshot
    private(set) var devices: [ThinQDevice] = SharedStore.cachedDevices(maxAge: .infinity) ?? []
    private(set) var lastError: String?
    private(set) var isRefreshing = false
    private(set) var hasToken = SharedStore.token != nil
    /// The paired relay's host name, or nil when the app talks to ThinQ itself.
    private(set) var relayHost = SharedStore.relay?.url.host()
    /// Ticks every few seconds so the menu bar countdown moves between polls.
    private(set) var now = Date()

    private var pollTask: Task<Void, Never>?
    private var clockTask: Task<Void, Never>?

    init() {
        startPolling()
        clockTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                self?.now = Date()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
    }

    /// Every minute while a cycle is going, every two minutes otherwise to catch a new cycle starting.
    private var pollInterval: Duration {
        snapshot?.hasActiveDrum == true ? .seconds(60) : .seconds(120)
    }

    func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                try? await Task.sleep(for: self.pollInterval)
            }
        }
    }

    var isConnected: Bool { hasToken || relayHost != nil }

    func refresh() async {
        hasToken = SharedStore.token != nil
        relayHost = SharedStore.relay?.url.host()
        guard isConnected, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let fresh = try await LaundryService.refresh()
            if fresh.needsWidgetReload(comparedTo: snapshot) {
                WidgetCenter.shared.reloadAllTimelines()
            }
            snapshot = fresh
            devices = SharedStore.cachedDevices(maxAge: .infinity) ?? []
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Saves new settings, then fetches right away so the settings window can show what was found.
    func save(token: String?, countryCode: String) async {
        if let token = token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            SharedStore.token = token
        }
        SharedStore.countryCode = countryCode
        SharedStore.clearCaches()
        snapshot = nil
        devices = []
        await refresh()
        WidgetCenter.shared.reloadAllTimelines()
        startPolling()
    }

    func signOut() {
        SharedStore.token = nil
        SharedStore.clearCaches()
        snapshot = nil
        devices = []
        hasToken = false
        lastError = nil
        WidgetCenter.shared.reloadAllTimelines()
        // A paired relay keeps working without the token.
        if relayHost != nil { Task { await refresh() } }
    }

    // MARK: Relay

    /// Pairs with a relay from a `washtower://pair?…` link, then fetches from it right away.
    @discardableResult
    func pair(with text: String) async -> Bool {
        guard let config = RelayConfig(pairingText: text) else {
            lastError = "That isn't a WashTower pairing link. Run deploy/pair.sh --copy on the relay's Mac first."
            return false
        }
        SharedStore.relay = config
        SharedStore.clearCaches()
        snapshot = nil
        lastError = nil
        await refresh()
        WidgetCenter.shared.reloadAllTimelines()
        startPolling()
        return true
    }

    /// Back to reading ThinQ directly, if there's a token.
    func unpair() {
        SharedStore.relay = nil
        SharedStore.clearCaches()
        snapshot = nil
        relayHost = nil
        lastError = nil
        WidgetCenter.shared.reloadAllTimelines()
        Task { await refresh() }
    }

    // MARK: Menu bar

    struct MenuBarItem: Hashable {
        var symbol: String
        var text: String
    }

    /// More than this and the menu bar item crowds out everything else.
    static let menuBarLimit = 4

    /// A countdown for each running appliance and the reading of each probe that's
    /// cooking, drawn as icon and text: washer 0:45, dishwasher 1:10, probe 142°.
    func menuBarItems(at now: Date) -> [MenuBarItem] {
        let items = (snapshot?.drums ?? []).compactMap { drum -> MenuBarItem? in
            let text = drum.kind == .probe
                ? (drum.isActive ? drum.temperature.map { "\(Int($0.rounded()))°" } : nil)
                : drum.remainingText(at: now)
            return text.map { MenuBarItem(symbol: drum.kind.symbol, text: $0) }
        }
        return Array(items.prefix(Self.menuBarLimit))
    }

    // MARK: Open at login

    private(set) var opensAtLogin = SMAppService.mainApp.status == .enabled

    func setOpensAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            lastError = "Couldn't change Open at Login: \(error.localizedDescription)"
        }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }
}
