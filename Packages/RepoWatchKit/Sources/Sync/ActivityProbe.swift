import Domain
import Foundation
import GitHubAPI

/// Günstiges Änderungssignal zwischen den Takten: das neueste Event je Repo
/// (`GET /repos/{owner}/{repo}/events`, mit ETag). Unveränderte Antworten (`304`) kosten kein Kontingent.
///
/// Ein Repo gilt als geändert, wenn sein neuestes Event jünger ist als die letzte Detail-Abfrage.
/// Neue Issues, Kommentare oder Reviews ändern `pushedAt`/`updatedAt` meist nicht; ohne dieses
/// Signal sähen ruhende Repos sie erst mit ihrem langen Takt.
///
/// GitHub liefert Events mit etwas Verzögerung (meist unter einer Minute). Der reguläre Takt bleibt
/// deshalb das Netz darunter; die Probe holt nur früher, was ohnehin käme.
struct ActivityProbe: Sendable {
    struct Result: Sendable, Equatable {
        var changedIDs: Set<String> = []
        var requests = 0
        var notModified = 0
        var failures = 0
    }

    private struct Event: Decodable, Sendable {
        let createdAt: Date
    }

    private enum Outcome: Sendable {
        case checked(id: String, changed: Bool, notModified: Bool)
        case failed
    }

    let rest: RESTClient

    /// Welche Repos sind für die Probe interessant? Archivierte haben keine Events; Repos ohne
    /// Details oder mit Fehler beim letzten Abruf plant der `RefreshPlanner` ohnehin selbst.
    static func candidates(in repositories: [RepoSnapshot]) -> [RepoSnapshot] {
        repositories.filter { !$0.meta.isArchived && $0.detailsFetchedAt != nil && $0.lastDetailError == nil }
    }

    /// Prüft die Repos parallel (der `HTTPTransport` drosselt). Fehler einzelner Repos werden nur
    /// gezählt: Die Probe ist ein Zusatz, über Abmeldung oder Backoff entscheidet der reguläre Sync.
    func check(_ repositories: [RepoSnapshot]) async -> Result {
        let candidates = Self.candidates(in: repositories)
        return await withTaskGroup(of: Outcome.self) { group in
            for repository in candidates {
                let id = repository.id
                let path = "/repos/\(repository.meta.nameWithOwner)/events"
                // GitHub-Zeitstempel haben nur Sekunden: Ein Event in derselben Sekunde wie der Abruf
                // zählt als neu. Das kostet höchstens einen zusätzlichen Abruf, verpasst aber nichts.
                let fetchedAt = (repository.detailsFetchedAt ?? .distantPast).timeIntervalSince1970.rounded(.down)
                group.addTask { [rest] in
                    do {
                        let response = try await rest.get(
                            path, query: [URLQueryItem(name: "per_page", value: "1")], as: [Event].self
                        )
                        let latest = response.value.map(\.createdAt).max()
                        return .checked(id: id, changed: latest.map { $0.timeIntervalSince1970 >= fetchedAt } ?? false, notModified: response.isFromCache)
                    } catch {
                        return .failed
                    }
                }
            }
            var result = Result()
            for await outcome in group {
                result.requests += 1
                switch outcome {
                case .checked(let id, let changed, let notModified):
                    if changed { result.changedIDs.insert(id) }
                    if notModified { result.notModified += 1 }
                case .failed:
                    result.failures += 1
                }
            }
            return result
        }
    }
}
