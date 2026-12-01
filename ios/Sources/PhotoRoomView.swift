import Foundation
import ImageIO
import SceneKit
import SwiftUI
import UIKit
import simd

struct PhotoRoomView: View {
    let url: URL
    var raw: URL? = nil

    var body: some View {
        PhotoRoomContent(url: url, raw: raw)
            .id(url)
    }
}

private struct PhotoRoomContent: View {
    let url: URL
    let raw: URL?
    @StateObject private var navigation = ModelNavigation()
    @State private var stops: [RoomCameraStop] = []
    @State private var room: PhotoRoomMesh?
    @State private var issue: String?
    @State private var focusedPoint: SIMD3<Float>?
    @State private var showingAngles = false

    var body: some View {
        Group {
            if let room {
                PhotoRoomPreview(room: room, stops: stops, navigation: navigation) { focusedPoint = $0 }
                    .overlay(alignment: .topTrailing) { ModelNavigationControls(navigation: navigation, hasStops: !stops.isEmpty) }
                    .overlay(alignment: .bottom) {
                        if raw != nil, !stops.isEmpty {
                            Group {
                                if focusedPoint != nil {
                                    Button { showingAngles = true } label: {
                                        Label("Photos of this spot", systemImage: "photo.stack")
                                            .padding(.horizontal, 12).frame(minHeight: 44)
                                    }
                                } else {
                                    Text("Tap a surface to see its photos")
                                        .font(.caption).padding(8).allowsHitTesting(false)
                                }
                            }
                            .foregroundStyle(.white)
                            .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 12))
                            .padding(6)
                            .allowsHitTesting(focusedPoint != nil)
                        }
                    }
            } else if let issue {
                ContentUnavailableView("Photo room unavailable", systemImage: "cube", description: Text(issue))
            } else {
                ProgressView("Loading photo room…")
            }
        }
        .frame(maxWidth: .infinity, minHeight: 280, maxHeight: .infinity)
        .sheet(isPresented: $showingAngles) {
            if let raw, let focusedPoint { SurfaceAngleSheet(raw: raw, world: focusedPoint) }
        }
        .task {
            guard room == nil else { return }
            do {
                let loaded = try await photoViewerRead { (try PhotoRoomMesh(url: url), try RoomCameraStop.load(raw: raw)) }
                stops = loaded.1
                room = loaded.0
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }
}

struct PhotoRoomMesh: Sendable {
    struct Primitive: Sendable {
        let positions: Data
        let normals: Data?
        let texcoords: Data?
        let indices: Data?
        let vertexCount: Int
        let triangleCount: Int
        let bytesPerIndex: Int
        let texture: Int?
        let doubleSided: Bool
        let color: SIMD4<Float>
    }

    let primitives: [Primitive]
    let textures: [Int: CGImage]
    let center: SIMD3<Float>
    let radius: Float
    let url: URL

    init(url: URL) throws {
        self.url = url
        let asset = try PhotoRoomGLB(url: url)
        var parts: [Primitive] = []
        var images: [Int: CGImage] = [:]
        var lower = SIMD3<Float>(repeating: .infinity)
        var upper = SIMD3<Float>(repeating: -.infinity)
        var bytesRemaining = 80 * 1024 * 1024
        let meshes = try asset.selectedMeshes()
        let totalPixels = (ProcessInfo.processInfo.physicalMemory >= 5_500_000_000 ? 48 : 24) * 1024 * 1024
        let budgets = try asset.textureBudgets(meshes: meshes, total: totalPixels)

        for mesh in meshes {
            for primitive in mesh.primitives {
                try Task.checkCancellation()
                guard parts.count < 512, primitive.mode == nil || primitive.mode == 4,
                      let positionID = primitive.attributes["POSITION"] else {
                    throw PhotoRoomError.unsupported
                }
                let positions = try asset.accessor(positionID, type: "VEC3", components: 3, formats: [5126])
                let normals = try primitive.attributes["NORMAL"].map {
                    try asset.accessor($0, type: "VEC3", components: 3, formats: [5126])
                }
                let texcoords = try primitive.attributes["TEXCOORD_0"].map {
                    try asset.accessor($0, type: "VEC2", components: 2, formats: [5126])
                }
                let indices = try primitive.indices.map {
                    try asset.accessor($0, type: "SCALAR", components: 1, formats: [5121, 5123, 5125])
                }
                let corners = indices?.count ?? positions.count
                guard (normals?.count ?? positions.count) == positions.count,
                      (texcoords?.count ?? positions.count) == positions.count,
                      corners.isMultiple(of: 3) else { throw PhotoRoomError.invalid }
                let indexWidth = max(2, indices?.width ?? 4)
                let vertexWidth = positions.width + (normals?.width ?? 0) + (texcoords?.width ?? 0)
                let bytes = positions.count * vertexWidth + (indices?.count ?? 0) * indexWidth
                guard bytes <= bytesRemaining else { throw PhotoRoomError.tooLarge }
                bytesRemaining -= bytes

                let positionData = try asset.pack(positions) { buffer, offset in
                    let point = SIMD3(photoFloat(buffer, offset), photoFloat(buffer, offset + 4),
                                      photoFloat(buffer, offset + 8))
                    guard point.x.isFinite, point.y.isFinite, point.z.isFinite else { throw PhotoRoomError.invalid }
                    lower = simd_min(lower, point)
                    upper = simd_max(upper, point)
                }
                let normalData = try normals.map { try asset.pack($0, validating: photoValidateFloats(3)) }
                let uvData = try texcoords.map { try asset.pack($0, validating: photoValidateFloats(2)) }
                let indexData = try indices.map { span in
                    try asset.pack(span, outputWidth: indexWidth) { buffer, offset in
                        let index = switch span.width {
                        case 1: UInt32(buffer[offset])
                        case 2: UInt32(UInt16(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt16.self)))
                        default: photoWord(buffer, offset)
                        }
                        guard Int(index) < positions.count else { throw PhotoRoomError.invalid }
                    }
                }

                var source: Int?
                var doubleSided = false
                var color = SIMD4<Float>(repeating: 1)
                if let materialID = primitive.material {
                    let material = try photoEntry(asset.document.materials ?? [], materialID)
                    doubleSided = material.doubleSided ?? false
                    if let factor = material.pbrMetallicRoughness?.baseColorFactor {
                        guard factor.count == 4, factor.allSatisfy({ (0...1).contains($0) }) else {
                            throw PhotoRoomError.invalid
                        }
                        color = SIMD4(factor[0], factor[1], factor[2], factor[3])
                    }
                    if let baseTexture = material.pbrMetallicRoughness?.baseColorTexture {
                        guard baseTexture.texCoord == nil || baseTexture.texCoord == 0, texcoords != nil else {
                            throw PhotoRoomError.unsupported
                        }
                        let texture = try photoEntry(asset.document.textures ?? [], baseTexture.index)
                        source = texture.source
                        if images[texture.source] == nil {
                            images[texture.source] = try asset.decodeTexture(texture.source, pixelBudget: budgets[texture.source] ?? 0)
                        }
                    }
                }
                parts.append(.init(positions: positionData, normals: normalData, texcoords: uvData,
                                   indices: indexData, vertexCount: positions.count, triangleCount: corners / 3,
                                   bytesPerIndex: indexWidth, texture: source, doubleSided: doubleSided, color: color))
            }
        }

        guard !parts.isEmpty else { throw PhotoRoomError.invalid }
        let halfExtent = (upper - lower) * 0.5
        let radius = simd_length(halfExtent)
        guard radius.isFinite, radius > 0, radius < 10_000 else { throw PhotoRoomError.invalid }
        primitives = parts
        textures = images
        center = lower + halfExtent
        self.radius = max(radius, 0.01)
    }
}

private struct PhotoRoomGLB {
    struct Document: Decodable {
        struct Asset: Decodable { let version: String }
        struct Buffer: Decodable { let byteLength: Int; let uri: String? }
        struct BufferView: Decodable {
            let buffer: Int
            let byteOffset: Int?
            let byteLength: Int
            let byteStride: Int?
        }
        struct Accessor: Decodable {
            struct Sparse: Decodable {}
            let bufferView: Int
            let byteOffset: Int?
            let componentType: Int
            let type: String
            let count: Int
            let normalized: Bool?
            let sparse: Sparse?
        }
        struct Mesh: Decodable {
            struct Primitive: Decodable {
                let attributes: [String: Int]
                let indices: Int?
                let material: Int?
                let mode: Int?
            }
            let primitives: [Primitive]
        }
        struct Material: Decodable {
            struct Appearance: Decodable {
                struct BaseColor: Decodable { let index: Int; let texCoord: Int? }
                let baseColorTexture: BaseColor?
                let baseColorFactor: [Float]?
            }
            let pbrMetallicRoughness: Appearance?
            let doubleSided: Bool?
        }
        struct Texture: Decodable { let source: Int }
        struct Image: Decodable { let mimeType: String; let bufferView: Int }
        struct Scene: Decodable { let nodes: [Int] }
        struct Node: Decodable {
            let mesh: Int?
            let children: [Int]?
            let matrix: [Float]?
            let translation: [Float]?
            let rotation: [Float]?
            let scale: [Float]?
        }

        let asset: Asset
        let buffers: [Buffer]
        let bufferViews: [BufferView]
        let accessors: [Accessor]
        let meshes: [Mesh]
        let materials: [Material]?
        let textures: [Texture]?
        let images: [Image]?
        let scene: Int?
        let scenes: [Scene]?
        let nodes: [Node]?
        let extensionsRequired: [String]?
    }

    struct Span {
        let start: Int
        let count: Int
        let stride: Int
        let width: Int
    }

    let document: Document
    private let file: Data
    private let binaryStart: Int
    private let binaryLength: Int

    init(url: URL) throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize, size >= 28 else { throw PhotoRoomError.invalid }
        guard size <= 192 * 1024 * 1024 else { throw PhotoRoomError.tooLarge }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count == size else { throw PhotoRoomError.invalid }
        let (jsonEnd, binaryStart, chunkLength) = try data.withUnsafeBytes { buffer in
            guard photoWord(buffer, 0) == 0x46546C67, photoWord(buffer, 4) == 2,
                  Int(photoWord(buffer, 8)) == size, photoWord(buffer, 16) == 0x4E4F534A else {
                throw PhotoRoomError.invalid
            }
            let end = 20 + Int(photoWord(buffer, 12))
            guard end.isMultiple(of: 4), end <= size - 8, end <= 2 * 1024 * 1024,
                  photoWord(buffer, end + 4) == 0x004E4942 else { throw PhotoRoomError.invalid }
            let binLength = Int(photoWord(buffer, end))
            guard binLength.isMultiple(of: 4), binLength == size - end - 8 else { throw PhotoRoomError.invalid }
            return (end, end + 8, binLength)
        }
        let document = try JSONDecoder().decode(Document.self, from: data[20..<jsonEnd])
        guard document.asset.version == "2.0", document.buffers.count == 1,
              document.buffers[0].uri == nil, document.extensionsRequired?.isEmpty != false else {
            throw PhotoRoomError.unsupported
        }
        let bufferLength = document.buffers[0].byteLength
        guard bufferLength >= 0, bufferLength <= chunkLength, chunkLength - bufferLength <= 3 else {
            throw PhotoRoomError.invalid
        }
        self.document = document
        file = data
        self.binaryStart = binaryStart
        binaryLength = bufferLength
    }

    func selectedMeshes() throws -> [Document.Mesh] {
        guard let scenes = document.scenes, !scenes.isEmpty else { return document.meshes }
        let scene = try photoEntry(scenes, document.scene ?? 0)
        let nodes = document.nodes ?? []
        var remaining = scene.nodes
        var visited: Set<Int> = []
        var selected: [Document.Mesh] = []
        while let id = remaining.popLast() {
            guard visited.insert(id).inserted, visited.count <= 512 else { throw PhotoRoomError.invalid }
            let node = try photoEntry(nodes, id)
            // Room vertices are exported in world coordinates. Identity nodes may organize atlas parts.
            guard node.matrix == nil || node.matrix == [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
                  node.translation == nil || node.translation == [0, 0, 0],
                  node.rotation == nil || node.rotation == [0, 0, 0, 1],
                  node.scale == nil || node.scale == [1, 1, 1] else { throw PhotoRoomError.unsupported }
            if let mesh = node.mesh { selected.append(try photoEntry(document.meshes, mesh)) }
            if let children = node.children { remaining.append(contentsOf: children) }
        }
        return selected
    }

    private func range(of view: Document.BufferView) throws -> Range<Int> {
        let offset = view.byteOffset ?? 0
        guard view.buffer == 0, offset >= 0, offset <= binaryLength,
              view.byteLength > 0, view.byteLength <= binaryLength - offset else { throw PhotoRoomError.invalid }
        let start = binaryStart + offset
        return start..<(start + view.byteLength)
    }

    func accessor(_ id: Int, type: String, components: Int, formats: Set<Int>) throws -> Span {
        let accessor = try photoEntry(document.accessors, id)
        guard accessor.type == type, formats.contains(accessor.componentType), accessor.normalized != true, accessor.sparse == nil,
              accessor.count > 0, accessor.count <= 16 * 1024 * 1024 else { throw PhotoRoomError.unsupported }
        let view = try photoEntry(document.bufferViews, accessor.bufferView)
        let range = try range(of: view)
        let componentWidth = switch accessor.componentType { case 5121: 1; case 5123: 2; default: 4 }
        let width = componentWidth * components
        let stride = view.byteStride ?? width
        let offset = accessor.byteOffset ?? 0
        guard stride >= width, stride <= 252, offset >= 0, offset <= range.count,
              offset % componentWidth == 0, stride % componentWidth == 0,
              (accessor.count - 1) * stride + width <= range.count - offset else { throw PhotoRoomError.invalid }
        return Span(start: range.lowerBound + offset, count: accessor.count, stride: stride, width: width)
    }

    func pack(_ span: Span, outputWidth: Int? = nil,
              validating validate: ((UnsafeRawBufferPointer, Int) throws -> Void)? = nil) throws -> Data {
        let width = outputWidth ?? span.width
        if span.stride == width, span.width == width {
            if let validate {
                try file.withUnsafeBytes { source in
                    for index in 0..<span.count {
                        if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                        try validate(source, span.start + index * width)
                    }
                }
            }
            return file.subdata(in: span.start..<(span.start + span.count * width))
        }
        var packed = Data(count: span.count * width)
        try file.withUnsafeBytes { source in
            try packed.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
                guard let sourceBase = source.baseAddress, let targetBase = target.baseAddress else {
                    throw PhotoRoomError.invalid
                }
                for index in 0..<span.count {
                    if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                    let offset = span.start + index * span.stride
                    try validate?(source, offset)
                    targetBase.advanced(by: index * width)
                        .copyMemory(from: sourceBase.advanced(by: offset), byteCount: span.width)
                }
            }
        }
        return packed
    }

    private func imageSource(_ id: Int) throws -> (CGImageSource, Int, Int) {
        let image = try photoEntry(document.images ?? [], id)
        guard image.mimeType == "image/jpeg" || image.mimeType == "image/png" else { throw PhotoRoomError.unsupported }
        let range = try range(of: photoEntry(document.bufferViews, image.bufferView))
        guard range.count <= 16 * 1024 * 1024 else { throw PhotoRoomError.tooLarge }
        guard let source = CGImageSourceCreateWithData(file.subdata(in: range) as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw PhotoRoomError.invalid }
        guard width <= 4096, height <= 4096 else { throw PhotoRoomError.tooLarge }
        return (source, width, height)
    }

    func textureBudgets(meshes: [Document.Mesh], total: Int) throws -> [Int: Int] {
        var ids = Set<Int>()
        for mesh in meshes {
            for part in mesh.primitives {
                guard let material = part.material else { continue }
                let paint = try photoEntry(document.materials ?? [], material)
                if let map = paint.pbrMetallicRoughness?.baseColorTexture {
                    ids.insert(try photoEntry(document.textures ?? [], map.index).source)
                }
            }
        }
        guard ids.count <= 512 else { throw PhotoRoomError.tooLarge }
        let sizes = try ids.map { id -> (Int, Int) in
            try Task.checkCancellation()
            let (_, width, height) = try imageSource(id)
            return (id, width * height)
        }.sorted { $0.1 < $1.1 }
        var available = total
        var budgets: [Int: Int] = [:]
        for (offset, size) in sizes.enumerated() {
            let pixels = min(size.1, available / (sizes.count - offset))
            budgets[size.0] = pixels
            available -= pixels
        }
        return budgets
    }

    func decodeTexture(_ id: Int, pixelBudget: Int) throws -> CGImage {
        let (source, width, height) = try imageSource(id)
        guard pixelBudget > 0 else { throw PhotoRoomError.tooLarge }
        let decoded: CGImage?
        if width * height <= pixelBudget {
            decoded = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        } else {
            let scale = sqrt(Double(pixelBudget) / Double(width * height))
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceShouldCacheImmediately: true,
                                            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(Double(max(width, height)) * scale))]
            decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        guard let decoded else { throw PhotoRoomError.invalid }
        return decoded
    }
}

/// One decoder services all focus taps, including taps that arrive while a JPEG is decoding.
private actor FocusedPhotoTexture {
    let url: URL
    private var asset: PhotoRoomGLB?

    init(url: URL) { self.url = url }

    func load(_ id: Int, preview: CGImage) throws -> CGImage? {
        try Task.checkCancellation()
        if asset == nil { asset = try PhotoRoomGLB(url: url) }
        guard let asset else { return nil }
        let native = try asset.decodeTexture(id, pixelBudget: 1920 * 1440)
        return native.width > preview.width || native.height > preview.height ? native : nil
    }
}

private func photoEntry<T>(_ array: [T], _ index: Int) throws -> T {
    guard array.indices.contains(index) else { throw PhotoRoomError.invalid }
    return array[index]
}

private func photoWord(_ buffer: UnsafeRawBufferPointer, _ offset: Int) -> UInt32 {
    UInt32(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
}

private func photoFloat(_ buffer: UnsafeRawBufferPointer, _ offset: Int) -> Float {
    Float(bitPattern: photoWord(buffer, offset))
}

private func photoValidateFloats(_ count: Int) -> (UnsafeRawBufferPointer, Int) throws -> Void {
    { buffer, offset in
        for index in 0..<count where !photoFloat(buffer, offset + index * 4).isFinite {
            throw PhotoRoomError.invalid
        }
    }
}

private enum PhotoRoomError: LocalizedError {
    case invalid, unsupported, tooLarge

    var errorDescription: String? {
        switch self {
        case .invalid: return "The room file is incomplete or contains invalid geometry or images."
        case .unsupported: return "The room file uses features this viewer cannot open."
        case .tooLarge: return "The photo room exceeds the viewer’s memory limit."
        }
    }
}

private struct PhotoRoomPreview: UIViewRepresentable {
    let room: PhotoRoomMesh

    let stops: [RoomCameraStop]
    let navigation: ModelNavigation
    let onFocus: (SIMD3<Float>) -> Void

    func makeUIView(context: Context) -> PhotoOrbitView {
        let view = PhotoOrbitView(room: room, stops: stops, navigation: navigation)
        view.onFocus = onFocus
        return view
    }
    func updateUIView(_ view: PhotoOrbitView, context: Context) { view.onFocus = onFocus }
}

final class PhotoOrbitView: ModelSceneView {
    private let previews: [Int: CGImage]
    private let detail: FocusedPhotoTexture
    private var nodes: [ObjectIdentifier: Int] = [:]
    private var materials: [Int: [SCNMaterial]] = [:]
    private var selected: Int?
    private(set) var detailTask: Task<Void, Never>?
    var onFocus: ((SIMD3<Float>) -> Void)?

    init(room: PhotoRoomMesh, stops: [RoomCameraStop], navigation: ModelNavigation) {
        previews = room.textures
        detail = FocusedPhotoTexture(url: room.url)
        super.init(navigation: navigation)
        accessibilityLabel = "Textured room model"
        guard let scene else { return }
        scene.background.contents = UIColor(white: 0.10, alpha: 1)
        for part in room.primitives {
            var sources = [geometrySource(part.positions, semantic: .vertex, count: part.vertexCount, components: 3)]
            if let normals = part.normals {
                sources.append(geometrySource(normals, semantic: .normal, count: part.vertexCount, components: 3))
            }
            if let texcoords = part.texcoords {
                sources.append(geometrySource(texcoords, semantic: .texcoord, count: part.vertexCount, components: 2))
            }
            let faces = SCNGeometryElement(data: part.indices, primitiveType: .triangles,
                                           primitiveCount: part.triangleCount, bytesPerIndex: part.bytesPerIndex)
            let geometry = SCNGeometry(sources: sources, elements: [faces])
            let material = SCNMaterial()
            material.isDoubleSided = part.doubleSided
            material.lightingModel = .constant
            let node = SCNNode(geometry: geometry)
            if let id = part.texture, let texture = room.textures[id] {
                // glTF and SceneKit's CGImage-backed material share top-left texture coordinates.
                material.diffuse.contents = texture
                nodes[ObjectIdentifier(node)] = id
                materials[id, default: []].append(material)
                material.diffuse.wrapS = .clamp
                material.diffuse.wrapT = .clamp
                material.diffuse.mipFilter = .linear
                material.diffuse.maxAnisotropy = 4
            } else {
                let c = part.color
                material.diffuse.contents = UIColor(red: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z),
                                                     alpha: CGFloat(c.w))
            }
            geometry.materials = [material]
            scene.rootNode.addChildNode(node)
        }
        setRoom(center: room.center, radius: room.radius, stops: stops)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("Use init(room:stops:navigation:)") }

    override func inspectSurface(_ hit: SCNHitTestResult) {
        let p = hit.worldCoordinates
        onFocus?(SIMD3(p.x, p.y, p.z))
        super.inspectSurface(hit)
    }

    override func inspectSurface(_ node: SCNNode) {
        let requested = nodes[ObjectIdentifier(node)]
        guard requested != selected else { return }
        detailTask?.cancel()
        detailTask = nil
        if let selected {
            for material in materials[selected] ?? [] { material.diffuse.contents = previews[selected] }
        }
        selected = requested
        guard let requested, let preview = previews[requested] else { return }
        detailTask = Task { [weak self, detail] in
            guard let image = try? await detail.load(requested, preview: preview),
                  !Task.isCancelled, let self, self.selected == requested else { return }
            for material in self.materials[requested] ?? [] { material.diffuse.contents = image }
            self.setNeedsDisplay()
        }
    }

    private func geometrySource(_ data: Data, semantic: SCNGeometrySource.Semantic,
                                count: Int, components: Int) -> SCNGeometrySource {
        SCNGeometrySource(data: data, semantic: semantic, vectorCount: count, usesFloatComponents: true,
                          componentsPerVector: components, bytesPerComponent: 4, dataOffset: 0,
                          dataStride: components * 4)
    }
}

struct RecordedPhotosView: View {
    let raw: URL

    var body: some View {
        RecordedPhotoLibrary(raw: raw)
            .id(raw)
    }
}

private struct RecordedPhotoLibrary: View {
    let raw: URL
    @State private var catalog: RecordedPhotoCatalog?
    @State private var issue: String?
    @State private var selection = 0
    @State private var decoder = RecordedPhotoDecoder()

    var body: some View {
        Group {
            if let catalog, !catalog.files.isEmpty {
                browser(catalog)
            } else if let issue {
                ContentUnavailableView("Photos unavailable", systemImage: "photo.on.rectangle", description: Text(issue))
            } else if catalog != nil {
                ContentUnavailableView("No recorded photos", systemImage: "photo.on.rectangle")
            } else {
                ProgressView("Finding recorded photos…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Recorded photos")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard catalog == nil else { return }
            do {
                catalog = try await photoViewerRead { try RecordedPhotoCatalog(raw: raw) }
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }

    private func browser(_ catalog: RecordedPhotoCatalog) -> some View {
        VStack(spacing: 12) {
            RecordedPhotoViewport(file: catalog.files[selection], firstTimestamp: catalog.firstTimestamp, decoder: decoder)
            RecordedPhotoControls(selection: $selection, count: catalog.files.count)
            if catalog.files.count > 1 {
                Slider(value: Binding(get: { Double(selection) }, set: { selection = Int($0.rounded()) }),
                       in: 0...Double(catalog.files.count - 1), step: 1) { Text("Photo") }
                    .accessibilityValue("\(selection + 1) of \(catalog.files.count)")
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 12)
    }
}

private struct SurfaceAngleSheet: View {
    let raw: URL
    let world: SIMD3<Float>
    @Environment(\.dismiss) private var dismiss
    @State private var angles: [SurfacePhotoAngle]?
    @State private var selection = 0
    @State private var decoder = RecordedPhotoDecoder()

    var body: some View {
        NavigationStack {
            Group {
                if let angles {
                    if angles.isEmpty {
                        ContentUnavailableView("No matching photo", systemImage: "photo",
                            description: Text("The recorded depth couldn’t confirm a clear view of this spot. Try a nearby surface."))
                    } else {
                        let angle = angles[selection]
                        VStack(alignment: .leading, spacing: 8) {
                            RecordedPhotoViewport(file: angle.file, firstTimestamp: nil, decoder: decoder, nativePoint: angle.nativePoint)
                            Text("The ring marks the selected spot.").font(.caption)
                            RecordedPhotoControls(selection: $selection, count: angles.count)
                        }
                        .padding()
                    }
                } else {
                    ProgressView("Finding views of this spot…")
                }
            }
            .navigationTitle("Photos of this spot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task {
            guard angles == nil else { return }
            do {
                angles = try await photoViewerRead { try SurfacePhotoAngles.find(in: raw, world: world) }
            } catch {
                if !Task.isCancelled { angles = [] }
            }
        }
    }
}

private struct RecordedPhotoControls: View {
    @Binding var selection: Int
    let count: Int

    var body: some View {
        HStack {
            Button { selection -= 1 } label: {
                Label("Previous photo", systemImage: "chevron.left").labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
            }
            .disabled(selection == 0)
            Spacer()
            Text("\(selection + 1) of \(count)").monospacedDigit()
            Spacer()
            Button { selection += 1 } label: {
                Label("Next photo", systemImage: "chevron.right").labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
            }
            .disabled(selection == count - 1)
        }
    }
}

struct RecordedPhotoCatalog: Sendable {
    let files: [URL]
    let firstTimestamp: Double?

    init(raw: URL) throws {
        let directory = try FileManager.default.contentsOfDirectory(at: raw, includingPropertiesForKeys: nil,
                                                                    options: .skipsHiddenFiles)
        let numbered = try directory.compactMap { file -> (Int, URL)? in
            try Task.checkCancellation()
            guard file.pathExtension == "json", let id = Int(file.deletingPathExtension().lastPathComponent), id >= 0
            else { return nil }
            return (id, file)
        }
        files = numbered.sorted { $0.0 < $1.0 }.map(\.1)
        firstTimestamp = files.first.flatMap { try? Self.metadata($0).timestamp }
    }

    static func metadata(_ file: URL) throws -> RGBDKeyframe {
        let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize, size <= 16 * 1024 else {
            throw RecordedPhotoError.metadata
        }
        return try JSONDecoder().decode(RGBDKeyframe.self, from: Data(contentsOf: file))
    }
}

struct RecordedPhotoViewport: View {
    let file: URL
    let firstTimestamp: Double?
    let decoder: RecordedPhotoDecoder
    var nativePoint: CGPoint? = nil
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { viewport in
            let displaySize = max(viewport.size.width, viewport.size.height) * displayScale
            let pixels = Int(min(2560, max(512, (displaySize / 128).rounded(.up) * 128)))
            RecordedPhotoPage(file: file, firstTimestamp: firstTimestamp, maxPixels: pixels, decoder: decoder, nativePoint: nativePoint)
                .id(file)
        }
    }
}

private struct RecordedPhotoPage: View {
    let file: URL
    let firstTimestamp: Double?
    let maxPixels: Int
    let decoder: RecordedPhotoDecoder
    let nativePoint: CGPoint?
    @State private var photo: RecordedPhoto?
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if let photo {
                    RecordedPhotoImage(photo: photo, nativePoint: nativePoint)
                } else if let issue {
                    ContentUnavailableView("Photo unavailable", systemImage: "photo", description: Text(issue))
                } else {
                    ProgressView().tint(.white).accessibilityLabel("Loading photo")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)
            .clipShape(.rect(cornerRadius: 10))

            if let photo {
                let frame = photo.frame
                VStack(alignment: .leading, spacing: 4) {
                    if let firstTimestamp {
                        let elapsed = max(0, frame.timestamp - firstTimestamp)
                        Text("Recorded at +\(elapsed, format: .number.precision(.fractionLength(2))) s")
                    } else {
                        Text("Camera timestamp \(frame.timestamp, format: .number.precision(.fractionLength(2))) s")
                    }
                    Text("RGB \(frame.imageWidth) × \(frame.imageHeight) · Depth \(frame.depthWidth) × \(frame.depthHeight)")
                    if frame.confidenceFile != nil { Text("Depth confidence recorded") }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .task(id: maxPixels) {
            do {
                // Skip intermediate slider positions when the user is scrubbing.
                try await Task.sleep(for: .milliseconds(100))
                let loaded = try await decoder.load(file, maxPixels: maxPixels)
                try Task.checkCancellation()
                photo = loaded
                issue = nil
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }
}

struct RecordedPhotoImage: View {
    let photo: RecordedPhoto
    let nativePoint: CGPoint?

    var body: some View {
        Image(uiImage: UIImage(cgImage: photo.image, scale: 1, orientation: photo.orientation))
            .resizable()
            .scaledToFit()
            .overlay {
                if let nativePoint {
                    let point = photo.displayPoint(nativePoint)
                    GeometryReader { image in
                        ZStack {
                            Circle().stroke(.black, lineWidth: 5)
                            Circle().stroke(.yellow, lineWidth: 2)
                        }
                        .frame(width: 20, height: 20)
                        .position(x: point.x * image.size.width, y: point.y * image.size.height)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .accessibilityLabel("Recorded photo \(photo.frame.id)")
    }
}

actor RecordedPhotoDecoder {
    func load(_ file: URL, maxPixels: Int) throws -> RecordedPhoto {
        try Task.checkCancellation()
        return try RecordedPhoto(file: file, maxPixels: maxPixels)
    }
}

struct RecordedPhotoSource {
    let source: CGImageSource
    let width: Int
    let height: Int
    let exif: CGImagePropertyOrientation
    var rotateIntoPortrait: Bool { width > height && exif == .up }

    static func sidecar(_ name: String, in raw: URL) -> URL? {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              !name.contains("\\"), !name.utf8.contains(0) else { return nil }
        return raw.appendingPathComponent(name)
    }

    init(frame: RGBDKeyframe, file: URL) throws {
        guard let imageFile = Self.sidecar(frame.imageFile, in: file.deletingLastPathComponent()), frame.timestamp.isFinite,
              frame.imageWidth > 0, frame.imageHeight > 0, frame.depthWidth > 0, frame.depthHeight > 0 else {
            throw RecordedPhotoError.metadata
        }
        let values = try imageFile.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let bytes = values.fileSize, bytes <= 24 * 1024 * 1024,
              let source = CGImageSourceCreateWithURL(imageFile as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, width <= 8192, height > 0, height <= 8192 else { throw RecordedPhotoError.image }
        self.source = source
        self.width = width
        self.height = height
        exif = CGImagePropertyOrientation(rawValue: properties[kCGImagePropertyOrientation] as? UInt32 ?? 1) ?? .up
    }
}

struct RecordedPhoto: Sendable {
    let frame: RGBDKeyframe
    let image: CGImage
    let orientation: UIImage.Orientation
    private let sensorToDisplay: CGImagePropertyOrientation

    func displayPoint(_ p: CGPoint) -> CGPoint {
        switch sensorToDisplay {
        case .up: return p
        case .upMirrored: return CGPoint(x: 1 - p.x, y: p.y)
        case .down: return CGPoint(x: 1 - p.x, y: 1 - p.y)
        case .downMirrored: return CGPoint(x: p.x, y: 1 - p.y)
        case .leftMirrored: return CGPoint(x: p.y, y: p.x)
        case .right: return CGPoint(x: 1 - p.y, y: p.x)
        case .rightMirrored: return CGPoint(x: 1 - p.y, y: 1 - p.x)
        case .left: return CGPoint(x: p.y, y: 1 - p.x)
        @unknown default: return p
        }
    }

    init(file: URL, maxPixels: Int) throws {
        let frame = try RecordedPhotoCatalog.metadata(file)
        let original = try RecordedPhotoSource(frame: frame, file: file)
        try Task.checkCancellation()
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixels]
        guard let image = CGImageSourceCreateThumbnailAtIndex(original.source, 0, options as CFDictionary)
        else { throw RecordedPhotoError.image }
        self.frame = frame
        self.image = image
        // Recorder JPEGs keep the rear sensor's landscape orientation. Apply orientation only to display.
        orientation = original.rotateIntoPortrait ? .right : .up
        sensorToDisplay = original.rotateIntoPortrait ? .right : original.exif
    }
}

private enum RecordedPhotoError: LocalizedError {
    case metadata, image

    var errorDescription: String? {
        switch self {
        case .metadata: return "The frame metadata is missing or invalid."
        case .image: return "The recorded JPEG is missing, invalid, or too large."
        }
    }
}

private func photoViewerRead<T: Sendable>(_ read: @escaping @Sendable () throws -> T) async throws -> T {
    let work = Task.detached(priority: .userInitiated, operation: read)
    let value = try await withTaskCancellationHandler {
        try await work.value
    } onCancel: {
        work.cancel()
    }
    try Task.checkCancellation()
    return value
}
