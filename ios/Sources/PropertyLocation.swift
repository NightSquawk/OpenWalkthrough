import Foundation

struct PropertyLabels: Decodable, Equatable {
    fileprivate static let metadataFilename = "Property.json"
    static let didSave = Notification.Name("SavedPropertyLabelsDidSave")

    let propertyName: String?
    let streetAddress: String?
    let unit: String?

    init(propertyName: String? = nil, unit: String? = nil, streetAddress: String? = nil) {
        self.streetAddress = Self.clean(streetAddress)
        self.propertyName = Self.clean(propertyName)
        self.unit = Self.clean(unit)
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(propertyName: try values.decodeIfPresent(String.self, forKey: .propertyName),
                  unit: try values.decodeIfPresent(String.self, forKey: .unit),
                  streetAddress: try values.decodeIfPresent(String.self, forKey: .streetAddress))
    }

    private enum CodingKeys: String, CodingKey {
        case propertyName, unit, streetAddress
    }

    static func read(from directory: URL) -> Self {
        guard let data = try? Data(contentsOf: directory.appending(path: metadataFilename)),
              let labels = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return labels
    }

    private static func clean(_ label: String?) -> String? {
        let value = label?.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
        return value.isEmpty ? nil : value
    }
}

#if os(iOS)
import CoreLocation
import SwiftUI
import UIKit

private struct PropertyMetadata: Codable {
    var propertyName = ""
    var streetAddress = ""
    var unit = ""
    var siteFix: SiteFix?
    var locationNote: String?

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        propertyName = try values.decodeIfPresent(String.self, forKey: .propertyName) ?? ""
        unit = try values.decodeIfPresent(String.self, forKey: .unit) ?? ""
        streetAddress = try values.decodeIfPresent(String.self, forKey: .streetAddress) ?? ""
        siteFix = try values.decodeIfPresent(SiteFix.self, forKey: .siteFix)
        locationNote = try values.decodeIfPresent(String.self, forKey: .locationNote)
    }

    static func load(from directory: URL) throws -> Self {
        let data: Data
        do {
            data = try Data(contentsOf: directory.appending(path: PropertyLabels.metadataFilename))
        } catch CocoaError.fileReadNoSuchFile {
            return Self()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Self.self, from: data)
    }

    mutating func setLabels(propertyName: String, unit: String, streetAddress: String) {
        self.streetAddress = streetAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        self.propertyName = propertyName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.unit = unit.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func write(to directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: directory.appending(path: PropertyLabels.metadataFilename), options: .atomic)
    }
}

// Keep only the most accurate recent fix, breaking accuracy ties by capture time.
// This data belongs to the scan package, outside its media and tour exports.
private struct SiteFix: Codable {
    let latitude: Double
    let longitude: Double
    let horizontalAccuracyMeters: Double
    let timestamp: Date
    let reducedAccuracy: Bool

    init?(location: CLLocation, reducedAccuracy: Bool, startedAt: Date, now: Date) {
        let age = now.timeIntervalSince(location.timestamp)
        guard (0...10).contains(age), location.timestamp >= startedAt,
              location.horizontalAccuracy.isFinite, location.horizontalAccuracy >= 0,
              CLLocationCoordinate2DIsValid(location.coordinate) else { return nil }
        latitude = location.coordinate.latitude
        longitude = location.coordinate.longitude
        horizontalAccuracyMeters = location.horizontalAccuracy
        timestamp = location.timestamp
        self.reducedAccuracy = reducedAccuracy
    }

    func isBetter(than other: Self) -> Bool {
        if horizontalAccuracyMeters == other.horizontalAccuracyMeters {
            return timestamp > other.timestamp
        }
        return horizontalAccuracyMeters < other.horizontalAccuracyMeters
    }
}

@MainActor
final class PropertySurvey: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    @Published var propertyName = ""
    @Published var streetAddress = ""
    @Published var unit = ""
    @Published var locationOverride: Bool?
    @Published private(set) var saveIssue: String?

    private struct PendingScan {
        let directory: URL
        let startedAt = Date()
        var metadata: PropertyMetadata
    }

    private let clock = ContinuousClock()
    private var scan: PendingScan?
    private var manager: CLLocationManager?
    private var deadline: ContinuousClock.Instant?
    private var timeout: Task<Void, Never>?
    private var denialCheck: Task<Void, Never>?
    private var sampling = false

    /// Pass the package directory and the resolved location choice for this scan.
    func begin(scanDirectory: URL, includeLocation: Bool) {
        cancel()
        locationOverride = nil
        saveIssue = nil
        var metadata = PropertyMetadata()
        metadata.setLabels(propertyName: propertyName, unit: unit, streetAddress: streetAddress)
        metadata.locationNote = includeLocation ? "A fresh location fix was unavailable." : "Location was off for this scan."
        scan = PendingScan(directory: scanDirectory, metadata: metadata)
        checkpoint()
        guard includeLocation, UIApplication.shared.applicationState != .background else { return }

        let manager = CLLocationManager()
        manager.allowsBackgroundLocationUpdates = false
        self.manager = manager
        scheduleTimeout(manager, seconds: manager.authorizationStatus == .notDetermined ? 60 : 15)
        NotificationCenter.default.addObserver(self, selector: #selector(didEnterBackground(_:)),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        manager.delegate = self
        locationManagerDidChangeAuthorization(manager)
    }

    private func scheduleTimeout(_ manager: CLLocationManager, seconds: Int) {
        timeout?.cancel()
        let deadline = clock.now.advanced(by: .seconds(seconds))
        self.deadline = deadline
        timeout = Task { [weak self, weak manager] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            guard let self, let manager, self.manager === manager else { return }
            self.stopLocation()
        }
    }

    func finish() {
        stopLocation()
        checkpoint()
        self.scan = nil
    }

    private func checkpoint() {
        guard let scan else { return }
        do {
            try scan.metadata.write(to: scan.directory)
            saveIssue = nil
        } catch {
            saveIssue = "Couldn't save the property details. \(error.localizedDescription)"
        }
    }

    func cancel() {
        stopLocation()
        scan = nil
    }

    nonisolated static func title(in directory: URL) -> String? {
        let metadata = PropertyLabels.read(from: directory)
        let labels = [metadata.propertyName ?? metadata.streetAddress, metadata.unit].compactMap { $0 }
        guard !labels.isEmpty else { return nil }
        let title = labels.joined(separator: " · ")
        return title.count > 80 ? String(title.prefix(79)) + "…" : title
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard canReceive(from: manager) else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            denialCheck?.cancel()
            denialCheck = nil
            let reduced = manager.accuracyAuthorization == .reducedAccuracy
            manager.desiredAccuracy = reduced ? kCLLocationAccuracyReduced : kCLLocationAccuracyNearestTenMeters
            if scan?.metadata.siteFix == nil || (reduced && scan?.metadata.siteFix?.reducedAccuracy == false) {
                recordUnavailableLocation(reduced ? "A fresh approximate location fix was unavailable." :
                                            "A fresh location fix was unavailable.")
            }
            if !sampling {
                sampling = true
                scheduleTimeout(manager, seconds: 15)
                manager.startUpdatingLocation()
            }
        case .notDetermined:
            recordUnavailableLocation("Location permission was still pending for this scan.")
            if sampling || denialCheck != nil { stopLocation() }
        case .denied:
            handleDeniedLocation(from: manager)
        case .restricted:
            recordUnavailableLocation("Location permission was restricted on this iPhone.")
            stopLocation()
        @unknown default:
            recordUnavailableLocation("Location permission was unavailable for this scan.")
            stopLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard canReceive(from: manager), sampling, let startedAt = scan?.startedAt,
              manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways
        else { return }
        let reduced = manager.accuracyAuthorization == .reducedAccuracy
        if reduced && scan?.metadata.siteFix?.reducedAccuracy == false {
            recordUnavailableLocation("A fresh approximate location fix was unavailable.")
        }
        let now = Date()
        for location in locations {
            guard let fix = SiteFix(location: location, reducedAccuracy: reduced,
                                    startedAt: startedAt, now: now) else { continue }
            if let best = scan?.metadata.siteFix, !fix.isBetter(than: best) {
                continue
            }
            let first = scan?.metadata.siteFix == nil
            scan?.metadata.siteFix = fix
            scan?.metadata.locationNote = nil
            if first { checkpoint() }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard canReceive(from: manager) else { return }
        switch (error as? CLError)?.code {
        case .locationUnknown:
            break // A later update can still provide a fix within the capture window.
        case .denied:
            handleDeniedLocation(from: manager)
        default:
            stopLocation()
        }
    }

    private func recordUnavailableLocation(_ note: String) {
        guard scan?.metadata.siteFix != nil || scan?.metadata.locationNote != note else { return }
        scan?.metadata.siteFix = nil
        scan?.metadata.locationNote = note
        checkpoint()
    }

    private func handleDeniedLocation(from manager: CLLocationManager) {
        guard denialCheck == nil else { return }
        if sampling {
            sampling = false
            manager.stopUpdatingLocation()
        }
        recordUnavailableLocation("Location access was denied or Location Services were disabled.")
        denialCheck = Task { [weak self, weak manager] in
            // Core Location's device-wide query can block while it contacts the system service.
            let servicesEnabled = await Task.detached { CLLocationManager.locationServicesEnabled() }.value
            guard !Task.isCancelled, let self, let manager, self.canReceive(from: manager) else { return }
            self.recordUnavailableLocation(servicesEnabled ? "Location permission was denied for this scan." :
                                            "Location Services were disabled on this iPhone.")
            self.stopLocation()
        }
    }

    private func canReceive(from manager: CLLocationManager) -> Bool {
        guard scan != nil, self.manager === manager, let deadline else { return false }
        guard clock.now < deadline, UIApplication.shared.applicationState != .background else {
            stopLocation()
            return false
        }
        return true
    }

    @objc private func didEnterBackground(_ notification: Notification) {
        stopLocation()
    }

    private func stopLocation() {
        guard let manager else { return }
        self.manager = nil
        deadline = nil
        timeout?.cancel()
        timeout = nil
        denialCheck?.cancel()
        denialCheck = nil
        sampling = false
        NotificationCenter.default.removeObserver(self, name: UIApplication.didEnterBackgroundNotification, object: nil)
        manager.delegate = nil
        manager.stopUpdatingLocation()
    }
}

@MainActor
struct PropertySetupView: View {
    @ObservedObject var survey: PropertySurvey
    @ObservedObject var preferences: ScanPreferences

    var body: some View {
        Form {
            Section("Property details") {
                TextField("Property name", text: $survey.propertyName)
                TextField("Street address", text: $survey.streetAddress).textContentType(.fullStreetAddress)
                TextField("Unit", text: $survey.unit)
            }
            Section {
                Picker("Site location", selection: $survey.locationOverride) {
                    Text("Use Settings").tag(nil as Bool?)
                    Text("On for this scan").tag(true as Bool?)
                    Text("Off for this scan").tag(false as Bool?)
                }
            } footer: {
                if let savedDefault = preferences.locationDefault {
                    Text(savedDefault ? "Settings has site location on." : "Settings has site location off.")
                } else if survey.locationOverride == nil {
                    Text("When you tap Scan, you can choose a location default for future visits.")
                } else {
                    Text("This choice applies to the next scan only.")
                }
                Text("When on, saves one location on this iPhone if a fresh fix is available at the start of the scan.")
            }
        }
        .navigationTitle("Scan Property")
    }
}

@MainActor
struct SavedPropertyView: View {
    let scanDirectory: URL
    @State private var metadata: PropertyMetadata?
    @State private var propertyName = ""
    @State private var streetAddress = ""
    @State private var unit = ""
    @State private var issue: String?

    var body: some View {
        Form {
            if let metadata {
                Section("Property details") {
                    TextField("Property name", text: $propertyName)
                    TextField("Street address", text: $streetAddress).textContentType(.fullStreetAddress)
                    TextField("Unit", text: $unit)
                    Button("Save Labels", action: saveLabels)
                        .disabled(propertyName == metadata.propertyName && unit == metadata.unit && streetAddress == metadata.streetAddress)
                }
                Section("Site location") {
                    if let fix = metadata.siteFix {
                        LabeledContent("Latitude", value: fix.latitude.formatted(.number.precision(.fractionLength(0...5))))
                        LabeledContent("Longitude", value: fix.longitude.formatted(.number.precision(.fractionLength(0...5))))
                        LabeledContent("Horizontal accuracy", value: "\(fix.horizontalAccuracyMeters.formatted(.number.precision(.fractionLength(0...1)))) m")
                        if fix.reducedAccuracy { LabeledContent("Location permission", value: "Approximate") }
                        LabeledContent("Captured", value: fix.timestamp.formatted(date: .abbreviated, time: .standard))
                    } else {
                        Text(metadata.locationNote ?? "No location saved")
                    }
                }
            }
            if let issue { Text(issue).foregroundStyle(.secondary) }
        }
        .navigationTitle("Property Details")
        .task(id: scanDirectory) { load() }
    }

    private func load() {
        do {
            let saved = try PropertyMetadata.load(from: scanDirectory)
            metadata = saved
            propertyName = saved.propertyName
            streetAddress = saved.streetAddress
            unit = saved.unit
            issue = nil
        } catch {
            metadata = nil
            issue = "Couldn't read the property details. \(error.localizedDescription)"
        }
    }

    private func saveLabels() {
        do {
            var saved = try PropertyMetadata.load(from: scanDirectory)
            saved.setLabels(propertyName: propertyName, unit: unit, streetAddress: streetAddress)
            try saved.write(to: scanDirectory)
            metadata = saved
            propertyName = saved.propertyName
            streetAddress = saved.streetAddress
            unit = saved.unit
            issue = nil
            NotificationCenter.default.post(name: PropertyLabels.didSave, object: scanDirectory)
        } catch {
            issue = "Couldn't save the property labels. \(error.localizedDescription)"
        }
    }
}
#endif
