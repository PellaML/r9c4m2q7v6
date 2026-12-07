#include <metal_stdlib>
using namespace metal;

struct Vertex {
    float4 clip;
    uint4 words;
};

struct Perspective {
    float4 position [[position]];
    float4 value [[center_perspective]];
};

struct NoPerspective {
    float4 position [[position]];
    float4 value [[center_no_perspective]];
};

vertex Perspective center_perspective_vertex(uint id [[vertex_id]],
                                             const device Vertex *vertices [[buffer(0)]]) {
    return {vertices[id].clip, as_type<float4>(vertices[id].words)};
}

fragment uint4 center_perspective_words(Perspective in [[stage_in]]) {
    return as_type<uint4>(in.value);
}

vertex NoPerspective center_no_perspective_vertex(uint id [[vertex_id]],
                                                  const device Vertex *vertices [[buffer(0)]]) {
    return {vertices[id].clip, as_type<float4>(vertices[id].words)};
}

fragment uint4 center_no_perspective_words(NoPerspective in [[stage_in]]) {
    return as_type<uint4>(in.value);
}
