#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
};

vertex VertexOut triangle(uint id [[vertex_id]]) {
    return {float4(id == 1 ? 3.0f : -1.0f, id == 2 ? 3.0f : -1.0f, 0.0f, 1.0f)};
}

fragment half4 sample_centers(VertexOut in [[stage_in]],
                              texture2d<half> image [[texture(0)]],
                              sampler nearest_edge [[sampler(0)]],
                              sampler linear_edge [[sampler(1)]],
                              constant uint2 *points [[buffer(0)]]) {
    float2 center = float2(points[uint(in.position.x)]) + 0.5f;
    if (in.position.y < 1.0f) {
        return image.sample(nearest_edge, center, level(0.0f));
    }
    return image.sample(linear_edge, center, level(0.0f));
}

fragment half4 source_words(VertexOut in [[stage_in]],
                            const device ushort4 *source [[buffer(0)]],
                            constant uint &width [[buffer(1)]]) {
    uint i = uint(in.position.y) * width + uint(in.position.x);
    return as_type<half4>(source[i]);
}

struct Pair {
    half4 first [[color(0)]];
    half4 second [[color(1)]];
};

fragment Pair write_pair(constant ushort4 &second [[buffer(0)]]) {
    return {half4(2.0h, 4.0h, 8.0h, 16.0h), as_type<half4>(second)};
}

fragment half4 fetch_pair(half4 d0 [[color(0)]], half4 d1 [[color(1)]]) {
    return d0 + d1;
}
