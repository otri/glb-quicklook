#include <metal_stdlib>
using namespace metal;

struct Vertex { float4 position, normal; float2 uv; };
struct Material {
    float4x4 clipFromWorld;
    float4 eye, keyLight, fillLight, baseColor, factors;
    uint4 slots;
};
struct Draw { Material mat; device const uchar *vertices, *normals, *uv; uint stride; float4 scale, translation; };
struct Raster { float4 clip [[position]]; float3 world, normal; float2 uv; };

vertex Raster modelVertex(uint id [[vertex_id]], constant Draw &draw [[buffer(0)]]) {
    if (draw.stride) {
        ulong offset = ulong(id) * draw.stride;
        float3 p = *reinterpret_cast<device const packed_float3 *>(draw.vertices + offset);
        float3 n = *reinterpret_cast<device const packed_float3 *>(draw.normals + offset);
        float2 uv = *reinterpret_cast<device const packed_float2 *>(draw.uv + offset);
        p = p * draw.scale.xyz + draw.translation.xyz;
        return {draw.mat.clipFromWorld * float4(p, 1), p, normalize(n / draw.scale.xyz), uv};
    }
    Vertex v = reinterpret_cast<device const Vertex *>(draw.vertices)[id];
    return {draw.mat.clipFromWorld * v.position, v.position.xyz, v.normal.xyz, v.uv};
}

float4 sampleMap(ulong base, uint slot, float2 uv) {
    ulong id = base + slot;
    auto map = *reinterpret_cast<thread texture2d<float>*>(&id);
    constexpr sampler s(address::repeat, filter::linear, mip_filter::linear);
    return map.sample(s, uv);
}

#include "../Shaders/StudioLighting.metalh"

fragment float4 modelFragment(Raster in [[stage_in]], constant Draw &draw [[buffer(0)]],
                              constant ulong &pool [[buffer(1)]]) {
    constant Material &m = draw.mat;
    float3 base = sampleMap(pool, m.slots.x, in.uv).rgb * m.baseColor.rgb;
    float2 rm = saturate(sampleMap(pool, m.slots.y, in.uv).gb * m.factors.xy);
    float3 mapped = sampleMap(pool, m.slots.z, in.uv).xyz * 2 - 1;
    mapped.xy *= m.factors.z;
    float3 n = normalize(in.normal);
    float3 dx = dfdx(in.world), dy = dfdy(in.world);
    float2 ux = dfdx(in.uv), uy = dfdy(in.uv);
    float det = ux.x * uy.y - ux.y * uy.x;
    float3 tangent = (dx * uy.y - dy * ux.y) * sign(det);
    tangent -= n * dot(n, tangent);
    if (dot(tangent, tangent) > 1e-20 && abs(det) > 1e-14) {
        tangent = normalize(tangent);
        float3 bitangent = cross(n, tangent);
        bitangent *= sign(dot(bitangent, (dy * ux.x - dx * uy.x) * sign(det)));
        n = normalize(tangent * mapped.x + bitangent * mapped.y + n * mapped.z);
    }
    if (m.slots.w == 1) return float4(base, 1);
    if (m.slots.w == 2) return float4(0, rm, 1);
    if (m.slots.w == 3) return float4(n * 0.5f + 0.5f, 1);
    float3 v = normalize(m.eye.xyz - in.world);
    return float4(m.keyLight.w * illuminate(n, v, m.keyLight.xyz, base, rm.x, rm.y)
                + m.fillLight.w * illuminate(n, v, m.fillLight.xyz, base, rm.x, rm.y), 1);
}

// Project the indexed silhouette onto the ground just below the normalized model.
vertex float4 shadowVertex(uint id [[vertex_id]], constant Draw &draw [[buffer(0)]]) {
    float3 p;
    if (draw.stride) {
        p = *reinterpret_cast<device const packed_float3 *>(draw.vertices + ulong(id) * draw.stride);
        p = p * draw.scale.xyz + draw.translation.xyz;
    } else {
        p = reinterpret_cast<device const Vertex *>(draw.vertices)[id].position.xyz;
    }
    float floorY = draw.mat.factors.w;
    p.xz += (p.y - floorY) * float2(0.5, -0.5);
    p.y = floorY;
    return draw.mat.clipFromWorld * float4(p, 1);
}

fragment float4 shadowFragment() { return float4(0.52, 0.52, 0.52, 1); }
