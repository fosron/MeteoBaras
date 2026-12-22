import CoreLocation
import Foundation

enum LocationStatus: Sendable, Equatable {
    case locating
    case available
    case denied
    case restricted
    case servicesDisabled
    case failed(String)
}

/// Resolves the user's location to the nearest weather place each time a fresh location is requested.
@MainActor
final class LocationUpdater: NSObject, CLLocationManagerDelegate {

    var onPlaceUpdate: ((Place) -> Void)?
    var onStatusChange: ((LocationStatus) -> Void)?

    private let manager = CLLocationManager()
    private var startRequested = false
    private var isUpdating = false
    private var requestGeneration = 0
    private var lastDeliveredPlaceCode: String?
    private var lastReportedStatus: LocationStatus?

    override init() {
        super.init()
        manager.delegate = self
    }

    /// Checks location services/authorization and starts resolving the user's place.
    func start() {
        startRequested = true
        applyAuthorizationState()
    }

    /// Stops location work and discards results from any in-flight lookup.
    func stop() {
        startRequested = false
        requestGeneration += 1
        stopContinuousUpdates()
    }

    /// Re-checks authorization and restarts updates to refresh the location.
    func requestFreshLocation() {
        startRequested = true
        // Explicit requests must always deliver a result, even if it matches
        // the last auto-detected place (e.g. after a manual city override).
        lastDeliveredPlaceCode = nil
        // Re-report the current status so the UI can recover from an earlier
        // terminal state (e.g. "locating" -> "denied" after a manual override).
        lastReportedStatus = nil
        // Restart the subscription so CoreLocation re-evaluates the position
        // instead of relying solely on the existing continuous subscription.
        if isAuthorized {
            stopContinuousUpdates()
        }
        applyAuthorizationState()
    }

    // MARK: - Authorization & updates

    private var isAuthorized: Bool {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            return true
        default:
            return false
        }
    }

    private func startContinuousUpdatesIfNeeded() {
        // With kilometer accuracy and a 1 km filter, macOS often withheld its
        // cached fix, leaving the app without a location for minutes.
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        guard !isUpdating else { return }
        manager.startUpdatingLocation()
        isUpdating = true
    }

    private func stopContinuousUpdates() {
        guard isUpdating else { return }
        manager.stopUpdatingLocation()
        isUpdating = false
    }

    private func applyAuthorizationState() {
        guard CLLocationManager.locationServicesEnabled() else {
            stopContinuousUpdates()
            report(.servicesDisabled)
            return
        }

        switch manager.authorizationStatus {
        case .notDetermined:
            report(.locating)
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            startContinuousUpdatesIfNeeded()
        case .denied:
            stopContinuousUpdates()
            report(.denied)
        case .restricted:
            stopContinuousUpdates()
            report(.restricted)
        @unknown default:
            report(.failed("Unknown location authorization status"))
        }
    }

    private func handleAuthorizationChange() {
        guard startRequested else { return }
        applyAuthorizationState()
    }

    private func report(_ status: LocationStatus) {
        guard lastReportedStatus != status else { return }
        lastReportedStatus = status
        onStatusChange?(status)
    }

    // MARK: - Resolution

    private func resolveNearestPlace(latitude: Double, longitude: Double) {
        guard startRequested else { return }
        requestGeneration += 1
        let generation = requestGeneration
        let coordinates = Coordinates(latitude: latitude, longitude: longitude)

        Task { @MainActor [weak self] in
            do {
                let place = try await WeatherService.shared.findNearestPlace(to: coordinates)
                guard let self, self.requestGeneration == generation else { return }

                if self.lastDeliveredPlaceCode != place.code {
                    self.lastDeliveredPlaceCode = place.code
                    self.onPlaceUpdate?(place)
                }
                self.report(.available)
            } catch {
                guard let self, self.requestGeneration == generation else { return }
                self.report(.failed(error.localizedDescription))
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(60))
                    guard !Task.isCancelled, let self,
                          self.requestGeneration == generation,
                          self.startRequested else { return }
                    self.resolveNearestPlace(latitude: latitude, longitude: longitude)
                }
            }
        }
    }

    private func handleLocationFailure(isDenied: Bool, message: String) {
        guard startRequested else { return }
        if isDenied {
            stopContinuousUpdates()
            report(.denied)
            return
        }

        report(.failed(message))
        if startRequested, isAuthorized {
            startContinuousUpdatesIfNeeded()
        }
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            self?.handleAuthorizationChange()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }

        // CoreLocation on macOS may hand back a cached fix (often minutes or
        // hours old) before any newer one. Use any valid fix so the app does
        // not sit on "Locating…", but keep updates running until a recent one
        // arrives. The periodic refresh starts them again.
        let horizontalAccuracy = location.horizontalAccuracy
        guard horizontalAccuracy > 0, horizontalAccuracy <= 5000 else { return }

        let latitude = location.coordinate.latitude
        let longitude = location.coordinate.longitude
        let isRecent = -location.timestamp.timeIntervalSinceNow < 5 * 60

        Task { @MainActor [weak self] in
            if isRecent {
                self?.stopContinuousUpdates()
            }
            self?.resolveNearestPlace(latitude: latitude, longitude: longitude)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let isDenied = (error as? CLError)?.code == .denied
        let message = error.localizedDescription

        Task { @MainActor [weak self] in
            self?.handleLocationFailure(isDenied: isDenied, message: message)
        }
    }
}
