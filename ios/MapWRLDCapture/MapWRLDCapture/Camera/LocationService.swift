import CoreLocation
import ImageIO

/// Where each photo was taken: GPS position (with its accuracy) and compass heading, sampled at the shutter.
///
/// Accuracy is what Core Location reports. Near buildings, GPS is typically several metres off and
/// can be much worse beside tall walls (multipath), so the position identifies the capture spot and
/// sanity-checks it (e.g. "on the outside of this wall"). It is NOT used to align photos to walls:
/// corners and feature matching do that.
@MainActor
final class LocationService: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var latest: CLLocation?
    @Published private(set) var heading: CLHeading?
    @Published private(set) var authorized = false
    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        manager.headingOrientation = .portrait
    }

    func start() {
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
        manager.startUpdatingLocation()
        if CLLocationManager.headingAvailable() { manager.startUpdatingHeading() }
    }

    func stop() {
        manager.stopUpdatingLocation()
        manager.stopUpdatingHeading()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let ok = [.authorizedWhenInUse, .authorizedAlways].contains(manager.authorizationStatus)
        let precise = manager.accuracyAuthorization == .fullAccuracy
        Task { @MainActor in
            self.authorized = ok && precise
            if ok { manager.startUpdatingLocation() }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        Task { @MainActor in self.latest = last }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        Task { @MainActor in self.heading = newHeading }
    }

    /// Snapshot for capture.json. Nil when there is no fix, or the fix is older than 30 s
    /// (a stale position is worse than none).
    func snapshot(at date: Date = Date(), interfaceOrientation: String) -> CaptureDocument.Location? {
        guard let fix = latest, fix.horizontalAccuracy >= 0, date.timeIntervalSince(fix.timestamp) < 30 else { return nil }
        let precise = manager.accuracyAuthorization == .fullAccuracy
        return CaptureDocument.Location(
            latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude,
            horizontalAccuracyM: fix.horizontalAccuracy,
            altitudeMslM: fix.verticalAccuracy >= 0 ? fix.altitude : nil,
            ellipsoidalAltitudeM: fix.verticalAccuracy >= 0 ? fix.ellipsoidalAltitude : nil,
            verticalAccuracyM: fix.verticalAccuracy >= 0 ? fix.verticalAccuracy : nil,
            fixTimestamp: ISO8601DateFormatter.field.string(from: fix.timestamp),
            fixAgeS: date.timeIntervalSince(fix.timestamp),
            speedMps: fix.speed >= 0 ? fix.speed : nil,
            trueHeadingDeg: heading.flatMap { $0.trueHeading >= 0 ? $0.trueHeading : nil },
            magneticHeadingDeg: heading.map(\.magneticHeading),
            headingAccuracyDeg: heading.flatMap { $0.headingAccuracy >= 0 ? $0.headingAccuracy : nil },
            headingReference: "device top edge (CLLocationManager.headingOrientation = portrait), as reported by Core Location",
            interfaceOrientation: interfaceOrientation,
            precise: precise,
            source: "corelocation")
    }

    /// EXIF GPS dictionary (ImageIO keys) so the image file itself records where it was taken.
    nonisolated static func exifGPS(_ l: CaptureDocument.Location) -> [String: Any] {
        let utc = ISO8601DateFormatter.field.date(from: l.fixTimestamp) ?? Date()
        let date = DateFormatter()
        date.timeZone = TimeZone(identifier: "UTC")
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy:MM:dd"
        let time = DateFormatter()
        time.timeZone = date.timeZone
        time.locale = date.locale
        time.dateFormat = "HH:mm:ss.SS"
        var gps: [String: Any] = [
            kCGImagePropertyGPSLatitude as String: abs(l.latitude),
            kCGImagePropertyGPSLatitudeRef as String: l.latitude >= 0 ? "N" : "S",
            kCGImagePropertyGPSLongitude as String: abs(l.longitude),
            kCGImagePropertyGPSLongitudeRef as String: l.longitude >= 0 ? "E" : "W",
            kCGImagePropertyGPSHPositioningError as String: l.horizontalAccuracyM,
            kCGImagePropertyGPSDateStamp as String: date.string(from: utc),
            kCGImagePropertyGPSTimeStamp as String: time.string(from: utc),
            kCGImagePropertyGPSMapDatum as String: "WGS-84",
        ]
        if let alt = l.altitudeMslM {
            gps[kCGImagePropertyGPSAltitude as String] = abs(alt)
            gps[kCGImagePropertyGPSAltitudeRef as String] = alt >= 0 ? 0 : 1
        }
        if let heading = l.trueHeadingDeg {
            gps[kCGImagePropertyGPSImgDirection as String] = heading
            gps[kCGImagePropertyGPSImgDirectionRef as String] = "T"
        }
        return gps
    }
}
