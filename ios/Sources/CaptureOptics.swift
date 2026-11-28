import ARKit
import AVFoundation
import Foundation

enum CaptureOptics {
    enum Lens: String, CaseIterable, Identifiable {
        case automatic, ultraWide, wide, telephoto

        var id: Self { self }
        var title: String {
            switch self {
            case .automatic: return "Automatic"
            case .ultraWide: return "Ultra Wide"
            case .wide: return "Wide"
            case .telephoto: return "Telephoto"
            }
        }

        fileprivate var deviceType: AVCaptureDevice.DeviceType? {
            switch self {
            case .automatic: return nil
            case .ultraWide: return .builtInUltraWideCamera
            case .wide: return .builtInWideAngleCamera
            case .telephoto: return .builtInTelephotoCamera
            }
        }
    }

    static var choices: [Lens] {
        let formats = ARWorldTrackingConfiguration.supportedVideoFormats
        return Lens.allCases.filter { $0 == .automatic || format(for: $0, in: formats) != nil }
    }

    /// ARKit orders its formats by preference. AVFoundation discovery alone does not establish
    /// that a rear camera can supply the image and depth for this world-tracking configuration.
    static func format(for lens: Lens, in formats: [ARConfiguration.VideoFormat]) -> ARConfiguration.VideoFormat? {
        guard let type = lens.deviceType else { return nil }
        return formats.first { $0.captureDevicePosition == .back && $0.captureDeviceType == type }
    }

    static func title(for format: ARConfiguration.VideoFormat) -> String {
        if let lens = Lens.allCases.first(where: { $0.deviceType == format.captureDeviceType }) {
            return lens.title
        }
        switch format.captureDeviceType {
        case .builtInLiDARDepthCamera: return "LiDAR camera"
        case .builtInTripleCamera: return "Triple camera"
        case .builtInDualWideCamera: return "Dual wide camera"
        case .builtInDualCamera: return "Dual camera"
        default: return "Camera"
        }
    }

    /// Measured in the native landscape sensor image, before portrait rotation and view cropping.
    static func fieldOfViewDegrees(width: CGFloat, principalX: Float, focalX: Float) -> Double? {
        let w = Double(width), cx = Double(principalX), fx = Double(focalX)
        guard w.isFinite, cx.isFinite, fx.isFinite, w > 0, fx > 0, cx > 0, cx < w else { return nil }
        return (atan(cx / fx) + atan((w - cx) / fx)) * 180 / .pi
    }

    @discardableResult
    static func writeCapabilityReport() -> Bool {
        let formats = ARWorldTrackingConfiguration.supportedVideoFormats
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera, .builtInLiDARDepthCamera],
            mediaType: .video, position: .back
        ).devices
        func describe(_ format: ARConfiguration.VideoFormat) -> [String: Any] {
            ["captureDeviceType": format.captureDeviceType.rawValue,
             "position": format.captureDevicePosition == .back ? "back" : (format.captureDevicePosition == .front ? "front" : "unspecified"),
             "width": Int(format.imageResolution.width), "height": Int(format.imageResolution.height),
             "fps": format.framesPerSecond, "recommendedForHighResolutionStills": format.isRecommendedForHighResolutionFrameCapturing]
        }
        let report: [String: Any] = [
            "rearCameraHardware": devices.map { $0.deviceType.rawValue },
            "worldTrackingFormats": formats.map(describe),
            "selectableScanLenses": choices.map(\.rawValue),
            "supportsSceneDepth": ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth),
            "supportsMesh": ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh),
            "defaultFormat": formats.first.map(describe) as Any? ?? NSNull()
        ]
        do {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("capture-optics.json")
            let json = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            try json.write(to: file, options: [.atomic, .completeFileProtection])
            return true
        } catch { return false }
    }
}
