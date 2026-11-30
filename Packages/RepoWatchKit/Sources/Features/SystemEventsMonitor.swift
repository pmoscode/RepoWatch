import AppKit
import Network

/// Meldet Ereignisse rund um Ruhezustand und Netzwerk (Konzept 4.2).
///
/// Wichtig ist der Unterschied zwischen DarkWake (Power Nap, Deckel zu, Bildschirm aus) und
/// echtem Aufwachen: Im DarkWake läuft die App kurz weiter, soll aber nicht synchronisieren.
/// Als „wach“ gilt daher erst, wenn die Bildschirme wieder an sind.
@MainActor
final class SystemEventsMonitor {
    private let onSleep: @MainActor () -> Void
    private let onWake: @MainActor () -> Void
    private var observers: [NSObjectProtocol] = []
    private let pathMonitor = NWPathMonitor()
    private var wasOffline = false
    private var isAsleep = false

    init(onSleep: @escaping @MainActor () -> Void, onWake: @escaping @MainActor () -> Void) {
        self.onSleep = onSleep
        self.onWake = onWake

        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemWillSleep() }
        })
        // `didWake` kommt auch im DarkWake; erst `screensDidWake` heißt, dass jemand davor sitzt.
        observers.append(center.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensDidWake() }
        })

        pathMonitor.pathUpdateHandler = { [weak self] path in
            let isOnline = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(isOnline: isOnline) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "de.pmoscode.repowatch.network"))
    }

    isolated deinit {
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        pathMonitor.cancel()
    }

    private func systemWillSleep() {
        isAsleep = true
        onSleep()
    }

    private func screensDidWake() {
        // Bildschirme wachen auch ohne Ruhezustand auf (nur Display aus); das schadet nicht.
        isAsleep = false
        onWake()
    }

    private func networkChanged(isOnline: Bool) {
        defer { wasOffline = !isOnline }
        if isOnline && wasOffline && !isAsleep {
            onWake()
        }
    }
}
