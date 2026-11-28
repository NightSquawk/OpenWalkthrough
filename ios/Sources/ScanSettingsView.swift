import AVFoundation
import CoreLocation
import SwiftUI
import UIKit

struct ScanSettingsView<Diagnostics: View, CameraSettings: View>: View {
    @ObservedObject var preferences: ScanPreferences
    @ViewBuilder var diagnostics: () -> Diagnostics
    @ViewBuilder var cameraSettings: () -> CameraSettings
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    Text(cameraStatus)
                } label: {
                    Label("Camera", systemImage: "camera")
                }
                if preferences.cameraAuthorization == .notDetermined {
                    Button("Request camera access") {
                        Task { _ = await preferences.requestCameraIfNeeded() }
                    }
                }

                LabeledContent {
                    Text(locationStatus)
                } label: {
                    Label("Location", systemImage: "location")
                }
                if preferences.locationAuthorization == .notDetermined {
                    Button("Request location access") {
                        Task { await preferences.requestLocationIfNeeded() }
                    }
                }

                if preferences.cameraAuthorization == .denied || preferences.locationAuthorization == .denied {
                    Button("Open iOS Settings", systemImage: "arrow.up.right.square") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    }
                }
            } header: {
                Text("Permissions")
            }

            Section {
                Toggle("Include site location", isOn: siteLocation)
                Toggle("Live coverage", isOn: $preferences.coverageEnabled)
                Toggle("Photo samples", isOn: $preferences.photoSamplesEnabled)
                Toggle("Measured mesh overlay", isOn: $preferences.measuredMeshEnabled)
            } header: {
                Text("Scan defaults")
            } footer: {
                Text("Location adds a site fix to the scan when available. Live coverage marks areas that need another photo.")
            }
            Section("Shared library") {
                NavigationLink { SharedServerSettingsView() } label: {
                    Label("Sharing server", systemImage: "network")
                }
            }
            Section("AI photo review") {
                NavigationLink {
                    AIProxySettingsView()
                } label: {
                    Label("Connection and client access key", systemImage: "key")
                }
            }
            cameraSettings()
            Section {
                NavigationLink(destination: diagnostics) {
                    Label("Scan diagnostics", systemImage: "waveform.path.ecg")
                }
            }
        }
        .navigationTitle("Settings")
        .onAppear { preferences.refreshAuthorization() }
    }

    private var siteLocation: Binding<Bool> {
        Binding(
            get: { preferences.locationDefault ?? false },
            set: { enabled in
                preferences.locationDefault = enabled
                if enabled, preferences.locationAuthorization == .notDetermined {
                    Task { await preferences.requestLocationIfNeeded() }
                }
            }
        )
    }

    private var cameraStatus: LocalizedStringKey {
        switch preferences.cameraAuthorization {
        case .notDetermined: "Not requested"
        case .authorized: "Allowed"
        case .denied: "Denied"
        case .restricted: "Restricted"
        @unknown default: "Unavailable"
        }
    }

    private var locationStatus: String {
        switch preferences.locationAuthorization {
        case .notDetermined: return "Not requested"
        case .authorizedAlways, .authorizedWhenInUse:
            let access = preferences.locationAuthorization == .authorizedAlways ? "Always" : "While in use"
            return preferences.locationAccuracy == .reducedAccuracy ? "\(access) · Approximate" : access
        case .denied: return "Denied"
        case .restricted: return "Restricted"
        @unknown default: return "Unavailable"
        }
    }
}
