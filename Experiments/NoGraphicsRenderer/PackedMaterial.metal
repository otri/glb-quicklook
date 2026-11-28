#include <metal_stdlib>
using namespace metal;

vertex float4 triangleVertex(uint index [[vertex_id]]) {
    constexpr float2 positions[] = {float2(-0.75, -0.75), float2(0.75, -0.75), float2(0, 0.75)};
    return float4(positions[index], 0, 1);
}

// NoGraphicsAPI's Metal ABI puts the draw root at slot 0 and the texture pool base at slot 1.
fragment float4 packedMaterial(constant uint& textureIndex [[buffer(0)]],
                               constant ulong& poolBase [[buffer(1)]]) {
    ulong resourceID = poolBase + textureIndex;
    auto texture = *reinterpret_cast<thread texture2d<float, access::read>*>(&resourceID);
    float4 texel = texture.read(uint2(0));
    return float4(texel.g, texel.b, 0, 1);
}
