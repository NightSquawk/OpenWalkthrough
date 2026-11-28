import SwiftUI
import UIKit

/// iOS supplies a ZIP representation of a directory for the duration of the coordinated read.
final class ScanArchive: Identifiable, Sendable {
    let id = UUID()
    let file: URL
    private init(file: URL) { self.file = file }
    deinit { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    static func make(raw: URL) throws -> ScanArchive {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let archive = ScanArchive(file: folder.appending(path: "Room-recording.zip"))
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: raw, options: .forUploading, error: &coordinationError) { source in
            do { try FileManager.default.copyItem(at: source, to: archive.file) }
            catch { copyError = error }
        }
        if let error = coordinationError ?? (copyError as NSError?) { throw error }
        return archive
    }
}

struct ScanArchiveShare: UIViewControllerRepresentable {
    let archive: ScanArchive
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [archive.file], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
