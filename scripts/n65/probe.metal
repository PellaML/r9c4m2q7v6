#include <metal_stdlib>
using namespace metal;

struct Position {
    float4 position [[position]];
};

vertex Position triangle(uint id [[vertex_id]]) {
    return {float4(id == 1 ? 3.0f : -1.0f, id == 2 ? 3.0f : -1.0f, 0.0f, 1.0f)};
}

fragment half4 source_red(Position in [[stage_in]], const device ushort *words [[buffer(0)]],
                          constant uint &width [[buffer(1)]]) {
    uint2 pixel = uint2(in.position.xy);
    half red = as_type<half>(words[pixel.y * width + pixel.x]);
    return half4(red, 0.25h, 0.75h, half(pixel.x & 1u));
}

struct Affine {
    float4 position [[position]];
    float c [[center_no_perspective]];
    float v [[center_no_perspective]];
};

vertex Affine strip_vertex(uint id [[vertex_id]], const device float4 *vertices [[buffer(0)]]) {
    float4 a = vertices[id];
    return {float4(a.xy, 0.0f, 1.0f), a.z, a.w};
}

fragment uint4 strip_words(Affine in [[stage_in]], const device uchar *ramp [[buffer(0)]],
                           constant uint &length [[buffer(1)]]) {
    int c = int(in.c);
    int v = int(floor(in.v));
    int index = c + v;
    uint byte_val = (index >= 0 && uint(index) < length) ? uint(ramp[index]) : 0xffffffffu;
    return uint4(as_type<uint>(in.c), uint(c), uint(v), byte_val);
}
