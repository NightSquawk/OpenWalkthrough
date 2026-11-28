import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct InspectionUnit: Codable, Hashable {
    let property: String?
    let streetAddress: String?
    let unit: String?

    init(_ labels: PropertyLabels) {
        property = labels.propertyName
        streetAddress = labels.streetAddress
        unit = labels.unit
    }

    var title: String { [property, streetAddress, unit].compactMap { $0 }.joined(separator: " · ") }

    func matches(_ other: Self) -> Bool {
        guard let unit = Self.key(unit), unit == Self.key(other.unit) else { return false }
        if streetAddress != nil || other.streetAddress != nil {
            guard let address = Self.key(streetAddress) else { return false }
            return address == Self.key(other.streetAddress)
        }
        guard let name = Self.key(property) else { return false }
        return name == Self.key(other.property)
    }

    private static func key(_ text: String?) -> String? {
        text?.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }
}

struct InspectionScan: Codable, Hashable, Identifiable {
    let id: UUID
    let date: Date
    let assignment: InspectionUnit

    init(id: UUID, date: Date, assignment: InspectionUnit) {
        self.id = id
        self.date = date
        self.assignment = assignment
    }

    init(_ scan: SavedScan) {
        self.init(id: scan.id, date: scan.date, assignment: InspectionUnit(PropertyLabels.read(from: scan.directory)))
    }

    func canUseBaseline(_ earlier: Self) -> Bool {
        id != earlier.id && earlier.date < date && assignment.matches(earlier.assignment)
    }
}

enum InspectionKind: String, Codable, CaseIterable, Identifiable {
    case moveIn = "Move-in"
    case moveOut = "Move-out"
    case routine = "Routine"

    var id: Self { self }
}

struct InspectionVisit: Codable, Identifiable, Hashable {
    let id: UUID
    let scan: InspectionScan
    let date: Date
    let kind: InspectionKind

    init(scan: InspectionScan, kind: InspectionKind, date: Date = .now) {
        id = UUID()
        self.scan = scan
        self.date = date
        self.kind = kind
    }
}

struct InspectionPin: Codable, Equatable, Identifiable, Hashable {
    let id: String
    let title: String

    static let room = Self(id: "room", title: "Room overview")

    static func choices(in plan: FloorPlan?) -> [Self] {
        guard let plan else { return [.room] }
        let counts = Dictionary(grouping: plan.features.compactMap(\.identifier), by: { $0 })
        return [.room] + zip(plan.features, plan.referenceIDs).enumerated().compactMap { index, pair in
            let (feature, reference) = pair
            guard let reference else { return nil }
            let uniqueID = feature.identifier.flatMap { counts[$0]?.count == 1 ? $0.uuidString : nil }
            let name = feature.kind == .object ? feature.displayLabel : feature.kind.rawValue.capitalized
            return Self(id: uniqueID ?? "original-\(index)", title: "\(reference) · \(name)")
        }
    }
}

struct InspectionPhoto: Codable, Equatable {
    let jpeg: Data
    let source: String
    let capturedAt: Date
    static let maxBytes = 600_000

    static func recorded(_ frame: InspectionFrame, capturedAt: Date) throws -> Self {
        guard let image = frame.image(maxPixels: 1_400) else { throw InspectionFailure.photo }
        return try make(image, source: frame.title, capturedAt: capturedAt)
    }

    static func camera(_ image: UIImage) throws -> Self {
        let scale = min(1_400 / max(image.size.width, image.size.height), 1)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        guard size.width > 0, size.height > 0 else { throw InspectionFailure.photo }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return try make(resized, source: "Inspection camera", capturedAt: .now)
    }

    static func make(_ image: UIImage, source: String, capturedAt: Date) throws -> Self {
        for quality in [0.84, 0.66, 0.48, 0.30] {
            if let jpeg = image.jpegData(compressionQuality: quality), jpeg.count <= maxBytes {
                return Self(jpeg: jpeg, source: source, capturedAt: capturedAt)
            }
        }
        throw InspectionFailure.photo
    }
}

struct InspectionBaseline: Codable, Equatable {
    let scan: InspectionScan
    let pin: InspectionPin?
    let photo: InspectionPhoto
}

struct InspectionNote: Codable, Identifiable, Equatable {
    let id: UUID
    let visitID: UUID?
    let pin: InspectionPin
    let text: String
    let date: Date
    let photo: InspectionPhoto?
    let baseline: InspectionBaseline?

    init(visitID: UUID?, pin: InspectionPin, text: String, photo: InspectionPhoto?,
         baseline: InspectionBaseline?, date: Date = .now) {
        id = UUID()
        self.visitID = visitID
        self.pin = pin
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.date = date
        self.photo = photo
        self.baseline = baseline
    }
}

enum InspectionFailure: LocalizedError {
    case version, read, full, invalidNote, invalidBaseline, photo, write

    var errorDescription: String? {
        switch self {
        case .version: "This inspection file requires a compatible app version."
        case .read: "Saved inspection data could not be read."
        case .full: "This scan’s inspection archive is full. Use a new scan for more entries."
        case .invalidNote: "Enter a note of up to 2,000 characters or add a current photo."
        case .invalidBaseline: "Select a current photo and confirm an earlier visit to the same property and unit."
        case .photo: "The photo could not be prepared. Try another photo."
        case .write: "The inspection change could not be saved."
        }
    }
}

@MainActor struct InspectionStore {
    struct Archive: Codable {
        let version: Int
        let scanID: UUID
        fileprivate(set) var visits: [InspectionVisit] = []
        fileprivate(set) var notes: [InspectionNote] = []
        fileprivate(set) var reviewedPhotoRegions: Set<String>?
    }

    struct Report {
        let visit: InspectionVisit
        let notes: [InspectionNote]
    }

    private struct Version: Decodable { let version: Int }
    private static let maxArchiveBytes = 48 * 1024 * 1024
    static let didSave = Notification.Name("InspectionDataDidSave")

    let directory: URL

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Inspections", directoryHint: .isDirectory)) {
        self.directory = directory
    }

    func file(_ scanID: UUID) -> URL { directory.appending(path: "\(scanID.uuidString).json") }

    func load(_ scanID: UUID) throws -> Archive {
        let url = file(scanID)
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= Self.maxArchiveBytes else { throw InspectionFailure.read }
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            guard try decoder.decode(Version.self, from: data).version == 1 else { throw InspectionFailure.version }
            let archive = try decoder.decode(Archive.self, from: data)
            guard archive.scanID == scanID,
                  archive.visits.allSatisfy({ $0.scan.id == scanID }),
                  Set(archive.visits.map(\.id)).count == archive.visits.count,
                  Set(archive.notes.map(\.id)).count == archive.notes.count else { throw InspectionFailure.read }
            for note in archive.notes { try validate(note, in: archive) }
            return archive
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return Archive(version: 1, scanID: scanID)
        } catch let error as InspectionFailure where error == .version {
            throw error
        } catch {
            throw InspectionFailure.read
        }
    }

    func addVisit(_ visit: InspectionVisit) throws {
        var archive = try load(visit.scan.id)
        guard !archive.visits.contains(where: { $0.id == visit.id }) else { return }
        guard archive.visits.count < 500 else { throw InspectionFailure.full }
        archive.visits.append(visit)
        try write(archive)
    }

    func addNote(_ note: InspectionNote, scan: InspectionScan) throws {
        var archive = try load(scan.id)
        guard !archive.notes.contains(where: { $0.id == note.id }) else { return }
        guard archive.notes.count < 500 else { throw InspectionFailure.full }
        try validate(note, in: archive)
        if let baseline = note.baseline, !scan.canUseBaseline(baseline.scan) {
            throw InspectionFailure.invalidBaseline
        }
        archive.notes.append(note)
        try write(archive)
    }

    /// Save the review decision and its optional evidence in one archive replacement.
    func reviewPhotoRegion(_ region: String, visitID: UUID?, scan: InspectionScan, note: InspectionNote?) throws {
        var archive = try load(scan.id)
        guard visitID == nil || archive.visits.contains(where: { $0.id == visitID }) else {
            throw InspectionFailure.invalidNote
        }
        let key = Self.reviewKey(region, visitID: visitID)
        if archive.reviewedPhotoRegions?.contains(key) == true { return }
        if let note {
            guard note.visitID == visitID, note.photo != nil, note.baseline == nil else { throw InspectionFailure.invalidNote }
            guard archive.notes.count < 500 else { throw InspectionFailure.full }
            try validate(note, in: archive)
            archive.notes.append(note)
        }
        var reviewed = archive.reviewedPhotoRegions ?? []
        reviewed.insert(key)
        archive.reviewedPhotoRegions = reviewed
        try write(archive)
    }

    static func reviewKey(_ region: String, visitID: UUID?) -> String {
        "\(visitID?.uuidString ?? "scan")/\(region)"
    }

    func latestReport(for scan: InspectionScan, among scans: [InspectionScan]) throws -> Report? {
        var latest: Report?
        var seen = Set<UUID>()
        for candidate in [scan] + scans where seen.insert(candidate.id).inserted {
            guard candidate.id == scan.id || scan.assignment.matches(candidate.assignment) else { continue }
            let archive = try load(candidate.id)
            for visit in archive.visits {
                // A relabeled scan must not move previously documented visits into a different unit.
                guard scan.assignment.matches(visit.scan.assignment)
                        || (candidate.id == scan.id && scan.assignment == visit.scan.assignment) else { continue }
                if let old = latest?.visit,
                   old.date > visit.date || (old.date == visit.date && old.id.uuidString < visit.id.uuidString) {
                    continue
                }
                latest = Report(visit: visit, notes: archive.notes.filter { $0.visitID == visit.id })
            }
        }
        return latest
    }

    private func validate(_ note: InspectionNote, in archive: Archive) throws {
        guard note.text.count <= 2_000, !note.text.isEmpty || note.photo != nil,
              note.photo.map({ !$0.jpeg.isEmpty && $0.jpeg.count <= InspectionPhoto.maxBytes }) ?? true else {
            throw InspectionFailure.invalidNote
        }
        let visit = note.visitID.flatMap { id in archive.visits.first { $0.id == id } }
        guard note.visitID == nil || visit != nil else { throw InspectionFailure.invalidNote }
        if let baseline = note.baseline {
            guard let photo = note.photo, baseline.photo.capturedAt < photo.capturedAt,
                  !baseline.photo.jpeg.isEmpty, baseline.photo.jpeg.count <= InspectionPhoto.maxBytes,
                  visit?.scan.canUseBaseline(baseline.scan) == true else { throw InspectionFailure.invalidBaseline }
        }
    }

    private func write(_ archive: Archive) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(archive)
        guard data.count <= Self.maxArchiveBytes else { throw InspectionFailure.full }
        do {
            var folder = directory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try folder.setResourceValues(flags)
            try data.write(to: file(archive.scanID), options: [.atomic, .completeFileProtection])
        } catch {
            throw InspectionFailure.write
        }
        NotificationCenter.default.post(name: Self.didSave, object: archive.scanID)
    }
}

struct InspectionFrame: Identifiable, Sendable {
    private struct Metadata: Decodable { let imageFile: String }

    let id: Int
    let url: URL
    var title: String { "Scan photo \(id)" }

    static func load(from raw: URL) -> [Self] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: raw, includingPropertiesForKeys: Array(keys))) ?? []
        return files.compactMap { url in
            guard url.pathExtension == "json", let id = Int(url.deletingPathExtension().lastPathComponent), id >= 0,
                  let attributes = try? url.resourceValues(forKeys: keys),
                  attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                  let size = attributes.fileSize, size <= 32_768,
                  let data = try? Data(contentsOf: url),
                  let metadata = try? JSONDecoder().decode(Metadata.self, from: data) else { return nil }
            let name = metadata.imageFile
            guard !name.contains("/"), !name.contains("\\"),
                  ["jpg", "jpeg"].contains((name as NSString).pathExtension.lowercased()) else { return nil }
            let photo = raw.appending(path: name)
            guard let attributes = try? photo.resourceValues(forKeys: keys),
                  attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                  let size = attributes.fileSize, (1...20_000_000).contains(size) else { return nil }
            return Self(id: id, url: photo)
        }.sorted { $0.id < $1.id }
    }

    func image(maxPixels: Int) -> UIImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier else { return nil }
        let thumbnail = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                         kCGImageSourceCreateThumbnailWithTransform: true,
                         kCGImageSourceThumbnailMaxPixelSize: maxPixels] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnail).map { UIImage(cgImage: $0) }
    }
}

@MainActor enum InspectionPDF {
    static func data(for report: InspectionStore.Report) -> Data {
        let visit = report.visit
        let page = CGRect(x: 0, y: 0, width: 612, height: 792)
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [kCGPDFContextTitle as String: "\(visit.kind.rawValue) inspection"]
        let renderer = UIGraphicsPDFRenderer(bounds: page, format: format)
        return renderer.pdfData { context in
            var pageNumber = 0
            @MainActor func beginPage() {
                context.beginPage()
                pageNumber += 1
                draw("Inspection \(visit.id.uuidString) · Page \(pageNumber)", at: CGPoint(x: 45, y: 752), size: 9)
            }

            beginPage()
            draw("\(visit.kind.rawValue) inspection", at: CGPoint(x: 45, y: 48), size: 27, bold: true)
            let detail = [
                "Property: \(visit.scan.assignment.property ?? "Unassigned")",
                "Address: \(visit.scan.assignment.streetAddress ?? "Unassigned")",
                "Unit: \(visit.scan.assignment.unit ?? "Unassigned")",
                "Inspection started: \(date(visit.date))",
                "Scan date: \(date(visit.scan.date))",
                "Scan ID: \(visit.scan.id.uuidString)",
                "Pinned entries: \(report.notes.count)"
            ].joined(separator: "\n")
            var remainingDetails = detail[...]
            var detailY: CGFloat = 105
            while !remainingDetails.isEmpty {
                let fit = fittedText(remainingDetails, width: 522, height: 720 - detailY)
                fit.text.draw(with: CGRect(x: 45, y: detailY, width: 522, height: 720 - detailY), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                remainingDetails = remainingDetails.dropFirst(fit.count)
                if !remainingDetails.isEmpty { beginPage(); detailY = 48 }
            }

            for (index, note) in report.notes.enumerated() {
                let entry = "Entry \(index + 1)"
                let identifiers = "\(note.pin.title)\nRecorded: \(date(note.date))"
                var remaining = (identifiers + (note.text.isEmpty ? "" : "\n\n" + note.text))[...]
                repeat {
                    autoreleasepool {
                        beginPage()
                        draw(entry, at: CGPoint(x: 45, y: 48), size: 22, bold: true)
                        let size = CGRect(x: 45, y: 91, width: 522, height: 620)
                        let fit = fittedText(remaining, width: size.width, height: size.height)
                        fit.text.draw(with: size, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                        remaining = remaining.dropFirst(fit.count)
                    }
                } while !remaining.isEmpty

                if let photo = note.photo {
                    autoreleasepool {
                        beginPage()
                        draw("\(entry) · Photo evidence", at: CGPoint(x: 45, y: 48), size: 22, bold: true)
                        if let baseline = note.baseline {
                            evidence(baseline.photo, label: "Previous", pin: baseline.pin,
                                     scan: baseline.scan, x: 45, width: 253)
                            evidence(photo, label: "Current", pin: note.pin, scan: visit.scan, x: 314, width: 253)
                        } else {
                            evidence(photo, label: "Current", pin: note.pin, scan: visit.scan, x: 45, width: 522)
                        }
                    }
                }
            }
        }
    }

    private static func fittedText(_ text: Substring, width: CGFloat, height: CGFloat) -> (text: NSAttributedString, count: Int) {
        let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 13), .foregroundColor: UIColor.black]
        let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        var lower = 1
        var upper = text.count
        while lower < upper {
            let middle = (lower + upper + 1) / 2
            let candidate = NSAttributedString(string: String(text.prefix(middle)), attributes: attributes)
            if candidate.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: options, context: nil).height <= height {
                lower = middle
            } else {
                upper = middle - 1
            }
        }
        return (NSAttributedString(string: String(text.prefix(lower)), attributes: attributes), lower)
    }

    private static func evidence(_ photo: InspectionPhoto, label: String, pin: InspectionPin?,
                                 scan: InspectionScan, x: CGFloat, width: CGFloat) {
        draw(label, at: CGPoint(x: x, y: 102), size: 16, bold: true)
        let dateLabel = photo.source == "Inspection camera" ? "Captured" : "Scan date"
        let record = [pin?.title, photo.source, "\(dateLabel): \(date(photo.capturedAt))", "Scan ID: \(scan.id.uuidString)"]
            .compactMap { $0 }.joined(separator: "\n")
        let frame = CGRect(x: x, y: 126, width: width, height: 145)
        let text = fittedText(record[...], width: width, height: frame.height)
        text.text.draw(with: frame, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        guard let image = UIImage(data: photo.jpeg), image.size.width > 0, image.size.height > 0 else {
            draw("Photo unavailable", at: CGPoint(x: x, y: 282), size: 13)
            return
        }
        let scale = min(width / image.size.width, 420 / image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        image.draw(in: CGRect(x: x + (width - size.width) / 2, y: 282, width: size.width, height: size.height))
    }

    private static func date(_ date: Date) -> String {
        date.ISO8601Format(.iso8601(timeZone: .gmt))
    }

    private static func draw(_ text: String, at point: CGPoint, size: CGFloat, bold: Bool = false) {
        let font = bold ? UIFont.boldSystemFont(ofSize: size) : UIFont.systemFont(ofSize: size)
        (text as NSString).draw(at: point, withAttributes: [.font: font, .foregroundColor: UIColor.black])
    }
}
