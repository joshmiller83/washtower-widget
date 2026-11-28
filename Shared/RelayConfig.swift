import Foundation

/// Where a WashTower relay is (see Relay/ in the repo) and the key it hands out when
/// pairing. Each app keeps it in its own store: the iPhone in the keychain, the Mac in
/// its App Group container.
struct RelayConfig: Equatable, Sendable {
    var url: URL
    var key: String

    /// Parses `washtower://pair?url=https://…&key=…` from the relay's QR code or `deploy/pair.sh --copy`.
    init?(pairingLink: URL) {
        guard pairingLink.scheme == "washtower", pairingLink.host() == "pair",
              let items = URLComponents(url: pairingLink, resolvingAgainstBaseURL: false)?.queryItems,
              let urlString = items.first(where: { $0.name == "url" })?.value,
              let url = URL(string: urlString), url.scheme == "https" || url.host() == "127.0.0.1",
              let key = items.first(where: { $0.name == "key" })?.value, key.count >= 32
        else { return nil }
        self.url = url
        self.key = key
    }

    /// The same, from pasted text (which often carries a trailing newline).
    init?(pairingText: String) {
        guard let link = URL(string: pairingText.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        self.init(pairingLink: link)
    }

    init(url: URL, key: String) {
        self.url = url
        self.key = key
    }
}

/// `GET /v1/state`: the relay's merged view of every appliance it watches.
struct RelayStateResponse: Decodable, Sendable {
    var state: LaundryActivityState?
    var error: String?
    var sessionActive: Bool
}

enum RelayError: LocalizedError {
    case unauthorized
    case http(Int)
    /// The relay is up but hasn't fetched anything yet; carries its own error, if any.
    case noState(String?)

    var errorDescription: String? {
        switch self {
        case .unauthorized: "The relay didn't accept this device's key. Pair again."
        case .http(let status): "The relay answered with HTTP \(status)."
        case .noState(let reason): reason.map { "The relay has no state yet: \($0)" } ?? "The relay has no state yet."
        }
    }
}
