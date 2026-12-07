import Foundation
import Testing
import TestSupport
@testable import Auth
@testable import GitHubAPI

@Suite("Device Flow")
struct DeviceFlowTests {
    private func authorization(expiresIn: TimeInterval = 900) -> DeviceAuthorization {
        DeviceAuthorization(
            deviceCode: "dev-123", userCode: "ABCD-1234",
            verificationURL: URL(string: "https://github.com/login/device")!,
            expiresAt: Date().addingTimeInterval(expiresIn), interval: .seconds(5)
        )
    }

    /// Authenticator gegen einen Mock, der die Token-Antworten der Reihe nach liefert.
    private func makeAuthenticator(
        sleeper: SleepRecorder,
        tokenResponses: [String]
    ) -> (DeviceFlowAuthenticator, Locked<[URLRequest]>) {
        let requests = Locked<[URLRequest]>([])
        let (session, baseURL) = MockURLProtocol.makeSession { request in
            let index = requests.withLock { list -> Int in
                list.append(request)
                return list.count - 1
            }
            let body = tokenResponses[min(index, tokenResponses.count - 1)]
            return (.make(200, for: request), Data(body.utf8))
        }
        let authenticator = DeviceFlowAuthenticator(
            clientID: "client-xyz", baseURL: baseURL, session: session, sleep: sleeper.sleeper
        )
        return (authenticator, requests)
    }

    @Test("Start: Code wird angefordert und gelesen")
    func start() async throws {
        let sent = Locked<URLRequest?>(nil)
        let (session, baseURL) = MockURLProtocol.makeSession { request in
            sent.withLock { $0 = request }
            let body = #"{"device_code":"dev-123","user_code":"ABCD-1234","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#
            return (.make(200, for: request), Data(body.utf8))
        }
        let authenticator = DeviceFlowAuthenticator(clientID: "client-xyz", baseURL: baseURL, session: session)

        let result = try await authenticator.start()

        #expect(result.userCode == "ABCD-1234")
        #expect(result.deviceCode == "dev-123")
        #expect(result.interval == .seconds(5))
        let request = try #require(sent.value)
        #expect(request.url?.path() == "/login/device/code")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.formFields["client_id"] == "client-xyz")
        #expect(request.formFields["scope"] == "repo read:org")
    }

    @Test("Warten: pending → slow_down → Token, Abstand wird vergrößert")
    func pollsUntilToken() async throws {
        let sleeper = SleepRecorder()
        let (authenticator, requests) = makeAuthenticator(sleeper: sleeper, tokenResponses: [
            #"{"error":"authorization_pending"}"#,
            #"{"error":"slow_down","interval":10}"#,
            #"{"access_token":"gho_secret","token_type":"bearer","scope":"repo,read:org"}"#,
        ])

        let token = try await authenticator.waitForToken(authorization())

        #expect(token == OAuthToken(accessToken: "gho_secret"))
        #expect(sleeper.durations == [.seconds(5), .seconds(5), .seconds(10)])
        let last = try #require(requests.value.last)
        #expect(last.url?.path() == "/login/oauth/access_token")
        #expect(last.formFields["device_code"] == "dev-123")
        #expect(last.formFields["grant_type"] == "urn:ietf:params:oauth:grant-type:device_code")
    }

    @Test("Abgelaufen und abgelehnt werden gemeldet")
    func terminalErrors() async {
        let (expiredFlow, _) = makeAuthenticator(sleeper: SleepRecorder(), tokenResponses: [#"{"error":"expired_token"}"#])
        await #expect(throws: DeviceFlowError.expired) { _ = try await expiredFlow.waitForToken(authorization()) }

        let (deniedFlow, _) = makeAuthenticator(sleeper: SleepRecorder(), tokenResponses: [#"{"error":"access_denied"}"#])
        await #expect(throws: DeviceFlowError.denied) { _ = try await deniedFlow.waitForToken(authorization()) }
    }

    @Test("Abgelaufener Code: keine Anfrage mehr")
    func expiredLocally() async {
        let (flow, requests) = makeAuthenticator(sleeper: SleepRecorder(), tokenResponses: [#"{"error":"authorization_pending"}"#])
        await #expect(throws: DeviceFlowError.expired) { _ = try await flow.waitForToken(authorization(expiresIn: -1)) }
        #expect(requests.value.isEmpty)
    }

    @Test("Unbekannte Client-ID (404) → .invalidClient")
    func invalidClient() async {
        let (session, baseURL) = MockURLProtocol.makeSession { (.make(404, for: $0), Data("Not Found".utf8)) }
        let flow = DeviceFlowAuthenticator(clientID: "nope", baseURL: baseURL, session: session)
        await #expect(throws: DeviceFlowError.invalidClient) { _ = try await flow.start() }
    }

    @Test("Formular-Kodierung escaped Leerzeichen und Doppelpunkte")
    func formEncoding() {
        let body = String(decoding: DeviceFlowAuthenticator.formEncode(["scope": "repo read:org", "a": "1"]), as: UTF8.self)
        #expect(body == "a=1&scope=repo%20read%3Aorg")
    }
}

@Suite("Device Flow: ablaufende Tokens")
struct DeviceFlowRefreshTests {
    private let issuedAt = Date(timeIntervalSince1970: 1_000_000)

    private func makeFlow(body: String, sent: Locked<URLRequest?>) -> DeviceFlowAuthenticator {
        let (session, baseURL) = MockURLProtocol.makeSession { request in
            sent.withLock { $0 = request }
            return (.make(200, for: request), Data(body.utf8))
        }
        let issuedAt = issuedAt
        return DeviceFlowAuthenticator(
            clientID: "client-xyz", baseURL: baseURL, session: session,
            sleep: SleepRecorder().sleeper, now: { issuedAt }
        )
    }

    private let tokenBody = #"{"access_token":"ghu_neu","expires_in":28800,"refresh_token":"ghr_neu","refresh_token_expires_in":15897600,"token_type":"bearer","scope":""}"#

    @Test("Device Flow liest Ablauf und Refresh-Token")
    func readsExpiry() async throws {
        let flow = makeFlow(body: tokenBody, sent: Locked(nil))
        let authorization = DeviceAuthorization(
            deviceCode: "dev", userCode: "U", verificationURL: URL(string: "https://github.com/login/device")!,
            expiresAt: .distantFuture, interval: .seconds(5)
        )
        let token = try await flow.waitForToken(authorization)
        #expect(token == OAuthToken(
            accessToken: "ghu_neu",
            expiresAt: issuedAt.addingTimeInterval(28800),
            refreshToken: "ghr_neu",
            refreshTokenExpiresAt: issuedAt.addingTimeInterval(15_897_600)
        ))
    }

    @Test("Erneuern: Refresh-Grant ohne Client-Secret")
    func refresh() async throws {
        let sent = Locked<URLRequest?>(nil)
        let flow = makeFlow(body: tokenBody, sent: sent)
        let token = try await flow.refresh("ghr_alt")
        #expect(token.accessToken == "ghu_neu")
        #expect(token.refreshToken == "ghr_neu")
        let request = try #require(sent.value)
        #expect(request.url?.path() == "/login/oauth/access_token")
        #expect(request.formFields == ["client_id": "client-xyz", "grant_type": "refresh_token", "refresh_token": "ghr_alt"])
    }

    @Test("Abgelehntes Refresh-Token → .refreshRejected")
    func refreshRejected() async {
        let flow = makeFlow(body: #"{"error":"bad_refresh_token","error_description":"The refresh token passed is incorrect or expired."}"#, sent: Locked(nil))
        await #expect(throws: DeviceFlowError.refreshRejected) { _ = try await flow.refresh("ghr_alt") }
    }
}

/// Zählt Erneuerungen und liefert fortlaufend nummerierte Tokens.
final class FakeRefresher: TokenRefreshing {
    let calls = Locked<[String]>([])
    let fails: Bool
    let validFor: TimeInterval
    let delay: Duration

    init(fails: Bool = false, validFor: TimeInterval = 8 * 3600, delay: Duration = .zero) {
        self.fails = fails
        self.validFor = validFor
        self.delay = delay
    }

    func refresh(_ refreshToken: String) async throws -> OAuthToken {
        let count = calls.withLock { list -> Int in
            list.append(refreshToken)
            return list.count
        }
        if delay > .zero { try await Task.sleep(for: delay) }
        if fails { throw DeviceFlowError.refreshRejected }
        return OAuthToken(
            accessToken: "access-\(count)",
            expiresAt: Date(timeIntervalSince1970: 1_000_000 + validFor),
            refreshToken: "refresh-\(count)",
            refreshTokenExpiresAt: Date(timeIntervalSince1970: 1_000_000 + 15_897_600)
        )
    }
}

@Suite("Token-Tresor: Erneuern")
struct TokenVaultRefreshTests {
    private static let now = Date(timeIntervalSince1970: 1_000_000)

    private func expiring(in seconds: TimeInterval, refreshToken: String? = "refresh-0", kind: StoredToken.Kind = .oauth) -> StoredToken {
        StoredToken(
            value: "access-0", kind: kind, login: "octo",
            expiresAt: Self.now.addingTimeInterval(seconds),
            refreshToken: refreshToken,
            refreshTokenExpiresAt: Self.now.addingTimeInterval(3600 * 24 * 180)
        )
    }

    private func makeVault(_ token: StoredToken, refresher: FakeRefresher) -> (TokenVault, InMemoryTokenStore) {
        let store = InMemoryTokenStore(token)
        let now = Self.now
        return (TokenVault(store: store, refresher: refresher, now: { now }), store)
    }

    @Test("Noch lange gültig: keine Erneuerung")
    func validTokenIsKept() async throws {
        let refresher = FakeRefresher()
        let (vault, _) = makeVault(expiring(in: 3600), refresher: refresher)
        #expect(try await vault.token() == "access-0")
        #expect(refresher.calls.value.isEmpty)
    }

    @Test("Kurz vor Ablauf: erneuert, speichert und behält den Login")
    func refreshesBeforeExpiry() async throws {
        let refresher = FakeRefresher()
        let (vault, store) = makeVault(expiring(in: 60), refresher: refresher)
        #expect(try await vault.token() == "access-1")
        #expect(refresher.calls.value == ["refresh-0"])
        let saved = try #require(try store.load())
        #expect(saved.value == "access-1")
        #expect(saved.refreshToken == "refresh-1")
        #expect(saved.login == "octo")
        #expect(saved.kind == .oauth)
        // Das neue Token gilt wieder 8 Stunden: keine weitere Erneuerung.
        #expect(try await vault.token() == "access-1")
        #expect(refresher.calls.value.count == 1)
    }

    @Test("Gleichzeitige Anfragen teilen sich eine Erneuerung")
    func singleFlight() async throws {
        let refresher = FakeRefresher(delay: .milliseconds(50))
        let (vault, _) = makeVault(expiring(in: -10), refresher: refresher)
        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<5 { group.addTask { try await vault.token() } }
            return try await group.reduce(into: [String]()) { $0.append($1) }
        }
        #expect(Set(tokens) == ["access-1"])
        #expect(refresher.calls.value.count == 1)
    }

    @Test("401: erneuert einmal, danach mit neuem Token weiter")
    func rejectedTokenIsRefreshed() async throws {
        let refresher = FakeRefresher()
        let (vault, _) = makeVault(expiring(in: 3600), refresher: refresher)
        #expect(await vault.tokenRejected("access-0"))
        #expect(try await vault.token() == "access-1")
        // Ein verspätetes 401 für das alte Token löst keine zweite Erneuerung aus.
        #expect(await vault.tokenRejected("access-0"))
        #expect(refresher.calls.value.count == 1)
    }

    @Test("401 ohne Refresh-Token, bei PAT oder abgelehntem Refresh: nicht wiederholen")
    func cannotRefresh() async throws {
        let (noRefresh, _) = makeVault(expiring(in: 3600, refreshToken: nil), refresher: FakeRefresher())
        #expect(await noRefresh.tokenRejected("access-0") == false)

        let (pat, _) = makeVault(expiring(in: 3600, kind: .personalAccessToken), refresher: FakeRefresher())
        #expect(await pat.tokenRejected("access-0") == false)

        let (failing, store) = makeVault(expiring(in: 3600), refresher: FakeRefresher(fails: true))
        #expect(await failing.tokenRejected("access-0") == false)
        #expect(try store.load()?.value == "access-0")
    }

    @Test("Erneuerung scheitert vor Ablauf: altes Token wird weiter benutzt")
    func failedProactiveRefreshKeepsToken() async throws {
        let (vault, _) = makeVault(expiring(in: 60), refresher: FakeRefresher(fails: true))
        #expect(try await vault.token() == "access-0")
    }

    @Test("Altes gespeichertes Token ohne Ablaufdaten wird gelesen")
    func decodesLegacyToken() throws {
        let legacy = Data(#"{"value":"gho_alt","kind":"oauth","login":"octo"}"#.utf8)
        let token = try JSONDecoder().decode(StoredToken.self, from: legacy)
        #expect(token == StoredToken(value: "gho_alt", kind: .oauth, login: "octo"))
        #expect(token.expires(within: 300, at: Date()) == false)
    }
}

@Suite("Token-Tresor")
struct TokenVaultTests {
    @Test("Speichern, Lesen, Löschen")
    func roundTrip() async throws {
        let store = InMemoryTokenStore()
        let vault = TokenVault(store: store)
        #expect(try await vault.current() == nil)
        await #expect(throws: GitHubAPIError.missingToken) { _ = try await vault.token() }

        let token = StoredToken(value: "abc", kind: .oauth, login: "octo")
        try await vault.save(token)
        #expect(try await vault.token() == "abc")
        #expect(try store.load() == token)

        try await vault.clear()
        #expect(try await vault.current() == nil)
        #expect(try store.load() == nil)
    }

    @Test("Umgebungs-Token hat Vorrang und wird beim Abmelden vergessen")
    func environmentOverride() async throws {
        let stored = StoredToken(value: "stored", kind: .personalAccessToken, login: nil)
        let vault = TokenVault(
            store: InMemoryTokenStore(stored),
            environmentToken: StoredToken(value: "env", kind: .environment, login: nil)
        )
        #expect(try await vault.token() == "env")
        try await vault.clear()
        #expect(try await vault.current() == nil)
    }

    @Test("Liest den Speicher nur einmal")
    func loadsOnce() async throws {
        let store = InMemoryTokenStore(StoredToken(value: "a", kind: .oauth, login: nil))
        let vault = TokenVault(store: store)
        #expect(try await vault.token() == "a")
        try store.save(StoredToken(value: "b", kind: .oauth, login: nil))
        #expect(try await vault.token() == "a")
    }
}

@Suite("Schlüsselbund", .enabled(if: ProcessInfo.processInfo.environment["CI"] == nil, "braucht einen entsperrten Schlüsselbund"))
struct KeychainTokenStoreTests {
    @Test("Eintrag anlegen, überschreiben, lesen, löschen")
    func roundTrip() throws {
        let store = KeychainTokenStore(service: "de.pmoscode.repowatch.tests.\(UUID().uuidString)", account: "test")
        defer { try? store.delete() }

        #expect(try store.load() == nil)
        try store.save(StoredToken(value: "one", kind: .oauth, login: "a"))
        try store.save(StoredToken(value: "two", kind: .personalAccessToken, login: "b"))
        #expect(try store.load() == StoredToken(value: "two", kind: .personalAccessToken, login: "b"))
        try store.delete()
        #expect(try store.load() == nil)
        try store.delete()
    }
}
