// No second RHI, texture upload, fixed-function blend or scissor is assumed.
// This pin supports structured-buffer upload and reflected named descriptors.
struct GlyphQuad {
    float4 rect;
    float4 atlas;
    float4 clip;
    float4 foreground;
    float4 background;
    float4 viewport;
};
StructuredBuffer<GlyphQuad> gQuads;
StructuredBuffer<uint> gCoverage; // four little-endian coverage bytes per word
struct VSOutput {
    float4 position : SV_Position;
    float2 texel : TEXCOORD0;
    nointerpolation uint quadIndex : TEXCOORD1;
};
[shader("vertex")]
VSOutput vertexMain(uint vertexID : SV_VertexID) {
    const float2 corners[6] = {
        float2(0, 0), float2(1, 0), float2(0, 1),
        float2(0, 1), float2(1, 0), float2(1, 1)
    };
    uint index = vertexID / 6u;
    GlyphQuad quad = gQuads[index];
    float2 corner = corners[vertexID % 6u];
    float2 pixel = quad.rect.xy + corner * quad.rect.zw;
    VSOutput output;
    output.position = float4(pixel.x / quad.viewport.x * 2.0 - 1.0,
                             1.0 - pixel.y / quad.viewport.y * 2.0, 0, 1);
    output.texel = quad.atlas.xy + corner * quad.atlas.zw;
    output.quadIndex = index;
    return output;
}
[shader("fragment")]
float4 fragmentMain(VSOutput input) : SV_Target {
    GlyphQuad quad = gQuads[input.quadIndex];
    float2 pixel = input.position.xy;
    if (pixel.x < quad.clip.x || pixel.y < quad.clip.y ||
        pixel.x >= quad.clip.z || pixel.y >= quad.clip.w) discard;
    if (quad.viewport.w == 1.0) return float4(quad.foreground.rgb, 1.0);
    uint2 texel = uint2(clamp(floor(input.texel), quad.atlas.xy, quad.atlas.xy + quad.atlas.zw - 1.0));
    uint index = texel.y * uint(quad.viewport.z) + texel.x;
    uint word = gCoverage[index / 4u];
    float coverage = float((word >> ((index % 4u) * 8u)) & 255u) / 255.0;
    // Explicit opaque background preblend; never masquerades as alpha blending.
    return float4(lerp(quad.background.rgb, quad.foreground.rgb, coverage), 1.0);
}
