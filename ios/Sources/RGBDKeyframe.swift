import Foundation

struct RGBDKeyframe: Codable, Sendable {
    let id: Int
    let timestamp: Double
    let imageWidth: Int
    let imageHeight: Int
    let depthWidth: Int
    let depthHeight: Int
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float
    var cameraToWorld: [Float]
    let imageFile: String
    let depthFile: String
    let confidenceFile: String?
    var peopleMaskFile: String? = nil
    var peopleMaskWidth: Int? = nil
    var peopleMaskHeight: Int? = nil
}
