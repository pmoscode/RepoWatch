import Foundation
import GitHubAPI
import OSLog

/// Hält das aktuelle Token im Speicher und liefert es an `HTTPTransport`.
///
/// Reihenfolge: Umgebungsvariable (nur Debug) vor gespeichertem Token. Der Schlüsselbund
/// wird nur einmal gelesen; danach kommt das Token aus dem Speicher.
///
/// Ablaufende OAuth-Tokens (8 Stunden) erneuert der Tresor selbst: kurz vor dem Ablauf und,
/// falls GitHub doch schon `401` meldet, einmal danach. Gleichzeitige Anfragen teilen sich
/// eine Erneuerung, denn GitHub entwertet das Refresh-Token bei jeder Nutzung.
public actor TokenVault: TokenProviding {
    private static let logger = Logger(subsystem: "de.pmoscode.repowatch", category: "TokenVault")

    private let store: any TokenStore
    private let refresher: (any TokenRefreshing)?
    private let now: @Sendable () -> Date
    private var environmentToken: StoredToken?
    private var cached: StoredToken?
    private var didLoad = false
    private var refreshTask: Task<StoredToken, any Error>?

    /// So lange vor dem Ablauf wird erneuert.
    static let refreshMargin: TimeInterval = 5 * 60

    public init(
        store: any TokenStore,
        environmentToken: StoredToken? = nil,
        refresher: (any TokenRefreshing)? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.store = store
        self.environmentToken = environmentToken
        self.refresher = refresher
        self.now = now
    }

    /// Aktuelles Token oder `nil`, wenn niemand angemeldet ist.
    public func current() throws -> StoredToken? {
        if let environmentToken { return environmentToken }
        if !didLoad {
            cached = try store.load()
            didLoad = true
        }
        return cached
    }

    public func token() async throws -> String {
        guard let token = try current() else { throw GitHubAPIError.missingToken }
        guard token.kind == .oauth, token.expires(within: Self.refreshMargin, at: now()), token.canRefresh(at: now()) else {
            return token.value
        }
        do {
            return try await refresh(token).value
        } catch {
            // Offline o. ä.: Das alte Token gilt vielleicht noch; sonst kommt `401` und damit `tokenRejected`.
            return (try? current())?.value ?? token.value
        }
    }

    public func tokenRejected(_ rejected: String) async -> Bool {
        guard let token = try? current() else { return false }
        if token.value != rejected {
            // Inzwischen schon erneuert (oder neu angemeldet): mit dem aktuellen Token wiederholen.
            return true
        }
        guard token.kind == .oauth, token.canRefresh(at: now()) else { return false }
        do {
            _ = try await refresh(token)
            return true
        } catch {
            return false
        }
    }

    public func save(_ token: StoredToken) throws {
        try store.save(token)
        cached = token
        didLoad = true
    }

    /// Abmelden: löscht das gespeicherte Token und vergisst ein Umgebungs-Token für diese Sitzung.
    public func clear() throws {
        refreshTask?.cancel()
        refreshTask = nil
        environmentToken = nil
        cached = nil
        didLoad = true
        try store.delete()
    }

    // MARK: Erneuern

    private func refresh(_ token: StoredToken) async throws -> StoredToken {
        if let refreshTask { return try await refreshTask.value }
        guard let refresher, let refreshToken = token.refreshToken else { throw GitHubAPIError.unauthorized }

        // Die Task läuft auf diesem Actor: Wer auf sie wartet, sieht danach schon das neue Token.
        let task = Task<StoredToken, any Error> {
            defer { refreshTask = nil }
            let fresh: OAuthToken
            do {
                fresh = try await refresher.refresh(refreshToken)
            } catch {
                Self.logger.error("Token-Erneuerung fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
                throw error
            }
            let renewed = StoredToken(
                value: fresh.accessToken,
                kind: token.kind,
                login: token.login,
                expiresAt: fresh.expiresAt,
                // GitHub liefert normalerweise ein neues Refresh-Token; sonst das alte behalten.
                refreshToken: fresh.refreshToken ?? token.refreshToken,
                refreshTokenExpiresAt: fresh.refreshToken != nil ? fresh.refreshTokenExpiresAt : token.refreshTokenExpiresAt
            )
            // Während der Erneuerung abgemeldet oder neu angemeldet? Dann nichts überschreiben.
            guard cached?.value == token.value else { throw GitHubAPIError.unauthorized }
            cached = renewed
            do {
                try store.save(renewed)
            } catch {
                // Im Speicher gilt das neue Token weiter; nach einem Neustart ist eine Anmeldung nötig.
                Self.logger.error("Erneuertes Token nicht gespeichert: \(error.localizedDescription, privacy: .public)")
            }
            let expiry = renewed.expiresAt?.formatted(date: .omitted, time: .shortened) ?? "–"
            Self.logger.info("Token erneuert, gültig bis \(expiry, privacy: .public)")
            return renewed
        }
        refreshTask = task
        return try await task.value
    }
}
