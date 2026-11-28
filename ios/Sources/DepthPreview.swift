import ARKit
import CoreGraphics
import CoreVideo
import SwiftUI

struct DepthPreview {
    static let nearMeters: Float = 0.3
    static let farMeters: Float = 5
    static let farGray: UInt8 = 48

    let image: CGImage
    let centerMeters: Float?
    let centerConfidence: ARConfidenceLevel?

    init?(frame: ARFrame) {
        guard let depth = frame.sceneDepth else { return nil }
        let map = depth.depthMap
        guard CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_DepthFloat32,
              CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let source = CVPixelBufferGetBaseAddress(map) else { return nil }
        let sourceWidth = CVPixelBufferGetWidth(map)
        let sourceHeight = CVPixelBufferGetHeight(map)
        let stride = CVPixelBufferGetBytesPerRow(map)
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }

        let scale = min(1, 120.0 / Double(sourceHeight), 160.0 / Double(sourceWidth))
        let width = max(1, Int(Double(sourceHeight) * scale))
        let height = max(1, Int(Double(sourceWidth) * scale))
        let resolution = frame.camera.imageResolution
        let imageFromPortrait = frame.displayTransform(
            for: .portrait,
            viewportSize: CGSize(width: resolution.height, height: resolution.width)
        ).inverted()

        func depthPixel(at portraitPoint: CGPoint) -> (x: Int, y: Int) {
            let pixel = portraitPoint.applying(imageFromPortrait)
            return (
                min(sourceWidth - 1, max(0, Int(pixel.x * CGFloat(sourceWidth)))),
                min(sourceHeight - 1, max(0, Int(pixel.y * CGFloat(sourceHeight))))
            )
        }

        func meters(at pixel: (x: Int, y: Int)) -> Float {
            source.load(fromByteOffset: pixel.y * stride + pixel.x * MemoryLayout<Float>.stride, as: Float.self)
        }

        var gray = Data(count: width * height)
        gray.withUnsafeMutableBytes { (pixels: UnsafeMutableRawBufferPointer) in
            for y in 0..<height {
                let normalizedY = (CGFloat(y) + 0.5) / CGFloat(height)
                for x in 0..<width {
                    let normalizedX = (CGFloat(x) + 0.5) / CGFloat(width)
                    let distance = meters(at: depthPixel(at: CGPoint(x: normalizedX, y: normalizedY)))
                    guard distance.isFinite, distance > 0 else { continue }
                    let fraction = min(1, max(0, (distance - Self.nearMeters) / (Self.farMeters - Self.nearMeters)))
                    pixels[y * width + x] = UInt8((255 - fraction * Float(255 - Self.farGray)).rounded())
                }
            }
        }

        guard let provider = CGDataProvider(data: gray as CFData),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { return nil }
        let center = depthPixel(at: CGPoint(x: 0.5, y: 0.5))
        let distance = meters(at: center)
        self.image = image
        centerMeters = distance.isFinite && distance > 0 ? distance : nil
        centerConfidence = centerMeters == nil ? nil : Self.confidence(
            at: center, width: sourceWidth, height: sourceHeight, in: depth.confidenceMap
        )
    }

    private static func confidence(
        at pixel: (x: Int, y: Int), width: Int, height: Int, in map: CVPixelBuffer?
    ) -> ARConfidenceLevel? {
        guard let map, CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_OneComponent8,
              CVPixelBufferGetWidth(map) == width, CVPixelBufferGetHeight(map) == height,
              CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let raw = base.load(fromByteOffset: pixel.y * CVPixelBufferGetBytesPerRow(map) + pixel.x, as: UInt8.self)
        return ARConfidenceLevel(rawValue: Int(raw))
    }
}

struct DepthInspectionView: View {
    let sample: DepthPreview?

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                if let sample {
                    Image(decorative: sample.image, scale: 1, orientation: .up)
                        .resizable()
                        .interpolation(.none)
                        .scaledToFit()
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                        .shadow(color: .black, radius: 2)
                        .accessibilityHidden(true)
                } else {
                    Text("Waiting for LiDAR depth…")
                        .foregroundStyle(.white)
                        .padding()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            VStack(spacing: 8) {
                Text(centerReading)
                    .font(.subheadline.monospacedDigit())
                HStack(spacing: 12) {
                    legend("Near ≤0.3 m", color: .white)
                    legend("Far ≥5 m", color: Color(white: Double(DepthPreview.farGray) / 255))
                    legend("No return", color: .black)
                }
                .font(.caption2)
            }
            .frame(maxWidth: .infinity)
            .padding(10)
            .background(.regularMaterial)
        }
    }

    private var centerReading: String {
        guard let sample else { return "Center depth unavailable" }
        guard let meters = sample.centerMeters else { return "Center: no return" }
        let distance = meters.formatted(.number.precision(.fractionLength(2)))
        switch sample.centerConfidence {
        case .low: return "Center: \(distance) m · low confidence"
        case .medium: return "Center: \(distance) m · medium confidence"
        case .high: return "Center: \(distance) m · high confidence"
        default: return "Center: \(distance) m"
        }
    }

    private func legend(_ title: String, color: Color) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2)
                .fill(color)
                .overlay { RoundedRectangle(cornerRadius: 2).strokeBorder(.secondary, lineWidth: 1) }
                .frame(width: 12, height: 12)
                .accessibilityHidden(true)
            Text(title)
        }
    }
}
