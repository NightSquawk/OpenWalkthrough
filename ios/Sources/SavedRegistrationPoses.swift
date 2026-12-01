import Foundation

struct SavedRegistrationPoses {
    let report: RegistrationRepair.Report?
    let boundary: LiveRegistrationBoundary?
    var hasPublishedReport: Bool { report != nil || boundary != nil }

    var requiresDepthSupport: Bool {
        boundary != nil || (report?.excludedFrameCount ?? 0) > 0 || (report?.correctedFrameCount ?? 0) > 0
    }

    static func load(raw: URL) throws -> Self {
        let directory = raw.deletingLastPathComponent()
        let boundary = try LiveRegistrationBoundary.read(in: directory)
        guard let active = try RegistrationLocation.current(in: directory) else { return Self(report: nil, boundary: boundary) }
        guard let report = try RegistrationRepair.Report.load(from: active.appending(path: "RegistrationRepair.json"), raw: raw) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Self(report: report, boundary: boundary)
    }

    func mayAdmit(id: Int) -> Bool {
        if let boundary, id > boundary.lastTrustedFrameID { return false }
        return report?.mayAdmit(id: id) ?? true
    }

    func admittedPose(id: Int, timestamp: Double, cameraToWorld: [Float]) -> [Float]? {
        if let boundary, id > boundary.lastTrustedFrameID || timestamp > boundary.previousTimestamp { return nil }
        if let report { return report.admittedPose(id: id, timestamp: timestamp, cameraToWorld: cameraToWorld) }
        return cameraToWorld
    }

    func admittedRecord(_ record: RGBDKeyframe) -> RGBDKeyframe? {
        guard let pose = admittedPose(id: record.id, timestamp: record.timestamp, cameraToWorld: record.cameraToWorld) else { return nil }
        var admitted = record
        admitted.cameraToWorld = pose
        return admitted
    }
}
