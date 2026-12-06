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

struct GPU {
    let device: MTLDevice
    let queue: MTLCommandQueue

    init() throws {
        let d = try require(MTLCreateSystemDefaultDevice(), "no Metal device")
        device = d
        queue = try require(d.makeCommandQueue(), "no command queue")
    }

    func buffer<T>(_ values: [T]) throws -> MTLBuffer {
        try values.withUnsafeBytes { bytes in
            try require(device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count,
                                          options: .storageModeShared), "no upload buffer")
        }
    }

    func compile(_ source: String, fast: Bool) throws -> (MTLLibrary, Record) {
        let options = MTLCompileOptions()
        options.languageVersion = .version3_1
        options.mathMode = fast ? .fast : .safe
        options.mathFloatingPointFunctions = fast ? .fast : .precise
        let library = try device.makeLibrary(source: source, options: options)
        let settings: Record = [
            "language": "3.1", "math_mode": fast ? "fast" : "safe",
            "math_functions": fast ? "fast" : "precise", "preserve_invariance": options.preserveInvariance
        ]
        return (library, settings)
    }

    func pipeline(_ library: MTLLibrary, vertex: String, fragment: String, format: MTLPixelFormat,
                  blend: Bool = false) throws -> MTLRenderPipelineState {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = try require(library.makeFunction(name: vertex), "missing \(vertex)")
        d.fragmentFunction = try require(library.makeFunction(name: fragment), "missing \(fragment)")
        d.rasterSampleCount = 1
        let a = d.colorAttachments[0]!
        a.pixelFormat = format
        a.writeMask = .all
        a.isBlendingEnabled = blend
        if blend {
            a.sourceRGBBlendFactor = .zero
            a.destinationRGBBlendFactor = .oneMinusSourceColor
            a.rgbBlendOperation = .add
            a.sourceAlphaBlendFactor = .zero
            a.destinationAlphaBlendFactor = .zero
            a.alphaBlendOperation = .add
        }
        return try device.makeRenderPipelineState(descriptor: d)
    }

    func submit(_ encode: (MTLCommandBuffer) throws -> Void) throws {
        let cb = try require(queue.makeCommandBuffer(), "no command buffer")
        try encode(cb)
        cb.commit()
        cb.waitUntilCompleted()
        guard cb.status == .completed else { throw Failure("GPU completion: \(String(describing: cb.error))") }
    }
}

func renderPass(_ texture: MTLTexture, load: MTLLoadAction) -> MTLRenderPassDescriptor {
    let p = MTLRenderPassDescriptor()
    p.colorAttachments[0].texture = texture
    p.colorAttachments[0].loadAction = load
    p.colorAttachments[0].storeAction = .store
    return p
}

struct LinearTarget {
    let texture: MTLTexture
    let upload: MTLBuffer
    let readback: MTLBuffer
    let expectedPreload: Data
    let pitch: Int
    let offset: Int

    init(_ gpu: GPU, width: Int, height: Int, destinations: [UInt16]) throws {
        let alignment = max(256, gpu.device.minimumLinearTextureAlignment(for: .r16Float))
        let rowPitch = (width * 2 / alignment + 1) * alignment
        pitch = rowPitch
        offset = alignment
        let length = alignment + height * rowPitch + alignment

        let backing = try require(gpu.device.makeBuffer(length: height * rowPitch, options: .storageModeShared),
                                  "no linear backing buffer")
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: width,
                                                         height: height, mipmapped: false)
        d.storageMode = .shared
        d.usage = .renderTarget
        texture = try require(backing.makeTexture(descriptor: d, offset: 0, bytesPerRow: rowPitch),
                              "no linear R16Float target")
        guard texture.buffer != nil, texture.bufferBytesPerRow == rowPitch, texture.sampleCount == 1 else {
            throw Failure("unexpected linear texture layout")
        }

        var input = [UInt8](repeating: 0x5a, count: length)
        var expected = [UInt8](repeating: 0xa5, count: length)
        for (i, word) in destinations.enumerated() {
            let pos = alignment + (i / width) * rowPitch + 2 * (i % width)
            input[pos] = UInt8(truncatingIfNeeded: word)
            input[pos + 1] = UInt8(word >> 8)
            expected[pos] = input[pos]
            expected[pos + 1] = input[pos + 1]
        }
        upload = try gpu.buffer(input)
        expectedPreload = Data(expected)
        readback = try require(gpu.device.makeBuffer(length: length, options: .storageModeShared), "no readback buffer")
    }

    var size: MTLSize { MTLSize(width: texture.width, height: texture.height, depth: 1) }

    func read(_ gpu: GPU) throws -> Data {
        memset(readback.contents(), 0xa5, readback.length)
        try gpu.submit { cb in
            let blit = try require(cb.makeBlitCommandEncoder(), "no read encoder")
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOriginMake(0, 0, 0),
                      sourceSize: size, to: readback, destinationOffset: offset,
                      destinationBytesPerRow: pitch, destinationBytesPerImage: pitch * texture.height)
            blit.endEncoding()
        }
        return Data(bytes: readback.contents(), count: readback.length)
    }

    func preload(_ gpu: GPU) throws -> Data {
        try gpu.submit { cb in
            let blit = try require(cb.makeBlitCommandEncoder(), "no preload encoder")
            blit.copy(from: upload, sourceOffset: offset, sourceBytesPerRow: pitch,
                      sourceBytesPerImage: pitch * texture.height, sourceSize: size, to: texture,
                      destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOriginMake(0, 0, 0))
            blit.endEncoding()
        }
        let bytes = try read(gpu)
        guard bytes == expectedPreload else {
            let i = bytes.indices.first { bytes[$0] != expectedPreload[$0] }!
            throw Failure("preload byte \(i): expected \(expectedPreload[i]), observed \(bytes[i])")
        }
        return bytes
    }
}

func observeA(_ gpu: GPU, source: String, cases: [[UInt16]]) throws -> Record {
    let counts = [264, 264, 3]
    guard cases.count == counts.reduce(0, +), cases.allSatisfy({ $0.count == 4 }) else {
        throw Failure("invalid source table")
    }
    let width = 532, height = 5
    var sources = [UInt16](repeating: 0x3800, count: width * height)
    var destinations = (0..<(width * height)).map { i in
        UInt16(0x3900 + ((i % width + 17 * (i / width)) & 127))
    }
    var index = 0
    for (row, count) in counts.enumerated() {
        for column in 0..<count {
            for alpha in 0..<2 {
                let i = (row + 1) * width + 2 + column * 2 + alpha
                sources[i] = cases[index][0]
                destinations[i] = cases[index][1]
            }
            index += 1
        }
    }
    let target = try LinearTarget(gpu, width: width, height: height, destinations: destinations)
    let sourceBuffer = try gpu.buffer(sources)
    var runs = [Record]()
    for fast in [false, true] {
        let (library, settings) = try gpu.compile(source, fast: fast)
        for blend in [true, false] {
            let pipeline = try gpu.pipeline(library, vertex: "triangle", fragment: "source_red",
                                            format: .r16Float, blend: blend)
            var run: Record = ["compile": settings, "blend": blend]
            for scissored in [true, false] {
                let preload = try target.preload(gpu)
                try gpu.submit { cb in
                    let p = renderPass(target.texture, load: .load)
                    let enc = try require(cb.makeRenderCommandEncoder(descriptor: p), "no red encoder")
                    enc.setRenderPipelineState(pipeline)
                    enc.setFragmentBuffer(sourceBuffer, offset: 0, index: 0)
                    var rowWidth = UInt32(width)
                    enc.setFragmentBytes(&rowWidth, length: MemoryLayout<UInt32>.size, index: 1)
                    if scissored {
                        for (row, count) in counts.enumerated() {
                            enc.setScissorRect(MTLScissorRect(x: 2, y: row + 1, width: 2 * count, height: 1))
                            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                        }
                    } else {
                        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    }
                    enc.endEncoding()
                }
                let output = try target.read(gpu)
                run[scissored ? "scissored" : "unscissored"] = [
                    "preload_le_hex": preload.map { String(format: "%02x", $0) }.joined(),
                    "output_le_hex": output.map { String(format: "%02x", $0) }.joined()
                ]
            }
            runs.append(run)
        }
    }
    return [
        "format": "r16Float", "linear_buffer_backed": target.texture.buffer != nil,
        "sample_count": target.texture.sampleCount, "load": "load", "store": "store", "write_mask": "all",
        "rgb": ["zero", "oneMinusSourceColor", "add"], "alpha": ["zero", "zero", "add"],
        "size": [width, height], "origin": [2, 1], "row_pair_counts": counts, "alpha_columns": [0, 1],
        "source_green_blue": [0.25, 0.75], "case_fields": ["src", "dst", "rounded", "wide"], "cases": cases,
        "texture_pitch": target.texture.bufferBytesPerRow, "readback_pitch": target.pitch,
        "readback_offset": target.offset, "readback_suffix_bytes": target.offset, "padding_byte": 0xa5,
        "runs": runs
    ]
}

func observeB(_ gpu: GPU, source: String) throws -> Record {
    let size = 32, x0 = 8, y0 = 8, w = 7, h = 9
    let sentinel: UInt32 = 65535
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Uint, width: size, height: size, mipmapped: false)
    d.usage = .renderTarget
    d.storageMode = .shared
    let texture = try require(gpu.device.makeTexture(descriptor: d), "no integer target")
    let (library, settings) = try gpu.compile(source, fast: false)
    let pipeline = try gpu.pipeline(library, vertex: "strip_vertex", fragment: "strip_words", format: .rgba32Uint)
    let ramp = try gpu.buffer((0..<8192).map { UInt8(truncatingIfNeeded: $0) })

    let corners = [(0, 0), (w, 0), (0, h), (w, h)].map { (x, y) in
        SIMD4<Float>(2 * Float(x0 + x) / Float(size) - 1, 1 - 2 * Float(y0 + y) / Float(size),
                     4918, Float(x + w * y) - 3.5)
    }
    var strips = [Record]()
    for (diagonal, order) in [("tr_bl", [0, 1, 2, 3]), ("tl_br", [1, 0, 3, 2])] {
        let vertices = try gpu.buffer(order.map { corners[$0] })
        try gpu.submit { cb in
            let p = renderPass(texture, load: .clear)
            let s = Double(sentinel)
            p.colorAttachments[0].clearColor = MTLClearColorMake(s, s, s, s)
            let enc = try require(cb.makeRenderCommandEncoder(descriptor: p), "no strip encoder")
            enc.setRenderPipelineState(pipeline)
            enc.setCullMode(.none)
            enc.setVertexBuffer(vertices, offset: 0, index: 0)
            enc.setFragmentBuffer(ramp, offset: 0, index: 0)
            var length = UInt32(ramp.length)
            enc.setFragmentBytes(&length, length: MemoryLayout<UInt32>.size, index: 1)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()
        }
        var pixels = [SIMD4<UInt32>](repeating: .zero, count: size * size)
        pixels.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: size * MemoryLayout<SIMD4<UInt32>>.stride,
                             from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
        }
        let rows = (0..<size).map { y in
            pixels[(y * size)..<((y + 1) * size)].map { [$0.x, $0.y, $0.z, $0.w] }
        }
        strips.append(["diagonal": diagonal, "order": order, "pixels_rgba32uint": rows])
    }
    return [
        "format": "rgba32Uint", "compile": settings, "sample_count": texture.sampleCount,
        "size": [size, size], "rect_xywh": [x0, y0, w, h], "sentinel": sentinel, "ramp_length": ramp.length,
        "vertex_fields": ["clip_x", "clip_y", "c", "v"], "clip_w": 1,
        "corners_tl_tr_bl_br": corners.map { [$0.x, $0.y, $0.z, $0.w] }, "strips": strips
    ]
}

do {
    let args = CommandLine.arguments
    guard args.count == 4 else { throw Failure("expected shader, table and result paths") }
    let gpu = try GPU()
    let source = try String(contentsOfFile: args[1], encoding: .utf8)
    var result: Record = ["device": gpu.device.name, "registry_id": String(format: "0x%016llx", gpu.device.registryID)]
    var errors = [String]()
    func observe(_ key: String, _ body: () throws -> Record) {
        do { result[key] = try body() }
        catch {
            result[key] = ["error": String(describing: error)]
            errors.append("\(key): \(error)")
        }
    }
    observe("case_a") {
        let data = try Data(contentsOf: URL(fileURLWithPath: args[2]))
        return try observeA(gpu, source: source, cases: JSONDecoder().decode([[UInt16]].self, from: data))
    }
    observe("case_b") { try observeB(gpu, source: source) }
    let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    try data.write(to: URL(fileURLWithPath: args[3]), options: .atomic)
    if !errors.isEmpty { throw Failure(errors.joined(separator: "\n")) }
    print("OK")
} catch {
    fputs("ERROR: \(error)\n", stderr)
    exit(1)
}
