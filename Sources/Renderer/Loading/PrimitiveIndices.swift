import CModelGPU
import GLTFKit2

// Canonical lists let strips, fans and loops share the ordinary draw and sorting paths.
struct PrimitiveIndices {
    let mode: GLTFPrimitiveType
    let count: UInt32
    let topology: UInt32

    init(_ primitive: GLTFPrimitive) throws {
        mode = primitive.primitiveType
        let input = primitive.indices?.count ?? primitive.attribute(forName: "POSITION")?.accessor.count ?? 0
        guard input > 0, input <= Int(UInt32.max) else { throw GLBModelError("Invalid primitive index count.") }
        let expanded: Int
        switch mode {
        case .points:
            topology = UInt32(ModelPoints)
            expanded = input
        case .lines where input.isMultiple(of: 2):
            topology = UInt32(ModelLines)
            expanded = input
        case .lineLoop where input >= 2:
            topology = UInt32(ModelLines)
            expanded = input * 2
        case .lineStrip where input >= 2:
            topology = UInt32(ModelLines)
            expanded = (input - 1) * 2
        case .triangles where input.isMultiple(of: 3):
            topology = UInt32(ModelTriangles)
            expanded = input
        case .triangleStrip where input >= 3, .triangleFan where input >= 3:
            topology = UInt32(ModelTriangles)
            expanded = (input - 2) * 3
        default: throw GLBModelError("Invalid index count for primitive topology.")
        }
        guard let count = UInt32(exactly: expanded) else { throw GLBModelError("Too many primitive indices.") }
        self.count = count
    }

    func append(to output: inout [UInt32], vertexBase: UInt32, vertexCount: Int,
                source: [UInt32]?, mirrored: Bool) throws {
        guard output.count + Int(count) <= Int(UInt32.max) else { throw GLBModelError("Too many primitive indices.") }
        let start = output.count
        let n = source?.count ?? vertexCount
        if mode == .triangles || mode == .lines || mode == .points {
            if let source {
                for (i, index) in source.enumerated() {
                    if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                    guard index < vertexCount else { throw GLBModelError("Index outside the vertex buffer.") }
                    output.append(vertexBase + index)
                }
            } else {
                output.append(contentsOf: vertexBase..<(vertexBase + UInt32(vertexCount)))
            }
        } else {
            var first: UInt32 = 0, prev2: UInt32 = 0, prev: UInt32 = 0
            for i in 0..<n {
                if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                let index = source?[i] ?? UInt32(i)
                guard index < vertexCount else { throw GLBModelError("Index outside the vertex buffer.") }
                let current = vertexBase + index
                if i == 0 { first = current }
                if topology == ModelLines, i >= 1 {
                    output.append(prev)
                    output.append(current)
                } else if topology == ModelTriangles, i >= 2 {
                    if mode == .triangleFan {
                        output.append(first)
                        output.append(prev)
                    } else if i.isMultiple(of: 2) {
                        output.append(prev2)
                        output.append(prev)
                    } else {
                        output.append(prev)
                        output.append(prev2)
                    }
                    output.append(current)
                }
                prev2 = prev
                prev = current
            }
            if mode == .lineLoop {
                output.append(prev)
                output.append(first)
            }
        }
        if mirrored && topology == ModelTriangles {
            for i in stride(from: start, to: output.count, by: 3) { output.swapAt(i + 1, i + 2) }
        }
    }
}
