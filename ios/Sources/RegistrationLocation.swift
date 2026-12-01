import Foundation

/// The published pointer names an immutable generation. Readers can reject obsolete generations before opening a model.
nonisolated enum RegistrationLocation {
    static let solverRevision = 3
    private static let pointer = "Registration-current.json"
    static let didPublish = Notification.Name("OpenWalkthrough.RegistrationLocation.didPublish")

    private struct FileStamp: Codable, Equatable {
        let device, inode, size: UInt64
        let modified: Date

        static func read(_ url: URL, type: FileAttributeType) throws -> Self? {
            let a: [FileAttributeKey: Any]
            do { a = try FileManager.default.attributesOfItem(atPath: url.path) }
            catch let e as CocoaError where e.code == .fileNoSuchFile || e.code == .fileReadNoSuchFile { return nil }
            guard a[.type] as? FileAttributeType == type,
                  let device = a[.systemNumber] as? NSNumber, let inode = a[.systemFileNumber] as? NSNumber,
                  let size = a[.size] as? NSNumber, let modified = a[.modificationDate] as? Date
            else { throw CocoaError(.fileReadCorruptFile) }
            return Self(device: device.uint64Value, inode: inode.uint64Value, size: size.uint64Value, modified: modified)
        }
    }
    private struct Inputs: Codable, Equatable {
        let raw, mesh: FileStamp?
        let boundary: Data?
        init(in directory: URL) throws {
            raw = try FileStamp.read(directory.appending(path: "raw"), type: .typeDirectory)
            mesh = try FileStamp.read(directory.appending(path: "Room.obj"), type: .typeRegular)
            boundary = try readIfPresent(directory.appending(path: "LiveRegistrationBoundary.json"), limit: 4096)
        }
    }
    private struct Pointer: Codable {
        let generation: UUID
        let solverRevision: Int
        let sourceIdentity: String
        let inputs: Inputs
    }

    // A previously published model is exposed after a full, off-main source check on this launch.
    // The SwiftUI URL getters then need only the pointer and constant-size capture metadata.
    private final class Verified: @unchecked Sendable {
        private let lock = NSLock()
        private var verdicts: [URL: (id: UUID, verified: Bool)] = [:]
        func contains(_ id: UUID, in directory: URL) -> Bool {
            lock.withLock {
                let result = verdicts[directory.standardizedFileURL]
                return result?.id == id && result?.verified == true
            }
        }
        func rejected(_ id: UUID, in directory: URL) -> Bool {
            lock.withLock {
                let result = verdicts[directory.standardizedFileURL]
                return result?.id == id && result?.verified == false
            }
        }
        func acceptCurrent(_ id: UUID, in directory: URL) throws {
            try lock.withLock {
                guard try load(in: directory)?.generation == id else { throw Snapshot.Changed() }
                verdicts[directory.standardizedFileURL] = (id, true)
            }
        }
        func reject(_ id: UUID, in directory: URL) {
            lock.withLock {
                let key = directory.standardizedFileURL
                if verdicts[key] == nil || verdicts[key]?.id == id { verdicts[key] = (id, false) }
            }
        }
    }
    private static let verified = Verified()

    static func generation(_ id: UUID, in directory: URL) -> URL {
        directory.appending(path: "Registration-\(id.uuidString)", directoryHint: .isDirectory)
    }

    private static func readIfPresent(_ url: URL, limit: Int) throws -> Data? {
        guard let entry = try FileStamp.read(url, type: .typeRegular) else { return nil }
        guard entry.size <= limit else { throw CocoaError(.fileReadCorruptFile) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    private static func load(in directory: URL, inputs: Inputs? = nil) throws -> Pointer? {
        guard let data = try readIfPresent(directory.appending(path: pointer), limit: 8192) else { return nil }
        // Earlier solvers wrote only a UUID. Such a pointer cannot attest which frames were withheld.
        let receipt = try JSONDecoder().decode(Pointer.self, from: data)
        guard receipt.solverRevision == solverRevision, receipt.sourceIdentity.count == 64,
              try receipt.inputs == (inputs ?? Inputs(in: directory)) else { throw CocoaError(.fileReadCorruptFile) }
        return receipt
    }

    /// A view may hold photo coordinates while alignment is being rebuilt. Checking this token
    /// takes constant-size reads, including when a new live boundary precedes the first publish.
    struct Snapshot: Equatable, Sendable {
        let directory: URL
        private let id: UUID?
        private let inputs: Inputs

        init(in directory: URL) throws {
            self.directory = directory.standardizedFileURL
            inputs = try Inputs(in: directory)
            id = try load(in: directory, inputs: inputs)?.generation
        }

        func requireCurrent() throws {
            guard let current = try? Self(in: directory), current == self else { throw Changed() }
            if let id, verified.rejected(id, in: directory) { throw Changed() }
        }
        struct Changed: LocalizedError {
            var errorDescription: String? { "The scan alignment changed. Reopen this review to use the current measurements." }
        }
    }

    static func current(in directory: URL) throws -> URL? {
        try load(in: directory).map { generation($0.generation, in: directory) }
    }

    static func modelGeneration(in directory: URL) throws -> URL? {
        guard let receipt = try load(in: directory) else {
            if try readIfPresent(directory.appending(path: "LiveRegistrationBoundary.json"), limit: 4096) != nil {
                throw CocoaError(.fileReadCorruptFile)
            }
            return nil
        }
        guard verified.contains(receipt.generation, in: directory) else { throw CocoaError(.fileReadUnknown) }
        return generation(receipt.generation, in: directory)
    }

    static func checkedGeneration<T>(in directory: URL, read: (URL, String) throws -> T) throws -> T? {
        guard let receipt = try load(in: directory) else { return nil }
        do {
            let value = try read(generation(receipt.generation, in: directory), receipt.sourceIdentity)
            try verified.acceptCurrent(receipt.generation, in: directory)
            return value
        } catch is CancellationError { throw CancellationError() }
        catch { verified.reject(receipt.generation, in: directory); throw error }
    }

    static func publish(_ id: UUID, in directory: URL, sourceIdentity: String) throws {
        let receipt = Pointer(generation: id, solverRevision: solverRevision, sourceIdentity: sourceIdentity, inputs: try Inputs(in: directory))
        try JSONEncoder().encode(receipt).write(to: directory.appending(path: pointer), options: .atomic)
        try verified.acceptCurrent(id, in: directory)
        NotificationCenter.default.post(name: didPublish, object: directory.standardizedFileURL)
    }
}
