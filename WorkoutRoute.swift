import CoreLocation
import Foundation

struct WorkoutGPSFix: Equatable {
    let time: Date
    let latitude: Double
    let longitude: Double
    let accuracy: Double

    init?(time: Date, latitude: Double, longitude: Double, accuracy: Double) {
        guard time.timeIntervalSince1970.isFinite, (-90...90).contains(latitude),
              (-180...180).contains(longitude), (0...25).contains(accuracy) else { return nil }
        self.time = time
        self.latitude = latitude
        self.longitude = longitude
        self.accuracy = accuracy
    }

    func distance(to other: Self) -> Double {
        let first = CLLocation(latitude: latitude, longitude: longitude)
        let second = CLLocation(latitude: other.latitude, longitude: other.longitude)
        return first.distance(from: second)
    }
}

struct WorkoutRoute {
    let segments: [[WorkoutGPSFix]]
    let meters: Double
    let latestFix: Date?

    init(fixes: [WorkoutGPSFix], kind: WorkoutKind) {
        var segments: [[WorkoutGPSFix]] = []
        var segment: [WorkoutGPSFix] = []
        var distance: Double = 0
        var previous: WorkoutGPSFix?

        for fix in fixes {
            guard let last = previous, let anchor = segment.last else {
                segment = [fix]
                previous = fix
                continue
            }
            let gap = fix.time.timeIntervalSince(last.time)
            guard gap > 0 else { continue }
            previous = fix

            if gap > 25 || last.distance(to: fix) > kind.gpsSpeedLimit * gap + last.accuracy + fix.accuracy {
                if segment.count > 1 { segments.append(segment) }
                segment = [fix]
                continue
            }

            // Leave the anchor in place while motion is within the error radius.
            let step = anchor.distance(to: fix)
            let minimumMovement = max(4, max(anchor.accuracy, fix.accuracy) * 0.6)
            guard step >= minimumMovement else { continue }
            distance += step
            segment.append(fix)
        }
        if segment.count > 1 { segments.append(segment) }
        self.segments = segments
        meters = distance
        latestFix = previous?.time
    }
}

enum WorkoutGPSStatus: Equatable {
    case off, needsPermission, denied, reducedAccuracy, waitingForFix, recording, unavailable
}

final class WorkoutLocationRecorder: NSObject, CLLocationManagerDelegate {
    var onFixes: ((Int64, [WorkoutGPSFix]) -> Void)?
    var onStatus: ((WorkoutGPSStatus) -> Void)?
    private let manager = CLLocationManager()
    private var workout: Workout?
    private var started = false

    override init() {
        super.init()
        manager.activityType = .fitness
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        #if os(iOS)
        manager.pausesLocationUpdatesAutomatically = false
        #endif
        manager.delegate = self
    }

    func setWorkout(_ workout: Workout?, requestPermission: Bool = false) {
        if self.workout?.id != workout?.id { stopUpdates() }
        self.workout = workout
        reconcile(requestPermission: requestPermission)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        reconcile(requestPermission: false)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard started, let workout else { return }
        let now = Date()
        let fixes = locations.compactMap { location -> WorkoutGPSFix? in
            guard location.timestamp >= workout.start, location.timestamp <= now
            else { return nil }
            return WorkoutGPSFix(time: location.timestamp, latitude: location.coordinate.latitude,
                                 longitude: location.coordinate.longitude, accuracy: location.horizontalAccuracy)
        }
        guard !fixes.isEmpty else { return }
        onFixes?(workout.id, fixes)
        onStatus?(.recording)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard workout != nil else { return }
        if (error as? CLError)?.code == .denied {
            stopUpdates()
            onStatus?(.denied)
        } else {
            onStatus?(.waitingForFix)
        }
    }

    private func reconcile(requestPermission: Bool) {
        guard workout?.recordsRoute == true else {
            stopUpdates()
            onStatus?(.off)
            return
        }
        switch manager.authorizationStatus {
        case .notDetermined:
            onStatus?(.needsPermission)
            if requestPermission { manager.requestWhenInUseAuthorization() }
        case .restricted, .denied:
            stopUpdates()
            onStatus?(.denied)
        case .authorizedAlways, .authorizedWhenInUse:
            guard manager.accuracyAuthorization == .fullAccuracy else {
                stopUpdates()
                onStatus?(.reducedAccuracy)
                return
            }
            guard !started else { return }
            #if os(iOS)
            manager.allowsBackgroundLocationUpdates = true
            manager.showsBackgroundLocationIndicator = true
            #endif
            onStatus?(.waitingForFix)
            started = true
            manager.startUpdatingLocation()
        @unknown default:
            stopUpdates()
            onStatus?(.unavailable)
        }
    }

    private func stopUpdates() {
        guard started else { return }
        manager.stopUpdatingLocation()
        #if os(iOS)
        manager.allowsBackgroundLocationUpdates = false
        #endif
        started = false
    }
}
