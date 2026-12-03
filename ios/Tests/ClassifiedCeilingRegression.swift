import Foundation

@main struct ClassifiedCeilingRegression {
    static func main() throws {
        let files = FileManager.default
        let id = UUID(), otherID = UUID()
        let root = files.temporaryDirectory.appending(path: "ceilings-\(id.uuidString)")
        let package = root.appending(path: id.uuidString), other = root.appending(path: otherID.uuidString)
        try files.createDirectory(at: package, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: other, withIntermediateDirectories: true)
        func check(_ expected: Bool, _ x: Float, _ y: Float, _ z: Float, floor: Double, in folder: URL) throws {
            let result = try ClassifiedCeilingSurfaces.matches(overhead: .init(x, y, z), floorY: floor, directory: folder)
            precondition(expected == result)
        }
        func plane(_ height: Float, slope: Float = 0, kind: UInt8 = 3, into writer: inout ClassifiedCeilingSurfaces.Writer) {
            let a = SIMD3<Float>(-1, height - slope, -1), b = SIMD3<Float>(1, height + slope, -1)
            let c = SIMD3<Float>(1, height + slope, 1), d = SIMD3<Float>(-1, height - slope, 1)
            writer.add(vertices: [a, b, c, d], indices: [0, 1, 2, 0, 2, 3], faceClasses: Data([kind, kind]), ceilingClass: 3)
        }
        try check(false, 0, 2.4, 0, floor: 0, in: package)   // Pre-feature scans.
        var writer = ClassifiedCeilingSurfaces.Writer(scanID: id)
        plane(2.4, slope: 0.2, into: &writer)
        plane(5.6, into: &writer)
        plane(1.9, kind: 4, into: &writer)
        try writer.save(in: package)
        try check(false, 0, 1.9, 0, floor: 0, in: package) // Surface labeled table.
        try check(true, 0.5, 2.5, 0, floor: 0, in: package)
        try check(false, 0.5, 2.35, 0, floor: 0, in: package)
        try check(false, 0, 5.6, 0, floor: 0, in: package)  // Blocked by the lower ceiling.
        try check(true, 0, 5.6, 0, floor: 3, in: package)
        try check(false, 0.98, 5.6, 0, floor: 3, in: package) // A single edge does not support a ceiling patch.
        try check(false, 1.2, 5.6, 0, floor: 3, in: package)
        let file = package.appending(path: ClassifiedCeilingSurfaces.filename)
        try files.copyItem(at: file, to: other.appending(path: ClassifiedCeilingSurfaces.filename))
        do {
            try check(true, 0, 2.4, 0, floor: 0, in: other)
            preconditionFailure("Accepted a sidecar from another scan")
        } catch let error as CocoaError { precondition(error.code == .fileReadCorruptFile) }
        let renamed = root.appending(path: "part")
        try files.moveItem(at: package, to: renamed)
        try JSONEncoder().encode(["id": id]).write(to: renamed.appending(path: "Scan.json"))
        try check(true, 0, 2.4, 0, floor: 0, in: renamed)
        let renamedFile = renamed.appending(path: ClassifiedCeilingSurfaces.filename)
        let data = try Data(contentsOf: renamedFile)
        try data.dropLast().write(to: renamedFile)
        do {
            try check(true, 0, 2.4, 0, floor: 0, in: renamed)
            preconditionFailure("Accepted a truncated sidecar")
        } catch let error as CocoaError { precondition(error.code == .fileReadCorruptFile) }
        print("Classified ceiling coverage, clearance, storey and archive checks passed")
    }
}
