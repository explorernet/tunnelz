import Foundation

struct RelayMember: Identifiable, Hashable {
    var id: String { email }
    let email: String
    let isAdmin: Bool
}

/// A member's Macs and the shares (live tunnels) each one holds, from the org admin overview.
/// Reserved names are not included: the server leaves them out of this overview.
struct RelayUserOverview: Decodable {
    struct Machine: Decodable, Identifiable {
        struct Details: Decodable {
            let zId: String
            let description: String
            let address: String
            let createdAt: Double
        }
        struct Share: Decodable, Identifiable {
            var id: String { shareToken }
            let shareToken: String
            let frontendEndpoints: [String]?
            let target: String?
            let createdAt: Double
        }
        var id: String { environment.zId }
        let environment: Details
        let shares: [Share]?
    }
    let environments: [Machine]?
}

/// User management on the relay server. Every account created here is added to a
/// single organization so it can be listed later (the server has no "list accounts").
@MainActor
struct RelayAdmin {
    static let organizationName = "Tunnelz"
    static let organizationTokenKey = "relay.organizationToken"
    static let organizationDomainKey = "relay.organizationDomain"

    let relay: RelayManager
    let domain: String
    let adminToken: String

    func listMembers() async throws -> [RelayMember] {
        try await withOrganization { organization in
            let output = try await admin(["list", "org-members", organization])
            return Self.tableRows(output).compactMap { cells in
                guard let email = cells.first, !email.isEmpty else { return nil }
                return RelayMember(email: email, isAdmin: cells.dropFirst().first == "true")
            }
        }
    }

    /// Needs this Mac's account to be an admin of the organization.
    func overview(email: String) async throws -> RelayUserOverview {
        try await withOrganization { organization in
            let output = try await relay.runRelay(["organization", "admin", "overview", organization, email])
            return try JSONDecoder().decode(RelayUserOverview.self, from: Data(output.utf8))
        }
    }

    /// Creates the account and adds it to the organization. Returns the account's access token.
    func createUser(email: String, password: String) async throws -> String {
        let organization = try await organizationToken()
        let output = try await admin(["create", "account", email, password])
        // The command prints only the account's enable token.
        guard let token = output
            .split(whereSeparator: \.isNewline)
            .last
            .map({ String($0).trimmingCharacters(in: .whitespaces) }),
            !token.isEmpty
        else {
            throw RelayAdminError.unexpectedOutput("The server did not return an access token.")
        }

        _ = try await admin(["create", "org-member", organization, email])
        Self.cacheToken(token, email: email)
        return token
    }

    func resetPassword(email: String, password: String) async throws {
        _ = try await admin(["update", "password", email, password])
    }

    // MARK: - Acting as a member
    //
    // The CLI can't remove another account's shares or Macs, but the API can with that
    // account's token. Tokens are kept in the keychain once known (from creating the user or
    // an earlier login). Otherwise the admin resets the member's password (it only signs in to
    // the web console; their Macs use the token) and logs in with it.

    /// Stops one tunnel. Its name stays reserved, so the member can start it again.
    func releaseShare(email: String, environmentID: String, shareToken: String) async throws {
        try await asMember(email) { token in
            try await api("unshare", method: "DELETE", token: token, body: ["envZId": environmentID, "shareToken": shareToken])
        }
    }

    /// Disconnects one Mac and stops all of its tunnels.
    func releaseEnvironment(email: String, environmentID: String) async throws {
        try await asMember(email) { token in
            try await api("disable", method: "POST", token: token, body: ["identity": environmentID])
        }
    }

    private static let tokenService = "dev.tunnelz.relay.memberToken"

    private static func cacheToken(_ token: String?, email: String) {
        if let token {
            Keychain.set(token, service: tokenService, account: email)
        } else {
            Keychain.delete(service: tokenService, account: email)
        }
    }

    /// Uses the saved token; if the server rejects it (e.g. regenerated), logs in again once.
    private func asMember(_ email: String, _ body: (String) async throws -> Void) async throws {
        if let saved = Keychain.string(service: Self.tokenService, account: email) {
            do {
                return try await body(saved)
            } catch RelayAdminError.httpStatus(401, _) {
                Self.cacheToken(nil, email: email)
            }
        }
        let token = try await loginAsMember(email: email)
        Self.cacheToken(token, email: email)
        try await body(token)
    }

    private func loginAsMember(email: String) async throws -> String {
        let password = Self.generatePassword()
        try await resetPassword(email: email, password: password)
        let data = try await api("login", method: "POST", body: ["email": email, "password": password])
        // The server answers with the token as a JSON string; accept a bare one too.
        let token = (try? JSONDecoder().decode(String.self, from: data))
            ?? String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw RelayAdminError.unexpectedOutput("The server did not return an account token.")
        }
        return token
    }

    @discardableResult
    private func api(_ path: String, method: String, token: String? = nil, body: [String: String]) async throws -> Data {
        guard let base = RelayManager.apiURL(forDomain: domain) else {
            throw RelayAdminError.unexpectedOutput("Set the relay domain first.")
        }
        var request = URLRequest(url: base.appending(path: "api/v2/\(path)"))
        request.httpMethod = method
        request.setValue("application/zrok.v1+json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue(token, forHTTPHeaderField: "X-Token") }
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let detail = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw RelayAdminError.httpStatus(status, "The server answered \(status) to \(path)\(detail.isEmpty ? "" : ": \(detail)")")
        }
        return data
    }

    /// Letters, then a digit and a symbol so server password rules are always met.
    static func generatePassword() -> String {
        let letters = Array("abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let body = String((0..<14).map { _ in letters.randomElement()! })
        return body + String("23456789".randomElement()!) + String("!@#$%&*".randomElement()!)
    }

    /// Order matters: once the account is deleted, its membership can no longer be removed
    /// and it keeps showing up in the member list.
    func removeUser(email: String) async throws {
        try await withOrganization { organization in
            _ = try await admin(["delete", "org-member", organization, email])
        }
        _ = try await admin(["delete", "account", email])
        Self.cacheToken(nil, email: email)
    }

    // MARK: - Organization

    /// Runs `body` with the cached organization token, re-resolving once if the cache is stale.
    private func withOrganization<T>(_ body: (String) async throws -> T) async throws -> T {
        let organization = try await organizationToken()
        do {
            return try await body(organization)
        } catch {
            guard Self.isNotFound(error) else { throw error }
            Self.clearCachedOrganization()
            return try await body(try await organizationToken())
        }
    }

    private func organizationToken() async throws -> String {
        let defaults = UserDefaults.standard
        let normalizedDomain = RelayManager.normalizedDomain(domain)
        if let cached = defaults.string(forKey: Self.organizationTokenKey), !cached.isEmpty,
           defaults.string(forKey: Self.organizationDomainKey) == normalizedDomain {
            return cached
        }

        let token: String
        if let existing = try await findOrganization() {
            token = existing
        } else {
            token = try await createOrganization()
        }
        defaults.set(token, forKey: Self.organizationTokenKey)
        defaults.set(normalizedDomain, forKey: Self.organizationDomainKey)
        return token
    }

    private func findOrganization() async throws -> String? {
        let output = try await admin(["list", "organizations"])
        return Self.tableRows(output)
            .first { $0.count >= 2 && $0[1] == Self.organizationName }?
            .first
    }

    private func createOrganization() async throws -> String {
        // The token is only reported inside a log line: "…organization token 'sEasuT1qyJTX'".
        let output = try await admin(["create", "organization", "-d", Self.organizationName])
        guard let range = output.range(of: #"token '([^']+)'"#, options: .regularExpression) else {
            throw RelayAdminError.unexpectedOutput("Could not read the organization token.")
        }
        return String(output[range].dropFirst("token '".count).dropLast())
    }

    static func clearCachedOrganization() {
        UserDefaults.standard.removeObject(forKey: organizationTokenKey)
        UserDefaults.standard.removeObject(forKey: organizationDomainKey)
    }

    // MARK: - Helpers

    private func admin(_ arguments: [String]) async throws -> String {
        try await relay.runAdmin(arguments, domain: domain, adminToken: adminToken)
    }

    private static func isNotFound(_ error: Error) -> Bool {
        let message = error.localizedDescription.lowercased()
        return message.contains("notfound") || message.contains("[404]")
    }

    /// Parses the CLI's box-drawn tables, skipping the header row.
    ///
    ///     │ ACCOUNT EMAIL      │ ADMIN? │
    ///     ├────────────────────┼────────┤
    ///     │ someone@company.com│ false  │
    static func tableRows(_ output: String) -> [[String]] {
        let rows = output
            .split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix("│") }
            .map { line in
                line.split(separator: "│").map { $0.trimmingCharacters(in: .whitespaces) }
            }
        return Array(rows.dropFirst())
    }
}

enum RelayAdminError: LocalizedError {
    case unexpectedOutput(String)
    case httpStatus(Int, String)

    var errorDescription: String? {
        switch self {
        case let .unexpectedOutput(message): message
        case let .httpStatus(_, message): message
        }
    }
}
