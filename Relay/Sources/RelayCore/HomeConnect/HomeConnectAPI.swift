import Foundation

/// Bosch/Siemens Home Connect cloud API (https://api-docs.home-connect.com): the
/// sign-in, and the three read-only calls the relay needs for a dishwasher.

/// One HTTP exchange, so tests can stand in for the network.
protocol HomeConnectHTTP: Sendable {
    func send(_ request: URLRequest) async throws -> HomeConnectResponse
}

struct HomeConnectResponse: Sendable {
    var status: Int
    var data: Data
    /// Seconds from a Retry-After header, when a rate limit sent one.
    var retryAfter: Int?
}

struct URLSessionHomeConnectHTTP: HomeConnectHTTP {
    func send(_ request: URLRequest) async throws -> HomeConnectResponse {
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse
        return HomeConnectResponse(
            status: http?.statusCode ?? 0, data: data,
            retryAfter: http?.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init))
    }
}

enum HomeConnectError: LocalizedError, Equatable, Sendable {
    /// The refresh token was rejected: someone has to sign in again.
    case signInExpired
    case oauth(error: String, description: String?)
    case rateLimited(retryAfter: Int?, description: String?)
    case http(status: Int, key: String?, description: String?)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .signInExpired:
            "The Home Connect sign-in has expired. Run deploy/homeconnect-login.sh again."
        case .oauth(let error, let description):
            "Home Connect sign-in failed: \(description ?? error)"
        case .rateLimited(let retryAfter, let description):
            "Home Connect rate limit\(retryAfter.map { " (retry in \($0) s)" } ?? ""): \(description ?? "too many requests")"
        case .http(let status, let key, let description):
            "Home Connect error \(status)\(key.map { " (\($0))" } ?? ""): \(description ?? "no details")"
        case .invalidResponse:
            "Home Connect sent a response the relay doesn't understand."
        }
    }
}

/// A JSON scalar from a status, option or event item.
enum HomeConnectValue: Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    init(_ any: Any?) {
        switch any {
        case let string as String: self = .string(string)
        case let number as NSNumber:
            // JSONSerialization hands booleans back as NSNumber too.
            self = CFGetTypeID(number) == CFBooleanGetTypeID() ? .bool(number.boolValue) : .number(number.doubleValue)
        default: self = .null
        }
    }

    var string: String? { if case .string(let value) = self { value } else { nil } }
    var number: Double? { if case .number(let value) = self { value } else { nil } }
}

/// `{"key": "BSH.Common.Status.OperationState", "value": "…Run"}`: the shape shared by
/// status lists, program options and event items.
struct HomeConnectItem: Equatable, Sendable {
    var key: String
    var value: HomeConnectValue

    static func list(_ any: Any?) -> [HomeConnectItem] {
        (any as? [[String: Any]] ?? []).compactMap { entry in
            (entry["key"] as? String).map { HomeConnectItem(key: $0, value: HomeConnectValue(entry["value"])) }
        }
    }
}

struct HomeConnectApplianceInfo: Equatable, Sendable {
    var haId: String
    var name: String
    var type: String
    var connected: Bool
}

/// What the relay keeps between runs: $WT_DATA_DIR/homeconnect.json (mode 600).
/// `deploy/homeconnect-login.sh` writes it; the relay rewrites it when it refreshes the tokens.
struct HomeConnectCredentials: Codable, Equatable, Sendable {
    var clientID: String
    var clientSecret: String?
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date

    static func load(from url: URL) -> HomeConnectCredentials? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(HomeConnectCredentials.self, from: data)
    }

    func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try Files.writePrivate(encoder.encode(self), to: url)
    }
}

enum HomeConnectAPI {
    static let base = URL(string: "https://api.home-connect.com")!
    /// Read-only: list the appliances, and watch the dishwasher.
    static let scope = "IdentifyAppliance Dishwasher-Monitor"

    // MARK: Sign-in (OAuth 2 device flow)

    struct DeviceAuthorization: Decodable, Equatable, Sendable {
        var deviceCode: String
        var userCode: String
        var verificationURI: String
        var verificationURIComplete: String?
        var expiresIn: Int?
        var interval: Int?

        enum CodingKeys: String, CodingKey {
            case deviceCode = "device_code"
            case userCode = "user_code"
            case verificationURI = "verification_uri"
            case verificationURIComplete = "verification_uri_complete"
            case expiresIn = "expires_in"
            case interval
        }
    }

    private struct Tokens: Decodable {
        var accessToken: String
        var refreshToken: String
        var expiresIn: Double?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case expiresIn = "expires_in"
        }
    }

    enum DevicePoll: Equatable, Sendable {
        case pending
        case slowDown
        case signedIn(HomeConnectCredentials)
    }

    static func startDeviceFlow(clientID: String, http: any HomeConnectHTTP) async throws -> DeviceAuthorization {
        let response = try await http.send(form("security/oauth/device_authorization", ["client_id": clientID, "scope": scope]))
        guard response.status == 200, let authorization = try? JSONDecoder().decode(DeviceAuthorization.self, from: response.data) else {
            throw oauthError(response)
        }
        return authorization
    }

    static func pollDeviceFlow(clientID: String, clientSecret: String?, deviceCode: String,
                               http: any HomeConnectHTTP, now: Date = Date()) async throws -> DevicePoll {
        var fields = ["grant_type": "device_code", "device_code": deviceCode, "client_id": clientID]
        fields["client_secret"] = clientSecret
        let response = try await http.send(form("security/oauth/token", fields))
        if response.status == 200, let tokens = try? JSONDecoder().decode(Tokens.self, from: response.data) {
            return .signedIn(credentials(tokens, clientID: clientID, clientSecret: clientSecret, now: now))
        }
        switch oauthError(response) {
        case .oauth("authorization_pending", _): return .pending
        case .oauth("slow_down", _): return .slowDown
        case let error: throw error
        }
    }

    /// Trades the refresh token for new tokens. Home Connect hands back a new refresh
    /// token each time, so the caller must save the result.
    static func refresh(_ credentials: HomeConnectCredentials, http: any HomeConnectHTTP,
                        now: Date = Date()) async throws -> HomeConnectCredentials {
        var fields = ["grant_type": "refresh_token", "refresh_token": credentials.refreshToken, "client_id": credentials.clientID]
        fields["client_secret"] = credentials.clientSecret
        let response = try await http.send(form("security/oauth/token", fields))
        if response.status == 200, let tokens = try? JSONDecoder().decode(Tokens.self, from: response.data) {
            return self.credentials(tokens, clientID: credentials.clientID, clientSecret: credentials.clientSecret, now: now)
        }
        switch oauthError(response) {
        case .oauth("invalid_grant", _), .oauth("invalid_token", _): throw HomeConnectError.signInExpired
        case let error: throw error
        }
    }

    private static func credentials(_ tokens: Tokens, clientID: String, clientSecret: String?, now: Date) -> HomeConnectCredentials {
        HomeConnectCredentials(
            clientID: clientID, clientSecret: clientSecret,
            accessToken: tokens.accessToken, refreshToken: tokens.refreshToken,
            expiresAt: now.addingTimeInterval(tokens.expiresIn ?? 86400))
    }

    private static func form(_ path: String, _ fields: [String: String]) -> URLRequest {
        var request = URLRequest(url: base.appending(path: path))
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = Data(fields.sorted { $0.key < $1.key }.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "&").utf8)
        return request
    }

    /// The token endpoints answer errors as {"error": "...", "error_description": "..."}.
    private static func oauthError(_ response: HomeConnectResponse) -> HomeConnectError {
        let json = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any]
        if let error = json?["error"] as? String {
            return .oauth(error: error, description: json?["error_description"] as? String)
        }
        if response.status == 429 { return .rateLimited(retryAfter: response.retryAfter, description: nil) }
        // An answer in some other shape: pass its start along so the cause is visible.
        let body = String(decoding: response.data.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return .http(status: response.status, key: nil, description: body.isEmpty ? nil : body)
    }

    // MARK: Appliances

    static func appliances(token: String, http: any HomeConnectHTTP) async throws -> [HomeConnectApplianceInfo] {
        let data = try await get("api/homeappliances", token: token, http: http)
        return (data["homeappliances"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let haId = entry["haId"] as? String else { return nil }
            return HomeConnectApplianceInfo(
                haId: haId, name: entry["name"] as? String ?? "", type: entry["type"] as? String ?? "",
                connected: entry["connected"] as? Bool ?? false)
        }
    }

    static func status(haId: String, token: String, http: any HomeConnectHTTP) async throws -> [HomeConnectItem] {
        HomeConnectItem.list(try await get("api/homeappliances/\(haId)/status", token: token, http: http)["status"])
    }

    /// The running program's options (time left, progress, delayed start). Nil when no program is active.
    static func activeProgram(haId: String, token: String, http: any HomeConnectHTTP) async throws -> [HomeConnectItem]? {
        do {
            return HomeConnectItem.list(try await get("api/homeappliances/\(haId)/programs/active", token: token, http: http)["options"])
        } catch HomeConnectError.http(404, _, _) {
            return nil
        }
    }

    static func request(_ path: String, token: String, accept: String = "application/vnd.bsh.sdk.v1+json") -> URLRequest {
        var request = URLRequest(url: base.appending(path: path))
        request.timeoutInterval = 20
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        return request
    }

    /// Returns the `data` member of a successful reply. Errors come as {"error": {"key", "description"}}.
    private static func get(_ path: String, token: String, http: any HomeConnectHTTP) async throws -> [String: Any] {
        let response = try await http.send(request(path, token: token))
        let json = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any]
        guard (200..<300).contains(response.status) else {
            let error = json?["error"] as? [String: Any]
            let description = error?["description"] as? String
            if response.status == 429 { throw HomeConnectError.rateLimited(retryAfter: response.retryAfter, description: description) }
            throw HomeConnectError.http(status: response.status, key: error?["key"] as? String, description: description)
        }
        guard let data = json?["data"] as? [String: Any] else { throw HomeConnectError.invalidResponse }
        return data
    }
}

/// Server-sent events, one line at a time. Returns an event at each blank line.
struct ServerSentEventParser {
    struct Event: Equatable, Sendable {
        var type = ""
        var data = ""
        var id = ""
    }

    private var pending = Event()
    private var hasFields = false

    mutating func feed(_ line: String) -> Event? {
        if line.isEmpty {
            defer { pending = Event(); hasFields = false }
            return hasFields ? pending : nil
        }
        guard !line.hasPrefix(":") else { return nil }  // a comment, used as a heartbeat
        let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        var value = parts.count > 1 ? String(parts[1]) : ""
        if value.hasPrefix(" ") { value.removeFirst() }
        switch parts[0] {
        case "event": pending.type = value
        case "data": pending.data += pending.data.isEmpty ? value : "\n" + value
        case "id": pending.id = value
        default: return nil
        }
        hasFields = true
        return nil
    }
}
