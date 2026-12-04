import Foundation
import simd

@main enum StairStepMeasurementsRegression {
    typealias Solver = StairStepMeasurements
    typealias V3 = SIMD3<Float>
    typealias Sample = Solver.Sample
    typealias View = Solver.View
    static let faces: [Float] = [0.34, 0.618, 0.929, 1.176]
    static let heights: [Float] = [0, 0.158, 0.337, 0.502, 0.69]
    static let width: Float = 1.1, length: Float = 1.6
    static let eyes: [V3] = [V3(-1, 1.46, 0.54), V3(-1.31, 1.40, 0.62), V3(-1.55, 1.56, 0.47),
                           V3(-0.52, 1.51, 0.44), V3(-0.19, 1.53, 0.59), V3(0.15, 1.65, 0.50),
                           V3(0.38, 1.70, 0.68), V3(0.68, 1.87, 0.45), V3(-0.99, 1.46, 0.81),
                           V3(-0.22, 1.52, 0.34), V3(0.15, 1.65, 0.76)]

    struct Flight {
        let angle: Float
        let origin: V3
        let noses: [Float]
        init(angle: Float = 0, origin: V3 = .zero, noses: [Float] = [0, 0, 0, 0]) {
            self.angle = angle
            self.origin = origin
            self.noses = noses
        }
        func rotate(_ v: V3) -> V3 { V3(cos(angle)*v.x-sin(angle)*v.z, v.y, sin(angle)*v.x+cos(angle)*v.z) }
        func world(_ p: V3) -> V3 { rotate(p) + origin }
        var stair: StairEvidence.Stair {
            // Supply the corners starting at the far end and put the cross-flight axis first.
            let bounds = [V3(length,0,width), V3(length,0,0), V3(0,0,0), V3(0,0,width)]
            let outline = bounds.map { world($0) }.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.z)) }
            return .init(id: UUID(), outline: outline, bottom: Double(origin.y), top: Double(origin.y+heights.last!))
        }

        // Physical sightline occlusion by the intervening solid risers and 2.4 cm thick projecting
        // tread boards. Only points visible from this particular eye become depth witnesses.
        func visible(_ p: V3, eye: V3) -> Bool {
            guard p.x > eye.x + 0.05 else { return false }
            func rayY(_ x: Float) -> Float { p.y + (eye.y-p.y)*(p.x-x)/(p.x-eye.x) }
            for i in faces.indices {
                let front = faces[i], lip = front-noses[i], top = heights[i+1]
                if front < p.x-0.0001 && front > eye.x && rayY(front) < top { return false }
                if lip < p.x-0.0001 && lip > eye.x && rayY(lip) >= top-0.024 && rayY(lip) <= top { return false }
                if p.x >= lip && p.x < front && p.y < top-0.024 && rayY(lip) >= top-0.024 { return false }
                if p.x == front && noses[i] > 0 && p.y < top-0.024 && rayY(lip) >= top-0.024 { return false }
            }
            return true
        }
        func view(_ id: Int, eye: V3, shift: V3 = .zero,
                  accept: (V3, V3) -> Bool = { _,_ in true }) -> View {
            var samples = [Sample]()
            func emit(_ p: V3, _ n: V3) {
                if visible(p, eye: eye) && accept(p,n) { samples.append(Sample(point: world(p+shift), normal: rotate(n))) }
            }
            for zi in 0...35 {
                let z = 0.025 + Float(zi)*0.03
                for i in heights.indices {
                    let start = i == 0 ? Float(0) : faces[i-1]-noses[i-1]
                    let end = i == faces.count ? length : faces[i]
                    for x in stride(from: start + 0.006, through: end-0.005, by: 0.012) { emit(V3(x, heights[i], z), V3(0,1,0)) }
                }
                for i in faces.indices {
                    let cap = noses[i] > 0 ? Float(0.024) : 0
                    for y in stride(from: heights[i]+0.006, through: heights[i+1]-cap-0.005, by: 0.008) {
                        emit(V3(faces[i],y,z), V3(-1,0,0))
                    }
                    if cap > 0 {
                        for inset: Float in [0.006, 0.009, 0.012, 0.016, 0.020] {
                            emit(V3(faces[i]-noses[i],heights[i+1]-inset,z), V3(-1,0,0))
                        }
                    }
                }
            }
            return View(id: id, timestamp: Double(id), eye: world(eye+shift), samples: samples)
        }
    }

    static func main() throws {
        let flat = Flight(angle: 0.93, origin: V3(-4, 1.2, 7))
        let data = eyes.enumerated().map { flat.view($0.offset, eye: $0.element) }
        let rows = try Solver.solve(stair: flat.stair, views: data)
        checkRows(rows, on: flat, expectEdges: true)
        let headedDown = data.reversed().enumerated().map { View(id: $0.offset, timestamp: Double($0.offset), eye: $0.element.eye, samples: $0.element.samples) }
        checkRows(try Solver.solve(stair: flat.stair, views: headedDown), on: flat, expectEdges: true)

        let nosed = Flight(angle: -1.7, origin: V3(2,-2,-3), noses: [0.007,0.053,0.012,0.045])
        let withNoses = eyes.enumerated().map { nosed.view($0.offset, eye: $0.element) }
        let withNosing = try Solver.solve(stair: nosed.stair, views: withNoses)
        checkRows(withNosing, on: nosed, expectEdges: false)
        precondition(withNosing[0].leadingEdgeGoing != nil)
        precondition(abs(withNosing[0].leadingEdgeGoing! - withNosing[0].treadRun!) > 0.03)

        func solve(_ views: [View]) -> [Solver.Step] { try! Solver.solve(stair: flat.stair, views: views) }
        precondition(solve([data[0]]).isEmpty)
        let repeated = data.enumerated().map { View(id: $0.offset, timestamp: Double($0.offset), eye: data[0].eye, samples: data[0].samples) }
        precondition(solve(repeated).isEmpty)
        precondition(solve([data[0], data[0], data[1]]).isEmpty)
        let simultaneous = data.map { View(id: $0.id, timestamp: 0, eye: $0.eye, samples: $0.samples) }
        precondition(solve(simultaneous).isEmpty)
        func clipped(_ accept: (V3,V3)->Bool) -> [Solver.Step] {
            solve(eyes.enumerated().map { flat.view($0.offset, eye: $0.element, accept: accept) })
        }
        precondition(clipped { _, n in n.y > 0.9 }.isEmpty)
        precondition(clipped { _, n in n.y < 0.1 }.isEmpty)
        precondition(clipped { p, _ in p.z < width*0.5 }.isEmpty)
        // A missing vertical face is not a double-height riser or a double-width tread.
        let gap = clipped { p,n in n.y > 0.9 || abs(p.x-faces[2]) > 0.01 }
        precondition(gap.count == 2 && abs(gap[0].treadRun! - (faces[1]-faces[0])) < 0.001 && gap[1].treadRun == nil)
        // Removing only the upper tread's nose leaves observed face-to-face spacing, but no
        // independent upper-surface witness close enough to report physical leading-edge depth.
        let hiddenEdges = clipped { p,n in n.y < 0.1 || !faces.indices.contains { i in
            abs(p.y-heights[i+1]) < 0.01 && p.x < faces[i] + 0.051
        } }
        checkRows(hiddenEdges, on: flat, expectEdges: false)
        precondition(hiddenEdges.allSatisfy { $0.leadingEdgeGoing == nil })
        // One view reports upper-tread material protruding into otherwise measured free space.
        // Other views cannot vote away the contradictory evidence at this particular edge.
        let incompatibleTop = (0..<48).map { i in
            Sample(point: flat.world(V3(faces[1]-0.089, heights[2], 0.04 + Float(i)*0.022)), normal: V3(0,1,0))
        }
        var conflicting = data
        conflicting[0] = View(id: data[0].id, timestamp: data[0].timestamp, eye: data[0].eye,
                              samples: data[0].samples+incompatibleTop)
        let conflictingRows = solve(conflicting)
        precondition(conflictingRows.count == 4 && conflictingRows[0].treadRun != nil)
        precondition(conflictingRows[0].leadingEdgeGoing == nil && conflictingRows[1].leadingEdgeGoing == nil)
        // Two endpoint patches with a missing middle are insufficient evidence of a continuous tread.
        let missingMiddle = clipped { p, n in n.y < 0.1 || abs(p.y-heights[2]) > 0.01 || !(0.733...0.841).contains(p.x) }
        precondition(missingMiddle.allSatisfy { abs($0.upperElevation - (flat.origin.y+heights[2])) > 0.005 || $0.treadRun == nil })
        let rival = flat.view(10, eye: eyes[1], shift: V3(0.115,0,0))
        let shifted = View(id: 100, timestamp: 100, eye: rival.eye, samples: rival.samples)
        precondition(solve(data+[shifted]).isEmpty)
        // Each surface moved only 1.9 cm but adjacent surfaces moved oppositely. The actual
        // co-observed rise differs by 3.8 cm, even though each elevation in isolation agrees.
        let warped = data[0].samples.map { s in
            let y = s.point.y - flat.origin.y
            let i = heights.indices.dropLast().first { y <= heights[$0+1] } ?? heights.count-2
            let t = min(1, max(0, (y-heights[i])/(heights[i+1]-heights[i])))
            let offset: Float = (i.isMultiple(of: 2) ? -0.019 : 0.019) * (1-2*t)
            return Sample(point: s.point + V3(0,offset,0), normal: s.normal)
        }
        let conflictingHeights = View(id: 101, timestamp: 101, eye: data[0].eye, samples: warped)
        precondition(solve(data+[conflictingHeights]).isEmpty)
        let winder = data.map { view in View(id: view.id, timestamp: view.timestamp, eye: view.eye, samples: view.samples.map { sample in
            let local = sample.point-flat.origin
            let cross = -sin(flat.angle)*local.x+cos(flat.angle)*local.z
            let offset: Float = cross > width*0.5 ? 0.10 : 0
            return Sample(point: sample.point + flat.rotate(V3(offset,0,0)), normal: sample.normal)
        }) }
        precondition(solve(winder).isEmpty)
        let ramp = data.map { view in View(id: view.id, timestamp: view.timestamp, eye: view.eye, samples:
            view.samples.map { Sample(point: $0.point, normal: flat.rotate(simd_normalize(V3(-0.5,1,0)))) }) }
        precondition(solve(ramp).isEmpty)
        print("PASS individual unequal risers, face-to-face runs and physically sightline-bounded adjacent leading edges, variable nosings, rotation, descent, missing surfaces and ambiguous passes")
    }

    static func checkRows(_ rows: [Solver.Step], on flight: Flight, expectEdges: Bool) {
        precondition(rows.count == faces.count, "expected \(faces.count) risers, got \(rows.count): \(rows)")
        for i in rows.indices {
            let row = rows[i]
            precondition(abs(row.riserHeight - (heights[i+1]-heights[i])) < 0.002 && row.viewCount >= 2)
            if i+1 < faces.count {
                let faceRun = faces[i+1]-faces[i]
                precondition(abs((row.treadRun ?? 0) - faceRun) < 0.003, "\(row)")
                if expectEdges || row.leadingEdgeGoing != nil {
                    let actual = faceRun + flight.noses[i] - flight.noses[i+1]
                    precondition(abs((row.leadingEdgeGoing ?? 0) - actual) < 0.018, "expected going \(actual), got \(row)")
                }
            } else { precondition(row.treadRun == nil && row.leadingEdgeGoing == nil) }
        }
    }
}
