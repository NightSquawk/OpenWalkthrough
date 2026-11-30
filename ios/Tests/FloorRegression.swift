import Foundation
import PDFKit
import SwiftUI
import UIKit

enum RegressionFailure: Error, CustomStringConvertible {
    case assertion(String)

    var description: String {
        switch self {
        case .assertion(let message): return message
        }
    }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw RegressionFailure.assertion(message) }
}

@main
struct FloorRegression {
    @MainActor
    static func main() {
        do {
            try run()
        } catch {
            FileHandle.standardError.write(Data("FAIL \(error)\n".utf8))
            exit(1)
        }
    }

    @MainActor
    static func run() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        try require(arguments.isEmpty || (2...3).contains(arguments.count),
                    "Usage: run-floor-regression.sh [Scan.json Room-plan-v2.pdf [preview.png]]")

        let fixture = Data("""
        {
          "id": "C2C4C400-0000-4000-8000-000000000000",
          "date": 0,
          "triangles": 10,
          "floorPlan": {
            "features": [
              {"outline": [[0,0],[4,0]], "label": "Wall 4.00 m", "kind": "wall"},
              {"outline": [[4,0],[4,3]], "label": "Wall 3.00 m", "kind": "wall"},
              {"outline": [[4,3],[0,3]], "label": "Wall 4.00 m", "kind": "wall"},
              {"outline": [[0,3],[0,0]], "label": "Wall 3.00 m", "kind": "wall"},
              {"outline": [[1,1],[2,1],[2,2],[1,2]], "label": "Table?", "kind": "object"}
            ]
          }
        }
        """.utf8)
        let decoder = JSONDecoder()
        let scan = try decoder.decode(SavedScan.self, from: fixture)
        try require(scan.triangles == 10 && scan.issue == nil, "Legacy SavedScan metadata changed")
        guard let plan = scan.floorPlan else { throw RegressionFailure.assertion("Legacy floorPlan missing") }
        try require(plan.features.count == 5, "Legacy floor plan dropped features")
        try require(plan.features[0].outline == [.zero, CGPoint(x: 4, y: 0)], "Legacy wall coordinates changed")
        try require(plan.features[4].kind == .object && plan.features[4].label == "Table?",
                    "Legacy object label or kind changed")
        try require(plan.floorPolygons.isEmpty && plan.features[0].bottomY == nil && plan.features[0].topY == nil,
                    "Legacy decode invented measured floor or wall elevations")
        try require(plan.roomGeometry.floorIsInferred && plan.roomGeometry.footprint.count == 4
                    && plan.roomGeometry.floorY == nil && plan.roomGeometry.ceilingY == nil,
                    "Legacy walls should support a footprint without establishing floor or ceiling elevation")
        print("PASS legacy SavedScan decode")

        let baseWall = FloorPlan.Feature(outline: [.zero, CGPoint(x: 4, y: 0)], label: "Wall", kind: .wall)
        let doorway = FloorPlan.Feature(outline: [CGPoint(x: 1, y: 0), CGPoint(x: 3, y: 0)], label: "Door", kind: .door)
        let drawing = PlanDrawing(plan: FloorPlan(features: [baseWall, doorway]), showFurniture: false, showLowConfidenceFurniture: false)
        let panel = CGSize(width: 400, height: 334)
        try require(drawing.measurement(at: CGPoint(x: 200, y: 158), size: panel) == "D1", "Tap should prefer doorway over wall")
        try require(drawing.measurement(at: CGPoint(x: 80, y: 158), size: panel) == "W1", "Tap should select wall segment")
        try require(drawing.measurement(at: CGPoint(x: 200, y: 230), size: panel) == nil, "Blank plan space should have no measurement")
        print("PASS wall and doorway measurement selection")
        try verifyGeometry()

        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let package = temporary.appending(path: UUID().uuidString)
        let raw = package.appending(path: "raw")
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        try Data().write(to: raw.appending(path: "00000000.jpg"))
        try Data("{}".utf8).write(to: raw.appending(path: "manifest.json"))
        try require(SavedScan.load(from: temporary).isEmpty, "Uncommitted photo appeared in recovered library")
        try Data("{}".utf8).write(to: raw.appending(path: "00000000.json"))
        let recovered = SavedScan.load(from: temporary)
        try require(recovered.count == 1 && recovered[0].recordedFrames == 1, "Could not recover committed recording")
        try Data().write(to: package.appending(path: ".discard"))
        try require(SavedScan.load(from: temporary).isEmpty, "Discarded recording was recovered")
        print("PASS interrupted recording recovery and cancellation")
        _ = try verifyExport(plan, output: temporary.appendingPathComponent("FloorPlan.pdf"))
        print("PASS synthetic floor PDF")
        try verifyRescanDrawing(in: temporary)

        if arguments.count >= 2 {
            let input = URL(fileURLWithPath: arguments[0])
            let output = URL(fileURLWithPath: arguments[1])
            let originalPDF = input.deletingLastPathComponent().appendingPathComponent("FloorPlan.pdf")
            let preview = arguments.count == 3 ? URL(fileURLWithPath: arguments[2]) : nil
            let inputs = [input, originalPDF].map { $0.standardizedFileURL.resolvingSymlinksInPath() }
            let outputs = [output, preview].compactMap { $0 }.map { $0.standardizedFileURL.resolvingSymlinksInPath() }
            try require(Set(inputs).isDisjoint(with: outputs) && Set(outputs).count == outputs.count,
                        "Output paths must be distinct from each other and from the original scan files")
            let saved = try decoder.decode(SavedScan.self, from: Data(contentsOf: input))
            guard let firstPlan = saved.floorPlan else {
                throw RegressionFailure.assertion("Saved scan does not have a floor plan")
            }
            try require(firstPlan.features.contains { $0.kind == .wall }, "Saved scan has no wall features")
            let stagedPDF = temporary.appendingPathComponent("FirstRoom.pdf")
            let pages = try verifyExport(firstPlan, output: stagedPDF, preview: preview)
            try Data(contentsOf: stagedPDF).write(to: output, options: .atomic)
            let room = firstPlan.roomGeometry
            let footprint = room.footprint.isEmpty ? "none" : room.floorIsInferred ? "inferred" : "measured"
            let ceiling = room.ceilingY == nil ? "none" : "inferred"
            print("PASS first-room legacy decode and floor PDF (\(pages) pages)")
            print("First room footprint: \(footprint), ceiling: \(ceiling)")
        }
    }

    @MainActor
    static func verifyRescanDrawing(in directory: URL) throws {
        func surface(_ kind: FloorPlan.Kind, _ x1: CGFloat, _ x2: CGFloat) -> FloorPlan.Feature {
            .init(outline: [CGPoint(x: x1, y: 0), CGPoint(x: x2, y: 0)], label: kind.rawValue, kind: kind)
        }
        // At this screen size W2 is under two points wide; the offset diamond should remain visible.
        let plan = FloorPlan(features: [surface(.wall, 0, 10), surface(.door, 3, 7), surface(.wall, 10, 10.06)])
        let flags: Set<String> = ["W1", "W2", "D1", "missing"]
        let renderer = ImageRenderer(content: FloorDrawing(plan: plan, rescanWallIDs: flags).frame(width: 400, height: 334))
        renderer.scale = 1
        guard let image = renderer.uiImage?.cgImage,
              let bitmap = CGContext(data: nil, width: 400, height: 334, bitsPerComponent: 8, bytesPerRow: 1600,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self) else {
            throw RegressionFailure.assertion("Could not rasterize the flagged phone-sized plan")
        }
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: 400, height: 334))
        func rustPixels(x: Range<Int>, y: Range<Int>) -> Int {
            var count = 0
            for row in y {
                for column in x {
                    let p = pixels + row * bitmap.bytesPerRow + column * 4
                    if Int(p[0]) > Int(p[1]) + 45 && Int(p[0]) > Int(p[2]) + 55 { count += 1 }
                }
            }
            return count
        }
        let wallRow = (0..<334).max { rustPixels(x: 60..<125, y: $0..<$0 + 1) < rustPixels(x: 60..<125, y: $1..<$1 + 1) }!
        let band = max(0, wallRow - 3)..<min(334, wallRow + 4)
        try require(rustPixels(x: 60..<125, y: band) >= 120, "Flagged wall is invisible at phone scale")
        try require(rustPixels(x: 152..<248, y: band) == 0, "Rescan stroke covered the doorway")
        try require(rustPixels(x: 351..<362, y: wallRow - 8..<wallRow + 9) >= 12, "Short return lost its rescan diamond")

        let output = directory.appending(path: "rescan.pdf")
        try writeFloorPDF(plan, to: output, showFurniture: false, rescanWallIDs: flags)
        let pdf = PDFDocument(url: output)
        let key = pdf?.page(at: 0)?.string ?? ""
        let rows = pdf?.page(at: 1)?.string ?? ""
        try require(key.contains("Rescan W1, W2.") && !key.contains("missing"), "PDF key must list only visible flagged walls")
        try require(rows.components(separatedBy: "Rescan").count == 3, "Expected two rescan labels in the measurement table")
        let plain = directory.appending(path: "unflagged.pdf")
        try writeFloorPDF(plan, to: plain)
        try require(PDFDocument(url: plain)?.string?.contains("Rescan") == false, "An unflagged plan should retain its normal export")
        print("PASS phone rescan wall stroke, open doorway, tiny return marker, and searchable PDF flags")
    }

    static func verifyGeometry() throws {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        func wall(_ start: CGPoint, _ end: CGPoint, top: Double = 2.45,
                  level: Bool = true) -> FloorPlan.Feature {
            .init(outline: [start, end], label: "Wall", kind: .wall,
                  bottomY: -0.05, topY: top, wallTopIsLevel: level)
        }
        func walls(around points: [CGPoint]) -> [FloorPlan.Feature] {
            zip(points, Array(points.dropFirst()) + [points[0]]).map { wall($0, $1) }
        }
        func area(_ polygon: [CGPoint]) -> CGFloat {
            guard let first = polygon.first else { return 0 }
            return zip(polygon, Array(polygon.dropFirst()) + [first]).reduce(0) {
                $0 + ($1.0.x * $1.1.y - $1.0.y * $1.1.x) / 2
            }
        }

        let rectangle = [point(0, 0), point(4, 0), point(4, 3), point(0, 3)]
        let perimeter = walls(around: rectangle)
        let smallSeam = wall(point(4, 0.06), rectangle[2])
        let partition = wall(rectangle[0], point(1.5, 1.5), top: 1)
        let closed = FloorPlan(features: [perimeter[3], partition, smallSeam, perimeter[0], perimeter[2]]).roomGeometry
        try require(closed.floorIsInferred && closed.footprint.count == 4 && abs(area(closed.footprint) + 12) < 0.1,
                    "Closed rectangle with a small scan seam and an interior partition should yield one clockwise footprint")
        try require(closed.floorY == -0.05 && closed.ceilingY == 2.45,
                    "Consistent boundary wall elevations should establish floor and ceiling")

        let largeSeam = wall(point(4, 0.75), rectangle[2])
        let incomplete = FloorPlan(features: [perimeter[0], largeSeam, perimeter[2], perimeter[3]]).roomGeometry
        try require(incomplete.footprint.isEmpty && !incomplete.floorIsInferred
                    && incomplete.floorY == nil && incomplete.ceilingY == nil,
                    "An incomplete wall ring should yield no inferred floor or ceiling")

        let concave = [point(0, 0), point(4, 0), point(4, 2), point(2, 2), point(2, 4), point(0, 4)]
        let inferred = FloorPlan(features: walls(around: concave)).roomGeometry
        try require(inferred.floorIsInferred && inferred.footprint.count == 6 && area(inferred.footprint) == -12,
                    "L-shaped wall ring must keep its reentrant corner and 12 square meter footprint")
        let measured = FloorPlan(features: [],
                                 floorPolygons: [.init(outline: concave + [concave[0]], elevation: 0.25)]).roomGeometry
        try require(!measured.floorIsInferred && measured.footprint.count == 6
                    && area(measured.footprint) == -12 && measured.floorY == 0.25 && measured.ceilingY == nil,
                    "Measured concave floor should retain its shape and elevation without inventing a ceiling")

        let slopedWall = wall(rectangle[0], rectangle[1], level: false)
        let slopes = FloorPlan(features: [slopedWall] + perimeter.dropFirst()).roomGeometry
        try require(slopes.floorIsInferred && slopes.floorY == -0.05 && slopes.ceilingY == nil,
                    "A sloped boundary wall should prevent flat ceiling inference")
        print("PASS rectangular, incomplete, concave, measured-floor, and sloped-wall geometry")
    }

    @MainActor
    static func verifyExport(_ plan: FloorPlan, output: URL, preview: URL? = nil) throws -> Int {
        try writeFloorPDF(plan, to: output)
        guard let document = PDFDocument(url: output), let page = document.page(at: 0) else {
            throw RegressionFailure.assertion("App exporter did not write a readable PDF")
        }
        let bounds = page.bounds(for: .mediaBox)
        try require(bounds.width == 792 && bounds.height == 612, "Expected US Letter landscape")
        let text = (page.string ?? "").lowercased()
        try require(text.contains("room floor plan"), "Missing searchable room floor heading")
        try require(text.contains("scan estimates in meters"), "Missing searchable scan disclaimer")
        let geometry = plan.roomGeometry
        let ceilingNote = geometry.floorY != nil && geometry.ceilingY != nil
            ? "estimated ceiling height" : "ceiling height unavailable"
        try require(text.contains(ceilingNote), "PDF ceiling status disagrees with the room geometry")
        try require(text.contains("wall") && text.contains("door") && text.contains("window"),
                    "Missing searchable structural legend")
        var hasMeasurements = false
        for index in 0..<document.pageCount {
            let table = document.page(at: index)
            let tableText = (table?.string ?? "").lowercased()
            try require(table?.bounds(for: .mediaBox).size == bounds.size,
                        "Measurement page changed paper size or orientation")
            if tableText.contains("measurements") && tableText.contains("feature")
                && tableText.contains("length") && tableText.contains("height") && tableText.contains(" m") {
                hasMeasurements = true
            }
        }
        try require(hasMeasurements, "PDF is missing searchable measurement columns or rows")

        let image = page.thumbnail(of: bounds.size, for: .mediaBox)
        guard let cgImage = image.cgImage,
              let bitmap = CGContext(data: nil, width: cgImage.width, height: cgImage.height,
                                     bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceGray(),
                                     bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self) else {
            throw RegressionFailure.assertion("PDF page could not be rasterized for the geometry check")
        }
        let width = cgImage.width
        let height = cgImage.height
        let imageRect = CGRect(x: 0, y: 0, width: width, height: height)
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(imageRect)
        bitmap.draw(cgImage, in: imageRect)

        // Sample the plot, excluding the header, footer, and measurements column.
        var left = width
        var right = 0
        var top = height
        var bottom = 0
        var ink = 0
        for y in (height / 6)..<(5 * height / 6) {
            for x in (width / 20)..<(68 * width / 100) where pixels[y * bitmap.bytesPerRow + x] < 135 {
                left = min(left, x)
                right = max(right, x)
                top = min(top, y)
                bottom = max(bottom, y)
                ink += 1
            }
        }
        try require(ink > 600 && ink < width * height / 5
                    && right - left > width / 4 && bottom - top > height / 4,
                    "Floor PDF plot is blank, too dense, or occupies too little of the page")
        if let preview {
            guard let png = image.pngData() else {
                throw RegressionFailure.assertion("Could not encode the PDF preview")
            }
            try png.write(to: preview, options: .atomic)
        }
        return document.pageCount
    }
}
