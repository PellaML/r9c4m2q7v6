import Foundation
import Metal

typealias Record = [String: Any]

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require<T>(_ value: T?, _ message: String) throws -> T {
    guard let value = value else { throw Failure(message) }
    return value
}

let size = 32
let rect = (x: 8, y: 8, w: 7, h: 9)
let sentinel: UInt32 = 0xffff
let words = SIMD4<UInt32>(Float(4918).bitPattern, 0x80000000, 0x00000001, 0x7cf01234)

struct Vertex {
    let clip: SIMD4<Float>
    let words: SIMD4<UInt32>
}

func cornerVertices(_ weights: [Float]) -> [Vertex] {
    let offsets = [(0, 0), (rect.w, 0), (0, rect.h), (rect.w, rect.h)]
    return zip(offsets, weights).map { corner, w in
        let x = 2 * Float(rect.x + corner.0) / Float(size) - 1
        let y = 1 - 2 * Float(rect.y + corner.1) / Float(size)
        return Vertex(clip: SIMD4(x * w, y * w, 0.5 * w, w), words: words)
    }
}

func makePipeline(device: MTLDevice, library: MTLLibrary, interpolation: String) throws -> MTLRenderPipelineState {
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = try require(library.makeFunction(name: interpolation + "_vertex"), "missing vertex function")
    descriptor.fragmentFunction = try require(library.makeFunction(name: interpolation + "_words"), "missing fragment function")
    descriptor.rasterSampleCount = 1
    descriptor.colorAttachments[0].pixelFormat = .rgba32Uint
    descriptor.colorAttachments[0].writeMask = .all
    descriptor.colorAttachments[0].isBlendingEnabled = false
    return try device.makeRenderPipelineState(descriptor: descriptor)
}

func draw(vertices: Data, pipeline: MTLRenderPipelineState, target: MTLTexture, queue: MTLCommandQueue) throws -> Data {
    let command = try require(queue.makeCommandBuffer(), "no command buffer")
    let pass = MTLRenderPassDescriptor()
    let color = pass.colorAttachments[0]!
    color.texture = target
    color.loadAction = .clear
    color.storeAction = .store
    let s = Double(sentinel)
    color.clearColor = MTLClearColorMake(s, s, s, s)

    let encoder = try require(command.makeRenderCommandEncoder(descriptor: pass), "no render encoder")
    encoder.setRenderPipelineState(pipeline)
    encoder.setCullMode(.none)
    encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(size), height: Double(size), znear: 0, zfar: 1))
    vertices.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
        encoder.setVertexBytes(buffer.baseAddress!, length: buffer.count, index: 0)
    }
    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    encoder.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    guard command.status == .completed else { throw Failure("GPU completion: \(String(describing: command.error))") }

    let rowBytes = size * MemoryLayout<SIMD4<UInt32>>.stride
    var pixels = Data(count: size * rowBytes)
    pixels.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
        target.getBytes(buffer.baseAddress!, bytesPerRow: rowBytes, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
    }
    return pixels
}

func observe(_ source: String) throws -> Record {
    guard MemoryLayout<Vertex>.stride == 32, MemoryLayout<Vertex>.offset(of: \.words) == 16 else {
        throw Failure("unexpected vertex layout")
    }
    let device = try require(MTLCreateSystemDefaultDevice(), "no Metal device")
    let queue = try require(device.makeCommandQueue(), "no command queue")
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Uint, width: size, height: size, mipmapped: false)
    descriptor.usage = .renderTarget
    descriptor.storageMode = .shared
    let target = try require(device.makeTexture(descriptor: descriptor), "no integer target")
    let groups: [(String, [[Float]])] = [
        ("center_perspective", [Float(0.375), 1.75, 3.0].map { Array(repeating: $0, count: 4) }),
        ("center_no_perspective", [[1.0, 1.5, 2.25, 0.75]])
    ]
    let diagonals = [("tr_bl", [0, 1, 2, 3]), ("tl_br", [1, 0, 3, 2])]
    var draws = [Record]()
    for fast in [false, true] {
        let options = MTLCompileOptions()
        options.languageVersion = .version3_1
        options.mathMode = fast ? .fast : .safe
        options.mathFloatingPointFunctions = fast ? .fast : .precise
        let library = try device.makeLibrary(source: source, options: options)
        let mode = options.mathMode == .fast ? "fast" : "safe"
        let functions = options.mathFloatingPointFunctions == .fast ? "fast" : "precise"
        for (interpolation, cases) in groups {
            let pipeline = try makePipeline(device: device, library: library, interpolation: interpolation)
            for weights in cases {
                let corners = cornerVertices(weights)
                for (diagonal, order) in diagonals {
                    let vertices = order.map { corners[$0] }.withUnsafeBytes { Data($0) }
                    let pixels = try draw(vertices: vertices, pipeline: pipeline, target: target, queue: queue)
                    draws.append([
                        "math_mode": mode, "math_functions": functions, "interpolation": interpolation,
                        "w_tl_tr_bl_br": weights, "diagonal": diagonal,
                        "vertices_le_base64": vertices.base64EncodedString(),
                        "pixels_rgba32uint_le_base64": pixels.base64EncodedString()
                    ])
                }
            }
        }
    }
    return [
        "device": device.name, "registry_id": String(format: "0x%016llx", device.registryID),
        "language_version": "3.1", "format": "rgba32Uint", "sample_count": target.sampleCount,
        "size": [target.width, target.height], "rect_xywh": [rect.x, rect.y, rect.w, rect.h],
        "sentinel_rgba": Array(repeating: sentinel, count: 4),
        "vertex_layout": ["clip_xyzw_f32", "varying_rgba_u32_bits"], "draws": draws
    ]
}

do {
    let args = CommandLine.arguments
    guard args.count == 3 else { throw Failure("expected shader and output paths") }
    let source = try String(contentsOfFile: args[1], encoding: .utf8)
    let result = try observe(source)
    let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    try data.write(to: URL(fileURLWithPath: args[2]), options: .atomic)
} catch {
    fputs("ERROR: \(error)\n", stderr)
    exit(1)
}
