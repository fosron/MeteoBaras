import Cocoa

@MainActor
class App: NSObject, NSApplicationDelegate {

    private let statusBarManager = StatusBarManager()
    private let locationUpdater = LocationUpdater()
    private var wakeObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusBarManager.onRequestLocation = { [weak locationUpdater] in
            Task { @MainActor in
                locationUpdater?.requestFreshLocation()
            }
        }

        statusBarManager.onStopLocationUpdates = { [weak locationUpdater] in
            Task { @MainActor in
                locationUpdater?.stop()
            }
        }

        locationUpdater.onPlaceUpdate = { [weak statusBarManager] place in
            Task { @MainActor in
                statusBarManager?.handleLocatedPlace(place)
            }
        }

        locationUpdater.onStatusChange = { [weak statusBarManager] status in
            Task { @MainActor in
                statusBarManager?.handleLocationStatus(status)
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak statusBarManager] _ in
            Task { @MainActor in
                statusBarManager?.refreshWeather()
            }
        }

        if !statusBarManager.isUsingManualCity {
            locationUpdater.start()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }
}
