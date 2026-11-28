import Foundation
import SwiftUI
import UIKit

@MainActor
final class PhotoProcessing: ObservableObject {
    @Published private(set) var activeID: UUID?
    @Published private(set) var fraction = 0.0
    @Published private(set) var stage = ""
    @Published private(set) var revision = 0
    private var runner: Task<Void, Never>?
    private struct Request {
        let scan: SavedScan
        let improveCoverage: Bool
    }
    private var current: Request?
    private var pending: [Request] = []
    private var capturing = false

    struct Status: Codable {
        struct Step: Codable {
            let name: String
            let elapsedSeconds: Double
            let thermalState: Int
        }
        let phase: String
        let stage: String
        let elapsedSeconds: Double
        let thermalState: Int
        let detail: String?
        let steps: [Step]?
    }

    static func statusURL(_ scan: SavedScan) -> URL { scan.directory.appending(path: "Processing.json") }

    func savedStatus(_ scan: SavedScan) -> Status? {
        guard let data = try? Data(contentsOf: Self.statusURL(scan)) else { return nil }
        return try? JSONDecoder().decode(Status.self, from: data)
    }

    func start(_ scan: SavedScan, improveCoverage: Bool = false) {
        let rebuilding = scan.canRebuildPhotoMesh || improveCoverage
        let destination = rebuilding ? scan.multiViewPhotoOutput : scan.photoOutput
        guard scan.hasRecording, activeID == nil, !capturing,
              !FileManager.default.fileExists(atPath: destination.path) else { return }
        activeID = scan.id
        current = Request(scan: scan, improveCoverage: improveCoverage)
        let previousIdleSetting = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        stage = "Reading photo and depth frames"
        fraction = 0
        let start = ProcessInfo.processInfo.systemUptime
        let work = scan.directory.appending(path: ".photomodel-building", directoryHint: .isDirectory)
        let statusURL = Self.statusURL(scan)
        var steps: [Status.Step] = []
        func record(_ phase: String, _ message: String, _ detail: String? = nil) {
            let seconds = ProcessInfo.processInfo.systemUptime - start
            let thermal = ProcessInfo.processInfo.thermalState.rawValue
            steps.append(.init(name: message, elapsedSeconds: seconds, thermalState: thermal))
            let status = Status(phase: phase, stage: message, elapsedSeconds: seconds,
                                thermalState: thermal, detail: detail, steps: steps)
            if let data = try? JSONEncoder().encode(status) { try? data.write(to: statusURL, options: .atomic) }
        }
        record("running", stage)
        runner = Task { [self] in
            let compile = Task.detached(priority: .userInitiated) {
                let files = FileManager.default
                if files.fileExists(atPath: work.path) { try files.removeItem(at: work) }
                try files.createDirectory(at: work, withIntermediateDirectories: false)
                defer {
                    let report = work.appending(path: "summary.json")
                    if let data = try? Data(contentsOf: report) {
                        try? data.write(to: scan.directory.appending(path: "LastPhotoAttempt.json"), options: .atomic)
                    }
                    try? files.removeItem(at: work)
                }
                try RoomPhotoCompiler.compile(raw: scan.rawURL, mesh: scan.meshURL, output: work) { value, name in
                    Task { @MainActor [weak self] in
                        guard let self, self.activeID == scan.id else { return }
                        let value = min(1, max(0, value))
                        guard value >= self.fraction else { return }
                        if name != self.stage { record("running", name) }
                        self.fraction = value
                        self.stage = name
                    }
                }
                try Task.checkCancellation()
                let outputs = ["Room.glb", "Depth.ply"]
                guard outputs.contains(where: { files.fileExists(atPath: work.appending(path: $0).path) }) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if rebuilding && !files.fileExists(atPath: work.appending(path: "Room.glb").path) {
                    throw NSError(domain: "PhotoProcessing", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "The recording produced depth points only. Your previous export is available."
                    ])
                }
                try files.moveItem(at: work, to: destination)
            }
            await withTaskCancellationHandler {
                do {
                    try await compile.value
                    record("completed", "Photo processing complete")
                } catch is CancellationError {
                    record("paused", "Processing paused")
                } catch {
                    record("failed", "Photo processing stopped", error.localizedDescription)
                }
            } onCancel: { compile.cancel() }
            self.activeID = nil
            UIApplication.shared.isIdleTimerDisabled = previousIdleSetting
            self.runner = nil
            self.current = nil
            self.revision += 1
            self.startNext()
        }
    }

    /// Keep capture and model compilation from competing for memory or the idle timer.
    /// Resume waits only for the compiler to reach its next cancellation check.
    func yieldToCapture() async {
        capturing = true
        guard let current, let runner else { return }
        if !runner.isCancelled { pending.insert(current, at: 0) }
        runner.cancel()
        await runner.value
    }

    func captureEnded() {
        capturing = false
        startNext()
    }

    func enqueue(_ scans: [SavedScan]) {
        for scan in scans where scan.hasRecording && activeID != scan.id &&
            !pending.contains(where: { $0.scan.id == scan.id }) &&
            !FileManager.default.fileExists(atPath: scan.photoOutput.path) {
            pending.append(Request(scan: scan, improveCoverage: false))
        }
        startNext()
    }

    private func startNext() {
        while !capturing, activeID == nil, !pending.isEmpty {
            let request = pending.removeFirst()
            start(request.scan, improveCoverage: request.improveCoverage)
        }
    }

    func pause() {
        pending.removeAll()
        runner?.cancel()
    }
}
