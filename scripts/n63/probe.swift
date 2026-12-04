import Foundation
import Metal

struct Failure: Error { let message: String }
func need(_ c: Bool, _ m: String) throws { if !c { throw Failure(message: m) } }

struct SampleReq {
    var ux: Float
    var uy: Float
    var lod: Float
    var mode: UInt32
}

func runMode(_ device: MTLDevice, _ queue: MTLCommandQueue, _ source: String, _ fastMath: Bool) throws -> [String: Any] {
    let opts = MTLCompileOptions()
    if #available(macOS 15.0, *) {
        opts.mathMode = fastMath ? .fast : .safe
    } else {
        opts.fastMathEnabled = fastMath
    }
    let lib = try device.makeLibrary(source: source, options: opts)

    // 1. 4-mip 8x8 -> 1x1 RGBA16Float texture with unique exact half values per (mip, x, y)
    let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 8, height: 8, mipmapped: true)
    td.mipmapLevelCount = 4
    td.usage = [.shaderRead, .renderTarget]
    guard let tex = device.makeTexture(descriptor: td) else { throw Failure(message: "tex") }
    for mip in 0..<4 {
        let w = max(1, 8 >> mip), h = max(1, 8 >> mip)
        var data: [UInt16] = []
        for y in 0..<h {
            for x in 0..<w {
                let r = Float16(Float(mip * 100 + x * 10 + y + 1)).bitPattern
                let g = Float16(Float(x + 1)).bitPattern
                let b = Float16(Float(y + 1)).bitPattern
                let a = Float16(Float(0.5 + 0.125 * Float(mip))).bitPattern
                data += [r, g, b, a]
            }
        }
        data.withUnsafeBytes { ptr in
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: mip, withBytes: ptr.baseAddress!, bytesPerRow: w * 8)
        }
    }

    func makeSamp(_ addr: MTLSamplerAddressMode, _ lin: Bool) throws -> MTLSamplerState {
        let sd = MTLSamplerDescriptor()
        sd.normalizedCoordinates = true
        sd.sAddressMode = addr; sd.tAddressMode = addr; sd.rAddressMode = addr
        sd.minFilter = lin ? .linear : .nearest
        sd.magFilter = lin ? .linear : .nearest
        sd.mipFilter = lin ? .linear : .nearest
        guard let ss = device.makeSamplerState(descriptor: sd) else { throw Failure(message: "sampler") }
        return ss
    }
    let sEdgeLin = try makeSamp(.clampToEdge, true)
    let sEdgeNear = try makeSamp(.clampToEdge, false)
    let sZeroLin = try makeSamp(.clampToZero, true)

    let qnanPos = Float(bitPattern: 0x7fc00000)
    let qnanNeg = Float(bitPattern: 0xffc00000)
    let coords: [(String, Float, Float)] = [
        ("0_0", 0.0, 0.0),
        ("1_1", 1.0, 1.0),
        ("qnan_qnan", qnanPos, qnanPos),
        ("nqnan_nqnan", qnanNeg, qnanNeg),
        ("qnan_half", qnanPos, 0.5),
        ("half_qnan", 0.5, qnanPos),
        ("pinf_ninf", Float.infinity, -Float.infinity),
    ]
    let lods: [Float] = [0.0, 0.84765625, 4.296875]
    var reqs: [SampleReq] = []
    var labels: [String] = []
    for (cname, u, v) in coords {
        for lod in lods {
            reqs.append(SampleReq(ux: u, uy: v, lod: lod, mode: 0))
            labels.append("\(cname)@lod=\(lod)")
        }
    }
    for lod in lods {
        reqs.append(SampleReq(ux: 0.5, uy: 0.5, lod: lod, mode: 1))
        labels.append("dyn_zero_rsqrt@lod=\(lod)")
    }

    let dummyTargetDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 64, height: 4, mipmapped: false)
    dummyTargetDesc.usage = [.renderTarget]
    let dummyTarget = device.makeTexture(descriptor: dummyTargetDesc)!

    let reqBuf = device.makeBuffer(bytes: reqs, length: reqs.count * MemoryLayout<SampleReq>.stride)!
    var zeroVal: Float = 0.0
    let zeroBuf = device.makeBuffer(bytes: &zeroVal, length: 4)!
    let outSampleBuf = device.makeBuffer(length: reqs.count * 4 * 8)!
    var reqCount = UInt32(reqs.count)

    let pdSample = MTLRenderPipelineDescriptor()
    pdSample.vertexFunction = lib.makeFunction(name: "tri")
    pdSample.fragmentFunction = lib.makeFunction(name: "observe_sample")
    pdSample.colorAttachments[0].pixelFormat = .rgba16Float
    let psoSample = try device.makeRenderPipelineState(descriptor: pdSample)

    // 2. Half ops
    let halfInputs: [UInt16] = [0x0000, 0x8000, 0x0001, 0x8001, 0x03ff, 0x0400, 0x3c00, 0xbc00, 0x7c00, 0xfc00, 0x7e00, 0xfe00]
    let halfInBuf = device.makeBuffer(bytes: halfInputs, length: halfInputs.count * 2)!
    let halfAbsBuf = device.makeBuffer(length: halfInputs.count * 3 * 2)!
    let halfBoolBuf = device.makeBuffer(length: halfInputs.count * 4)!
    var halfCount = UInt32(halfInputs.count)

    let pdHalf = MTLRenderPipelineDescriptor()
    pdHalf.vertexFunction = lib.makeFunction(name: "tri")
    pdHalf.fragmentFunction = lib.makeFunction(name: "observe_half_ops")
    pdHalf.colorAttachments[0].pixelFormat = .rgba16Float
    let psoHalf = try device.makeRenderPipelineState(descriptor: pdHalf)

    // 3. RG16Uint export & clear
    let rg16Vals: [SIMD2<UInt32>] = [
        SIMD2(0, 0), SIMD2(1, 2), SIMD2(651, 1072), SIMD2(32767, 65535),
        SIMD2(65536, 70000), SIMD2(0x12345678, 0x80000005), SIMD2(0xffffffff, 0xffff0001)
    ]
    let rg16InBuf = device.makeBuffer(bytes: rg16Vals, length: rg16Vals.count * MemoryLayout<SIMD2<UInt32>>.stride)!
    var rg16Count = UInt32(rg16Vals.count)
    let rg16Desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg16Uint, width: 16, height: 2, mipmapped: false)
    rg16Desc.usage = [.renderTarget, .shaderRead]
    rg16Desc.storageMode = .shared
    let rg16Tex = device.makeTexture(descriptor: rg16Desc)!

    let pdRg16 = MTLRenderPipelineDescriptor()
    pdRg16.vertexFunction = lib.makeFunction(name: "tri")
    pdRg16.fragmentFunction = lib.makeFunction(name: "observe_rg16u_export")
    pdRg16.colorAttachments[0].pixelFormat = .rg16Uint
    let psoRg16 = try device.makeRenderPipelineState(descriptor: pdRg16)

    // 4. OOB reads on rg16Uint and rgba16Float
    let oobCoords: [SIMD2<UInt32>] = [
        SIMD2(0, 0), SIMD2(1, 0), SIMD2(16, 0), SIMD2(0, 2), SIMD2(100, 100), SIMD2(0xffffffff, 0xffffffff), SIMD2(0xfffffffc, 0)
    ]
    let oobCoordBuf = device.makeBuffer(bytes: oobCoords, length: oobCoords.count * MemoryLayout<SIMD2<UInt32>>.stride)!
    let oobUOutBuf = device.makeBuffer(length: oobCoords.count * 8)!
    let oobHOutBuf = device.makeBuffer(length: oobCoords.count * 8)!
    var oobCount = UInt32(oobCoords.count)

    let pdOob = MTLRenderPipelineDescriptor()
    pdOob.vertexFunction = lib.makeFunction(name: "tri")
    pdOob.fragmentFunction = lib.makeFunction(name: "observe_oob_reads")
    pdOob.colorAttachments[0].pixelFormat = .rgba16Float
    let psoOob = try device.makeRenderPipelineState(descriptor: pdOob)

    let cb = queue.makeCommandBuffer()!

    // Pass 1: sample
    let rp1 = MTLRenderPassDescriptor()
    rp1.colorAttachments[0].texture = dummyTarget
    rp1.colorAttachments[0].loadAction = .clear
    rp1.colorAttachments[0].storeAction = .store
    let enc1 = cb.makeRenderCommandEncoder(descriptor: rp1)!
    enc1.setRenderPipelineState(psoSample)
    enc1.setFragmentTexture(tex, index: 0)
    enc1.setFragmentSamplerState(sEdgeLin, index: 0)
    enc1.setFragmentSamplerState(sEdgeNear, index: 1)
    enc1.setFragmentSamplerState(sZeroLin, index: 2)
    enc1.setFragmentBuffer(reqBuf, offset: 0, index: 0)
    enc1.setFragmentBuffer(zeroBuf, offset: 0, index: 1)
    enc1.setFragmentBuffer(outSampleBuf, offset: 0, index: 2)
    enc1.setFragmentBytes(&reqCount, length: 4, index: 3)
    enc1.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc1.endEncoding()

    // Pass 2: half ops
    let enc2 = cb.makeRenderCommandEncoder(descriptor: rp1)!
    enc2.setRenderPipelineState(psoHalf)
    enc2.setFragmentBuffer(halfInBuf, offset: 0, index: 0)
    enc2.setFragmentBuffer(halfAbsBuf, offset: 0, index: 1)
    enc2.setFragmentBuffer(halfBoolBuf, offset: 0, index: 2)
    enc2.setFragmentBytes(&halfCount, length: 4, index: 3)
    enc2.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc2.endEncoding()

    // Pass 3: RG16Uint clear (-5, 70000) on row 1, fragment export on row 0
    let rp3 = MTLRenderPassDescriptor()
    rp3.colorAttachments[0].texture = rg16Tex
    rp3.colorAttachments[0].loadAction = .clear
    rp3.colorAttachments[0].clearColor = MTLClearColorMake(-5.0, 70000.0, 0.0, 0.0)
    rp3.colorAttachments[0].storeAction = .store
    let enc3 = cb.makeRenderCommandEncoder(descriptor: rp3)!
    enc3.setRenderPipelineState(psoRg16)
    enc3.setScissorRect(MTLScissorRect(x: 0, y: 0, width: rg16Vals.count, height: 1))
    enc3.setFragmentBuffer(rg16InBuf, offset: 0, index: 0)
    enc3.setFragmentBytes(&rg16Count, length: 4, index: 1)
    enc3.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc3.endEncoding()

    // Pass 4: OOB reads
    let enc4 = cb.makeRenderCommandEncoder(descriptor: rp1)!
    enc4.setRenderPipelineState(psoOob)
    enc4.setFragmentTexture(rg16Tex, index: 0)
    enc4.setFragmentTexture(tex, index: 1)
    enc4.setFragmentBuffer(oobCoordBuf, offset: 0, index: 0)
    enc4.setFragmentBuffer(oobUOutBuf, offset: 0, index: 1)
    enc4.setFragmentBuffer(oobHOutBuf, offset: 0, index: 2)
    enc4.setFragmentBytes(&oobCount, length: 4, index: 3)
    enc4.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc4.endEncoding()

    cb.commit()
    cb.waitUntilCompleted()
    try need(cb.status == .completed, "cb failed: \(String(describing: cb.error))")

    // Readback
    let sPtr = outSampleBuf.contents().bindMemory(to: UInt16.self, capacity: reqs.count * 16)
    var sampleRows: [[String: Any]] = []
    for i in 0..<reqs.count {
        func hex4(_ base: Int) -> [String] {
            (0..<4).map { String(format: "0x%04x", sPtr[base + $0]) }
        }
        sampleRows.append([
            "label": labels[i],
            "edge_lin": hex4(i * 16 + 0),
            "constexpr_edge_lin": hex4(i * 16 + 4),
            "edge_near": hex4(i * 16 + 8),
            "zero_lin": hex4(i * 16 + 12),
        ])
    }

    let absPtr = halfAbsBuf.contents().bindMemory(to: UInt16.self, capacity: halfInputs.count * 3)
    let boolPtr = halfBoolBuf.contents().bindMemory(to: UInt32.self, capacity: halfInputs.count)
    var halfRows: [[String: Any]] = []
    for i in 0..<halfInputs.count {
        halfRows.append([
            "in": String(format: "0x%04x", halfInputs[i]),
            "abs_pos_neg_abs": (0..<3).map { String(format: "0x%04x", absPtr[i * 3 + $0]) },
            "bool_mask": boolPtr[i],
        ])
    }

    var rg16Read = [UInt16](repeating: 0, count: 16 * 2 * 2)
    rg16Read.withUnsafeMutableBytes { ptr in
        rg16Tex.getBytes(ptr.baseAddress!, bytesPerRow: 16 * 4, from: MTLRegionMake2D(0, 0, 16, 2), mipmapLevel: 0)
    }
    var rg16ExportRows: [[String: Any]] = []
    for i in 0..<rg16Vals.count {
        rg16ExportRows.append([
            "in": [rg16Vals[i].x, rg16Vals[i].y],
            "out": [rg16Read[i * 2], rg16Read[i * 2 + 1]],
        ])
    }
    let rg16ClearOut = [rg16Read[16 * 2], rg16Read[16 * 2 + 1]]

    let uobPtr = oobUOutBuf.contents().bindMemory(to: UInt16.self, capacity: oobCoords.count * 4)
    let hobPtr = oobHOutBuf.contents().bindMemory(to: UInt16.self, capacity: oobCoords.count * 4)
    var oobRows: [[String: Any]] = []
    for i in 0..<oobCoords.count {
        oobRows.append([
            "coord": [oobCoords[i].x, oobCoords[i].y],
            "rg16u_read": (0..<4).map { uobPtr[i * 4 + $0] },
            "rgba16f_read": (0..<4).map { String(format: "0x%04x", hobPtr[i * 4 + $0]) },
        ])
    }

    return [
        "fast_math": fastMath,
        "samples": sampleRows,
        "half_ops": halfRows,
        "rg16u_exports": rg16ExportRows,
        "rg16u_clear_neg5_70000": rg16ClearOut,
        "oob_reads": oobRows,
    ]
}

do {
    let outDir = URL(fileURLWithPath: CommandLine.arguments[2])
    let source = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
    guard let device = MTLCreateSystemDefaultDevice() else { throw Failure(message: "no Metal device") }
    guard let queue = device.makeCommandQueue() else { throw Failure(message: "no queue") }
    let fast = try runMode(device, queue, source, true)
    let safe = try runMode(device, queue, source, false)
    let result: [String: Any] = [
        "device": device.name,
        "fast": fast,
        "safe": safe,
    ]
    let jsonData = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
    try jsonData.write(to: outDir.appendingPathComponent("summary.json"))
    print("OK device=\(device.name)")
} catch {
    fputs("ERROR: \(error)\n", stderr)
    exit(1)
}
