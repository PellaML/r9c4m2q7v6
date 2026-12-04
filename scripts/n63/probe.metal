#include <metal_stdlib>
using namespace metal;

struct VOut { float4 position [[position]]; };

vertex VOut tri(uint vid [[vertex_id]]) {
    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);
    VOut o; o.position = float4(p, 0.0, 1.0); return o;
}

struct SampleReq {
    float2 uv;
    float lod;
    uint mode; // 0 = direct uv, 1 = dynamic zero * rsqrt(zero) + uv
};

fragment half4 observe_sample(
    VOut in [[stage_in]],
    texture2d<half> tex [[texture(0)]],
    sampler s_edge_lin [[sampler(0)]],
    sampler s_edge_near [[sampler(1)]],
    sampler s_zero_lin [[sampler(2)]],
    const device SampleReq *reqs [[buffer(0)]],
    const device float *zeros [[buffer(1)]],
    device ushort4 *out [[buffer(2)]],
    constant uint &count [[buffer(3)]]
) {
    uint i = uint(in.position.y) * 64u + uint(in.position.x);
    if (i < count) {
        SampleReq r = reqs[i];
        float2 uv = r.uv;
        if (r.mode == 1u) {
            float z = zeros[0];
            float inv = rsqrt(z * z);
            uv = float2(z * inv, z * inv);
        }
        constexpr sampler cs_edge_lin(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
        half4 a = tex.sample(s_edge_lin, uv, level(r.lod));
        half4 b = tex.sample(cs_edge_lin, uv, level(r.lod));
        half4 c = tex.sample(s_edge_near, uv, level(r.lod));
        half4 d = tex.sample(s_zero_lin, uv, level(r.lod));
        out[i * 4u + 0u] = as_type<ushort4>(a);
        out[i * 4u + 1u] = as_type<ushort4>(b);
        out[i * 4u + 2u] = as_type<ushort4>(c);
        out[i * 4u + 3u] = as_type<ushort4>(d);
    }
    return half4(0.0h);
}

fragment half4 observe_half_ops(
    VOut in [[stage_in]],
    const device ushort *in_bits [[buffer(0)]],
    device ushort *out_abs [[buffer(1)]],
    device uint *out_bool [[buffer(2)]],
    constant uint &count [[buffer(3)]]
) {
    uint i = uint(in.position.x);
    if (uint(in.position.y) == 0u && i < count) {
        half h = as_type<half>(in_bits[i]);
        half3 v = half3(h, -h, abs(h));
        half3 av = abs(v);
        out_abs[i * 3u + 0u] = as_type<ushort>(av.x);
        out_abs[i * 3u + 1u] = as_type<ushort>(av.y);
        out_abs[i * 3u + 2u] = as_type<ushort>(av.z);
        bool b1 = bool(h);
        bool b2 = (h != 0.0h);
        out_bool[i] = (b1 ? 1u : 0u) | (b2 ? 2u : 0u);
    }
    return half4(0.0h);
}

fragment uint2 observe_rg16u_export(
    VOut in [[stage_in]],
    const device uint2 *vals [[buffer(0)]],
    constant uint &count [[buffer(1)]]
) {
    uint i = uint(in.position.x);
    if (uint(in.position.y) == 0u && i < count) {
        return vals[i];
    }
    return uint2(0u, 0u);
}

fragment half4 observe_oob_reads(
    VOut in [[stage_in]],
    texture2d<ushort, access::read> utex [[texture(0)]],
    texture2d<half, access::read> htex [[texture(1)]],
    const device uint2 *coords [[buffer(0)]],
    device ushort4 *uout [[buffer(1)]],
    device ushort4 *hout [[buffer(2)]],
    constant uint &count [[buffer(3)]]
) {
    uint i = uint(in.position.x);
    if (uint(in.position.y) == 0u && i < count) {
        uint2 c = coords[i];
        ushort4 uv = utex.read(c, 0);
        half4 hv = htex.read(c, 0);
        uout[i] = uv;
        hout[i] = as_type<ushort4>(hv);
    }
    return half4(0.0h);
}
