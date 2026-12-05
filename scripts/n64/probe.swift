import Foundation
import Metal

typealias Words = SIMD4<UInt16>
typealias Record = [String: Any]

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require<T>(_ value: T?, _ message: String) throws -> T {
    guard let value = value else { throw Failure(message) }
    return value
}

func hex(_ pixel: Words) -> [String] {
    (0..<4).map { String(format: "0x%04x", UInt32(pixel[$0])) }
}

struct GPU {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary

    init(source: String) throws {
        let device = try require(MTLCreateSystemDefaultDevice(), "no Metal device")
        self.device = device
        queue = try require(device.makeCommandQueue(), "no Metal queue")
        let options = MTLCompileOptions()
        options.mathMode = .safe
        library = try device.makeLibrary(source: source, options: options)
    }

    func pipeline(_ fragment: String, _ configure: (MTLRenderPipelineDescriptor) -> Void = { _ in }) throws -> MTLRenderPipelineState {
        let p = MTLRenderPipelineDescriptor()
        p.vertexFunction = try require(library.makeFunction(name: "triangle"), "missing triangle")
        p.fragmentFunction = try require(library.makeFunction(name: fragment), "missing \(fragment)")
        p.colorAttachments[0].pixelFormat = .rgba16Float
        configure(p)
        return try device.makeRenderPipelineState(descriptor: p)
    }

    func target(_ width: Int, _ height: Int, storage: MTLStorageMode = .shared) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        d.storageMode = storage
        d.usage = .renderTarget
        return try require(device.makeTexture(descriptor: d), "could not allocate render target in mode \(storage.rawValue)")
    }

    func submit(_ encode: (MTLCommandBuffer) throws -> Void) throws {
        let cb = try require(queue.makeCommandBuffer(), "no command buffer")
        try encode(cb)
        cb.commit()
        cb.waitUntilCompleted()
        guard cb.status == .completed else { throw Failure("GPU completion: \(String(describing: cb.error))") }
    }
}

func pass(_ texture: MTLTexture, load: MTLLoadAction) -> MTLRenderPassDescriptor {
    let p = MTLRenderPassDescriptor()
    p.colorAttachments[0].texture = texture
    p.colorAttachments[0].loadAction = load
    p.colorAttachments[0].storeAction = .store
    return p
}

func draw(_ encoder: MTLRenderCommandEncoder) {
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
}

func upload(_ pixels: [Words], to texture: MTLTexture) {
    precondition(pixels.count == texture.width * texture.height)
    pixels.withUnsafeBytes {
        texture.replace(region: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0,
                        withBytes: $0.baseAddress!, bytesPerRow: texture.width * MemoryLayout<Words>.stride)
    }
}

func readback(_ texture: MTLTexture) -> [Words] {
    var pixels = [Words](repeating: .zero, count: texture.width * texture.height)
    pixels.withUnsafeMutableBytes {
        texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * MemoryLayout<Words>.stride,
                         from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
    }
    return pixels
}

func modeName(_ mode: MTLStorageMode) -> String {
    switch mode {
    case .shared: return "shared"
    case .managed: return "managed"
    case .private: return "private"
    case .memoryless: return "memoryless"
    @unknown default: return "unknown-\(mode.rawValue)"
    }
}

func observeLinear(_ gpu: GPU) throws -> Record {
    let formats: [(String, MTLPixelFormat)] = [
        ("bgra8Unorm", .bgra8Unorm), ("rgba8Unorm", .rgba8Unorm), ("r8Unorm", .r8Unorm),
        ("a8Unorm", .a8Unorm), ("rg16Uint", .rg16Uint), ("rgba16Float", .rgba16Float)
    ]
    var alignments: [String: Int] = [:]
    for (name, format) in formats {
        alignments[name] = gpu.device.minimumLinearTextureAlignment(for: format)
    }

    let width = 192, height = 192, offset = 32, pitch = 768
    let prefix: [UInt8] = [0xde, 0xad, 0xbe, 0xef]
    var result: Record = [
        "minimum_alignment_bytes": alignments, "width": width, "height": height,
        "byte_offset": offset, "bytes_per_row": pitch, "prefix_repeating_bgra8": prefix,
        "sampling": "unnormalized texel centers, clampToEdge, level 0"
    ]
    let alignment = alignments["bgra8Unorm"]!
    guard alignment > 0, offset % alignment == 0, pitch % alignment == 0 else {
        result["status"] = "unsupported_alignment"
        result["storage_runs"] = [Record]()
        return result
    }

    let points: [SIMD2<UInt32>] = [.init(0, 0), .init(1, 0), .init(191, 0), .init(0, 1), .init(191, 191)]
    let markers: [[UInt8]] = [
        [0x00, 0x55, 0xff, 0xaa], [0xff, 0x00, 0x55, 0xff], [0x55, 0xff, 0xaa, 0x00],
        [0xaa, 0x55, 0x00, 0xff], [0xff, 0xaa, 0x00, 0x55]
    ]
    let background: [UInt8] = [0x11, 0x22, 0x44, 0x88]
    let tail: [UInt8] = [0xed, 0xcb, 0xa9, 0x87]
    let imageEnd = offset + pitch * height
    var data = [UInt8](repeating: 0, count: imageEnd + 32)
    for i in data.indices {
        data[i] = i < offset ? prefix[i % 4] : (i < imageEnd ? background[i % 4] : tail[i % 4])
    }
    func byteIndex(_ point: SIMD2<UInt32>) -> Int {
        offset + Int(point.y) * pitch + Int(point.x) * 4
    }
    for (point, marker) in zip(points, markers) {
        let start = byteIndex(point)
        data.replaceSubrange(start..<(start + 4), with: marker)
    }

    func makeView(_ options: MTLResourceOptions) throws -> (MTLBuffer, MTLTexture) {
        let buffer = try require(gpu.device.makeBuffer(length: data.count, options: options), "buffer allocation returned nil")
        data.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        if buffer.storageMode == .managed {
            buffer.didModifyRange(0..<data.count)
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.storageMode = buffer.storageMode
        d.usage = .shaderRead
        let texture = try require(buffer.makeTexture(descriptor: d, offset: offset, bytesPerRow: pitch), "linear texture creation returned nil")
        return (buffer, texture)
    }

    func sampler(_ filter: MTLSamplerMinMagFilter) throws -> MTLSamplerState {
        let d = MTLSamplerDescriptor()
        d.normalizedCoordinates = false
        d.sAddressMode = .clampToEdge
        d.tAddressMode = .clampToEdge
        d.rAddressMode = .clampToEdge
        d.minFilter = filter
        d.magFilter = filter
        d.mipFilter = .notMipmapped
        return try require(gpu.device.makeSamplerState(descriptor: d), "sampler creation failed")
    }
    let nearest = try sampler(.nearest), linear = try sampler(.linear)
    let pipeline = try gpu.pipeline("sample_centers")
    let output = try gpu.target(points.count, 2)

    func rgba(at start: Int) -> [UInt8] {
        [data[start + 2], data[start + 1], data[start], data[start + 3]]
    }
    func decodes(_ words: Words, to bytes: [UInt8]) -> Bool {
        (0..<4).allSatisfy { (Float(Float16(bitPattern: words[$0])) * 255).rounded() == Float(bytes[$0]) }
    }

    let modes: [(String, MTLResourceOptions)] = [("shared", .storageModeShared), ("managed", .storageModeManaged)]
    var runs: [Record] = []
    for (requested, options) in modes {
        let view: (MTLBuffer, MTLTexture)
        var fallback: String?
        do {
            view = try makeView(options)
        } catch {
            guard requested == "managed" else { throw error }
            fallback = String(describing: error)
            view = try makeView(.storageModeShared)
        }
        let (buffer, texture) = view
        if requested == "managed", buffer.storageMode == .shared, fallback == nil {
            fallback = "managed request returned shared storage"
        }

        try gpu.submit { cb in
            let enc = try require(cb.makeRenderCommandEncoder(descriptor: pass(output, load: .dontCare)), "no sampling encoder")
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentTexture(texture, index: 0)
            enc.setFragmentSamplerState(nearest, index: 0)
            enc.setFragmentSamplerState(linear, index: 1)
            points.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
            draw(enc)
            enc.endEncoding()
        }
        let observed = readback(output)
        var rows: [Record] = []
        var swizzled = true, shiftsExcluded = true, exact = true
        for (i, point) in points.enumerated() {
            let start = byteIndex(point)
            let intended = rgba(at: start)
            let minusEight = rgba(at: start - 32), plusEight = rgba(at: start + 32)
            let ref = intended.map { Float16(Float($0) / 255).bitPattern }
            let nearestWords = observed[i], linearWords = observed[i + points.count]
            for words in [nearestWords, linearWords] {
                swizzled = swizzled && decodes(words, to: intended) && !decodes(words, to: markers[i])
                shiftsExcluded = shiftsExcluded && !decodes(words, to: minusEight) && !decodes(words, to: plusEight)
                exact = exact && (0..<4).allSatisfy { words[$0] == ref[$0] }
            }
            rows.append([
                "xy": [point.x, point.y], "input_bgra8": markers[i], "expected_rgba8": intended,
                "offset_0_rgba8": minusEight, "offset_64_rgba8": plusEight,
                "reference_f16": hex(Words(ref[0], ref[1], ref[2], ref[3])),
                "nearest": hex(nearestWords), "linear": hex(linearWords)
            ])
        }
        var run: Record = [
            "requested": requested, "buffer_mode": modeName(buffer.storageMode), "texture_mode": modeName(texture.storageMode),
            "reported_byte_offset": texture.bufferOffset, "reported_bytes_per_row": texture.bufferBytesPerRow,
            "matches_swizzled_rgba8": swizzled, "excludes_both_eight_texel_shifts": shiftsExcluded,
            "matches_reference_words": exact, "samples": rows
        ]
        if let reason = fallback { run["shared_fallback"] = reason }
        runs.append(run)
    }
    result["status"] = "sampled"
    result["storage_runs"] = runs
    return result
}

func blend(_ a: MTLRenderPipelineColorAttachmentDescriptor, source: MTLBlendFactor, destination: MTLBlendFactor) {
    a.isBlendingEnabled = true
    a.sourceRGBBlendFactor = source
    a.destinationRGBBlendFactor = destination
    a.rgbBlendOperation = .add
    a.sourceAlphaBlendFactor = source
    a.destinationAlphaBlendFactor = destination
    a.alphaBlendOperation = .add
}

func observeDestinationIn(_ gpu: GPU) throws -> Record {
    let destinations: [(String, Words)] = [
        ("unit", Words(0x3400, 0x3800, 0x3a00, 0x3c00)),
        ("range", Words(0xb800, 0x4100, 0x0000, 0x3800)),
        ("zeros", Words(0x0000, 0x8000, 0x0000, 0x8000)),
        ("special_a_pos_inf", Words(0x7c00, 0xfc00, 0x7e00, 0x7c00)),
        ("special_a_neg_inf", Words(0x7e00, 0x7c00, 0xfc00, 0xfc00)),
        ("special_a_nan", Words(0xfc00, 0x7e00, 0x7c00, 0x7e00))
    ]
    let sources: [(String, Words)] = [
        ("finite", Words(0x3000, 0x3400, 0x3800, 0)), ("special", Words(0x7c00, 0xfc00, 0x7e00, 0))
    ]
    let alphas: [UInt16] = [0xb800, 0x0000, 0x8000, 0x3800, 0x3c00, 0x4000, 0x7c00, 0xfc00, 0x7e00]
    var dst: [Words] = [], src: [Words] = []
    for (_, d) in destinations {
        for (_, rgb) in sources {
            for alpha in alphas {
                dst.append(d)
                src.append(Words(rgb.x, rgb.y, rgb.z, alpha))
            }
        }
    }

    let width = alphas.count, height = destinations.count * sources.count
    let blended = try gpu.target(width, height), control = try gpu.target(width, height)
    upload(dst, to: blended)
    let dstVerified = readback(blended) == dst
    let sourceBuffer = try src.withUnsafeBytes { ptr in
        try require(gpu.device.makeBuffer(bytes: ptr.baseAddress!, length: ptr.count, options: .storageModeShared), "no source buffer")
    }
    let unblended = try gpu.pipeline("source_words")
    let destinationIn = try gpu.pipeline("source_words") {
        blend($0.colorAttachments[0], source: .zero, destination: .sourceAlpha)
    }
    let passes: [(MTLTexture, MTLLoadAction, MTLRenderPipelineState)] = [
        (control, .dontCare, unblended), (blended, .load, destinationIn)
    ]
    try gpu.submit { cb in
        for (texture, load, pipeline) in passes {
            let enc = try require(cb.makeRenderCommandEncoder(descriptor: pass(texture, load: load)), "no blend encoder")
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentBuffer(sourceBuffer, offset: 0, index: 0)
            var w = UInt32(width)
            enc.setFragmentBytes(&w, length: MemoryLayout<UInt32>.size, index: 1)
            draw(enc)
            enc.endEncoding()
        }
    }
    let srcControl = readback(control), output = readback(blended)
    var rows: [Record] = []
    for i in output.indices {
        let row = i / width
        rows.append([
            "dst_case": destinations[row / sources.count].0, "src_rgb_case": sources[row % sources.count].0,
            "dst": hex(dst[i]), "src": hex(src[i]), "src_unblended": hex(srcControl[i]), "out": hex(output[i])
        ])
    }
    return [
        "format": "rgba16Float", "rgb_factors": ["zero", "sourceAlpha"], "alpha_factors": ["zero", "sourceAlpha"],
        "operations": ["add", "add"], "dst_upload_exact": dstVerified, "src_unblended_exact": srcControl == src, "rows": rows
    ]
}

func observeFetch(_ gpu: GPU) throws -> Record {
    let width = 8, height = 6
    let rect = MTLScissorRect(x: 2, y: 1, width: 4, height: 3)
    let initial = Words(0x3000, 0x3400, 0x3600, 0x3800)
    var first = Words(0x3800, 0x3400, 0x3000, 0x3a00)
    var over = Words(0x3000, 0x0000, 0x3400, 0x3800)
    let expected = Words(0x3800, 0x3600, 0x3980, 0x3d80)
    let rt0 = try gpu.target(width, height), rt1 = try gpu.target(width, height, storage: .memoryless)
    guard rt1.storageMode == .memoryless else { throw Failure("RT1 storage mode mismatch") }
    upload([Words](repeating: initial, count: width * height), to: rt0)
    let p = pass(rt0, load: .load)
    p.colorAttachments[1].texture = rt1
    p.colorAttachments[1].loadAction = .dontCare
    p.colorAttachments[1].storeAction = .dontCare

    func writePipeline(sourceOver: Bool) throws -> MTLRenderPipelineState {
        try gpu.pipeline("write_pair") {
            $0.colorAttachments[0].writeMask = []
            $0.colorAttachments[1].pixelFormat = .rgba16Float
            $0.colorAttachments[1].writeMask = .all
            if sourceOver { blend($0.colorAttachments[1], source: .one, destination: .oneMinusSourceAlpha) }
        }
    }
    let write = try writePipeline(sourceOver: false), composite = try writePipeline(sourceOver: true)
    let fetch = try gpu.pipeline("fetch_pair") {
        $0.colorAttachments[0].writeMask = .all
        $0.colorAttachments[1].pixelFormat = .rgba16Float
        $0.colorAttachments[1].writeMask = []
    }
    try gpu.submit { cb in
        let enc = try require(cb.makeRenderCommandEncoder(descriptor: p), "no fetch encoder")
        enc.setScissorRect(rect)
        enc.setRenderPipelineState(write)
        enc.setFragmentBytes(&first, length: MemoryLayout<Words>.size, index: 0)
        draw(enc)
        enc.setRenderPipelineState(composite)
        enc.setFragmentBytes(&over, length: MemoryLayout<Words>.size, index: 0)
        draw(enc)
        enc.setRenderPipelineState(fetch)
        draw(enc)
        enc.endEncoding()
    }
    let pixels = readback(rt0)
    var rows: [[[String]]] = []
    var insideMatches = 0, outsideUntouched = 0
    for y in 0..<height {
        var row: [[String]] = []
        for x in 0..<width {
            let pixel = pixels[y * width + x]
            row.append(hex(pixel))
            if (rect.x..<(rect.x + rect.width)).contains(x) && (rect.y..<(rect.y + rect.height)).contains(y) {
                if pixel == expected { insideMatches += 1 }
            } else if pixel == initial {
                outsideUntouched += 1
            }
        }
        rows.append(row)
    }
    let inside = rect.width * rect.height
    return [
        "size": [width, height], "scissor_xywh": [rect.x, rect.y, rect.width, rect.height],
        "rt1_mode": modeName(rt1.storageMode), "rt0_initial": hex(initial),
        "rt1_write": hex(first), "rt1_premultiplied_source": hex(over), "fetch_expression": "d0 + d1",
        "expected_rt0_inside": hex(expected), "inside_pixels": inside, "inside_matching": insideMatches,
        "outside_pixels": pixels.count - inside, "outside_untouched": outsideUntouched, "rt0_rows": rows
    ]
}

do {
    let args = CommandLine.arguments
    guard args.count == 3 else { throw Failure("expected shader and result paths") }
    let gpu = try GPU(source: String(contentsOfFile: args[1], encoding: .utf8))
    let result: Record = [
        "device": gpu.device.name, "unified_memory": gpu.device.hasUnifiedMemory, "shader_math": "safe",
        "linear_texture": try observeLinear(gpu), "destination_in": try observeDestinationIn(gpu),
        "framebuffer_fetch": try observeFetch(gpu)
    ]
    let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: URL(fileURLWithPath: args[2]), options: .atomic)
    print("OK")
} catch {
    fputs("ERROR: \(error)\n", stderr)
    exit(1)
}
