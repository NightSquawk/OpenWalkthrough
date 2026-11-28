import AVFoundation
import Combine
import CoreLocation
import Foundation
#if canImport(UIKit)
import UIKit
#endif

@MainActor
protocol ScanAuthorizationProvider: AnyObject {
    var cameraAuthorization: AVAuthorizationStatus { get }
    var locationAuthorization: CLAuthorizationStatus { get }
    var locationAccuracy: CLAccuracyAuthorization { get }
    var isApplicationActive: Bool { get }
    var locationAuthorizationChanged: (@MainActor () -> Void)? { get set }
    func requestCamera(completion: @escaping @MainActor (Bool) -> Void)
    func requestLocationWhenInUse()
}

@MainActor
final class ScanPreferences: NSObject, ObservableObject {
    private enum Key {
        static let locationDefault = "scanLocationDefault"
        static let coverage = "showLivePhotoCoverage"
        static let photoSamples = "showLivePhotoSamples"
        static let measuredMesh = "showMeasuredMesh"
    }

    @Published var locationDefault: Bool? {
        didSet {
            if let locationDefault {
                defaults.set(locationDefault, forKey: Key.locationDefault)
            } else {
                defaults.removeObject(forKey: Key.locationDefault)
            }
        }
    }
    @Published var coverageEnabled: Bool {
        didSet { defaults.set(coverageEnabled, forKey: Key.coverage) }
    }
    @Published var photoSamplesEnabled: Bool {
        didSet { defaults.set(photoSamplesEnabled, forKey: Key.photoSamples) }
    }
    @Published var measuredMeshEnabled: Bool {
        didSet { defaults.set(measuredMeshEnabled, forKey: Key.measuredMesh) }
    }

    @Published private(set) var cameraAuthorization: AVAuthorizationStatus = .notDetermined
    @Published private(set) var locationAuthorization: CLAuthorizationStatus = .notDetermined
    @Published private(set) var locationAccuracy: CLAccuracyAuthorization?

    private let defaults: UserDefaults
    private let authorization: any ScanAuthorizationProvider
    private let cameraWaitLimit: Duration
    private let clock = ContinuousClock()
    private var cameraWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var cameraRequest: UUID?
    private var cameraWaitDeadline: Task<Void, Never>?
    private var locationRequestedAt: ContinuousClock.Instant?

    convenience init(defaults: UserDefaults = .standard) {
        self.init(defaults: defaults, authorization: SystemScanAuthorization())
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(self, selector: #selector(didBecomeActive(_:)),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(didEnterBackground(_:)),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        #endif
    }

    init(defaults: UserDefaults, authorization: any ScanAuthorizationProvider,
         cameraWaitLimit: Duration = .seconds(60)) {
        self.defaults = defaults
        self.authorization = authorization
        self.cameraWaitLimit = cameraWaitLimit
        locationDefault = defaults.object(forKey: Key.locationDefault) as? Bool
        coverageEnabled = defaults.object(forKey: Key.coverage) as? Bool ?? true
        photoSamplesEnabled = defaults.bool(forKey: Key.photoSamples)
        measuredMeshEnabled = defaults.bool(forKey: Key.measuredMesh)
        super.init()
        authorization.locationAuthorizationChanged = { [weak self] in
            self?.refreshAuthorization()
        }
        refreshAuthorization()
    }

    func refreshAuthorization() {
        let camera = authorization.cameraAuthorization
        let location = authorization.locationAuthorization
        let accuracy: CLAccuracyAuthorization?
        switch location {
        case .authorizedAlways, .authorizedWhenInUse:
            accuracy = authorization.locationAccuracy
        default:
            accuracy = nil
        }
        if camera != cameraAuthorization { cameraAuthorization = camera }
        if location != locationAuthorization {
            locationRequestedAt = nil
            locationAuthorization = location
        }
        if accuracy != locationAccuracy { locationAccuracy = accuracy }
    }

    /// Call from an explicit scan action. System prompts can temporarily make the app inactive.
    func requestCameraIfNeeded() async -> Bool {
        refreshAuthorization()
        guard !Task.isCancelled, authorization.isApplicationActive else { return false }
        guard cameraRequest != nil || cameraAuthorization == .notDetermined else {
            return cameraAuthorization == .authorized
        }

        let waiter = UUID()
        let granted = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                cameraWaiters[waiter] = continuation
                if cameraRequest == nil { beginCameraRequest() }
            }
        } onCancel: {
            Task { @MainActor in
                self.cameraWaiters.removeValue(forKey: waiter)?.resume(returning: false)
            }
        }
        return granted && !Task.isCancelled
    }

    /// Call after the user enables location. The delegate publishes the eventual decision.
    /// Core Location may leave the status unchanged, so there is no authorization result to await.
    func requestLocationIfNeeded() async {
        refreshAuthorization()
        guard !Task.isCancelled, authorization.isApplicationActive,
              cameraRequest == nil, locationAuthorization == .notDetermined else { return }
        // Coalesce repeated taps while Core Location brings up the system alert.
        if let locationRequestedAt, clock.now - locationRequestedAt < .seconds(3) { return }
        locationRequestedAt = clock.now
        authorization.requestLocationWhenInUse()
    }

    func applicationDidBecomeActive() {
        locationRequestedAt = nil
        refreshAuthorization()
        if cameraRequest == nil, cameraAuthorization == .authorized {
            finishCameraWaiters(granted: true)
        }
    }

    func applicationDidEnterBackground() {
        locationRequestedAt = nil
        finishCameraWaiters(granted: false)
    }

    #if canImport(UIKit)
    @objc private func didBecomeActive(_ notification: Notification) { applicationDidBecomeActive() }
    @objc private func didEnterBackground(_ notification: Notification) { applicationDidEnterBackground() }
    #endif

    private func beginCameraRequest() {
        let request = UUID()
        cameraRequest = request
        cameraWaitDeadline?.cancel()
        cameraWaitDeadline = Task { [weak self, cameraWaitLimit] in
            do { try await Task.sleep(for: cameraWaitLimit) }
            catch { return }
            guard let self else { return }
            if self.cameraRequest == request { self.cameraRequest = nil }
            self.cameraWaitDeadline = nil
            self.finishCameraWaiters(granted: false)
        }
        authorization.requestCamera { [weak self] granted in
            guard let self else { return }
            self.refreshAuthorization()
            guard self.cameraRequest == request else { return }
            self.cameraRequest = nil
            // Wait for the alert dismissal to reactivate the app before the caller requests location.
            if !granted || self.authorization.isApplicationActive {
                self.finishCameraWaiters(granted: granted)
            }
        }
    }

    private func finishCameraWaiters(granted: Bool) {
        if cameraRequest == nil {
            cameraWaitDeadline?.cancel()
            cameraWaitDeadline = nil
        }
        let waiters = cameraWaiters
        cameraWaiters.removeAll()
        for continuation in waiters.values {
            continuation.resume(returning: granted)
        }
    }
}

@MainActor
private final class SystemScanAuthorization: NSObject, ScanAuthorizationProvider, @preconcurrency CLLocationManagerDelegate {
    private let locationManager = CLLocationManager()
    var locationAuthorizationChanged: (@MainActor () -> Void)?
    var cameraAuthorization: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .video) }
    var locationAuthorization: CLAuthorizationStatus { locationManager.authorizationStatus }
    var locationAccuracy: CLAccuracyAuthorization { locationManager.accuracyAuthorization }
    var isApplicationActive: Bool {
        #if canImport(UIKit)
        UIApplication.shared.applicationState == .active
        #else
        true
        #endif
    }

    override init() {
        super.init()
        locationManager.delegate = self
    }

    func requestCamera(completion: @escaping @MainActor (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            Task { @MainActor in completion(granted) }
        }
    }

    func requestLocationWhenInUse() {
        locationManager.requestWhenInUseAuthorization()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        locationAuthorizationChanged?()
    }
}
