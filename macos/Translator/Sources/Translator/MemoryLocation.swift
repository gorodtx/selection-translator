import CoreLocation
import MapKit
import Observation
import TranslatorCore

enum MemoryLocationMode: String, CaseIterable {
    case manual, editor, translation
    static let key = "memoryLocationMode"

    var title: String {
        switch self {
        case .manual: return "Manual"
        case .editor: return "When editing a scene"
        case .translation: return "On each translation"
        }
    }
}

struct NearbyPlace: Identifiable, Equatable {
    let name: String
    let city: String
    var id: String { name + " · " + city }
}

/// One fix, one encounter. Only place labels leave this object.
@MainActor
@Observable
final class MemoryLocation: NSObject, @preconcurrency CLLocationManagerDelegate {
    private(set) var nearby: [NearbyPlace] = []
    private(set) var message: String?
    private(set) var current: NearbyPlace?
    private var manager: CLLocationManager?
    private var resolution: Task<Void, Never>?
    private var search: MKLocalSearch?
    private var reverse: MKReverseGeocodingRequest?
    private var token = UUID()
    private var requestedAuthorization = false
    private var timeout: Task<Void, Never>?

    func cancel() {
        token = UUID()
        manager?.stopUpdatingLocation()
        manager?.delegate = nil
        manager = nil
        resolution?.cancel()
        search?.cancel()
        reverse?.cancel()
        resolution = nil
        search = nil
        reverse = nil
        current = nil
        nearby = []
        message = nil
        requestedAuthorization = false
        timeout?.cancel()
        timeout = nil
    }

    func request() {
        cancel()
        guard !AppDefaults.isIsolated else {
            message = "Location is unavailable. Enter a place manually."
            return
        }
        let manager = CLLocationManager()
        self.manager = manager
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.delegate = self
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self else { return }
            self.cancel()
            self.message = "Location timed out. Enter a place manually."
        }
        message = "Finding nearby places…"
        if manager.authorizationStatus == .notDetermined {
            requestedAuthorization = true
            manager.requestWhenInUseAuthorization()
        } else {
            authorize(manager)
        }
    }

    private func authorize(_ sender: CLLocationManager) {
        guard manager === sender else { return }
        switch sender.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            if requestedAuthorization {
                requestedAuthorization = false
            }
            sender.requestLocation()
        case .denied, .restricted:
            cancel()
            message = "Location access is off. Enter a place manually."
        default: break
        }
    }

    func locationManagerDidChangeAuthorization(_ sender: CLLocationManager) {
        if requestedAuthorization || sender.authorizationStatus == .denied || sender.authorizationStatus == .restricted {
            authorize(sender)
        }
    }

    func locationManager(_ sender: CLLocationManager, didFailWithError error: Error) {
        guard manager === sender else { return }
        cancel()
        message = "Location unavailable. Enter a place manually."
    }

    func locationManager(_ sender: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manager === sender else { return }
        sender.delegate = nil
        manager = nil
        guard let fix = locations.last, abs(fix.timestamp.timeIntervalSinceNow) <= 90,
              (0...150).contains(fix.horizontalAccuracy) else {
            cancel()
            message = "This location is too old or imprecise. Enter a place manually."
            return
        }
        let id = token
        let request = MKLocalPointsOfInterestRequest(center: fix.coordinate, radius: 200)
        let search = MKLocalSearch(request: request)
        let reverse = MKReverseGeocodingRequest(location: fix)
        self.search = search
        self.reverse = reverse
        resolution = Task {
            async let results = try? search.start().mapItems
            async let address = try? reverse?.mapItems
            let (items, addresses) = await (results, address)
            guard !Task.isCancelled, self.token == id else { return }
            self.timeout?.cancel()
            self.timeout = nil
            self.search = nil
            self.reverse = nil
            let city = addresses?.first?.addressRepresentations?.cityName ?? ""
            let ordered = (items ?? []).sorted { $0.location.distance(from: fix) < $1.location.distance(from: fix) }
            var names = Set<String>()
            self.nearby = ordered.prefix(8).compactMap { item in
                guard let name = item.name, !name.isEmpty else { return nil }
                guard names.insert(name).inserted else { return nil }
                return NearbyPlace(name: name, city: city)
            }
            // A point of interest near a fix is a suggestion, not proof of a visit.
            if let address = addresses?.first, address.pointOfInterestCategory != nil,
               let name = address.name, !name.isEmpty, name != city {
                self.current = NearbyPlace(name: name, city: city)
            }
            self.message = self.nearby.isEmpty && self.current == nil ? "Enter a place manually." : nil
        }
    }
}
