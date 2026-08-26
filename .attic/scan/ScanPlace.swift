import CoreLocation
import Foundation
import Observation

@MainActor
@Observable
final class ScanPlace: NSObject, CLLocationManagerDelegate {
  static let shared = ScanPlace()

  var label: String = ""
  private let manager = CLLocationManager()
  private let geocoder = CLGeocoder()

  override private init() {
    super.init()
    manager.delegate = self
    manager.desiredAccuracy = kCLLocationAccuracyKilometer
  }

  func request() {
    switch manager.authorizationStatus {
    case .notDetermined:
      manager.requestWhenInUseAuthorization()
    case .authorizedAlways, .authorizedWhenInUse:
      manager.requestLocation()
    default:
      break
    }
  }

  nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    let status = manager.authorizationStatus
    Task { @MainActor in
      if status == .authorizedWhenInUse || status == .authorizedAlways {
        self.manager.requestLocation()
      }
    }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    guard let location = locations.last else { return }
    Task { @MainActor in
      guard let place = try? await geocoder.reverseGeocodeLocation(location).first else { return }
      let parts = [place.locality, place.administrativeArea, place.isoCountryCode]
        .compactMap { $0?.nilIfEmpty }
      label = parts.joined(separator: ", ")
    }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
