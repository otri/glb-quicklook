#include <metal_stdlib>
using namespace metal;

struct Vertex { float4 position, normal; float2 uv; };
struct Material {
    float4x4 clipFromWorld;
    float4 eye, keyLight, fillLight, baseColor, factors;
    uint4 slots;
};
struct Draw { Material mat; device const Vertex *vertices; };
struct Raster { float4 clip [[position]]; float3 world, normal; float2 uv; };

vertex Raster modelVertex(uint id [[vertex_id]], constant Draw &draw [[buffer(0)]]) {
    Vertex v = draw.vertices[id];
    return {draw.mat.clipFromWorld * v.position, v.position.xyz, v.normal.xyz, v.uv};
}

float4 sampleMap(ulong base, uint slot, float2 uv) {
    ulong id = base + slot;
    auto map = *reinterpret_cast<thread texture2d<float>*>(&id);
    constexpr sampler s(address::repeat, filter::linear, mip_filter::linear);
    return map.sample(s, uv);
}

float3 illuminate(float3 n, float3 v, float3 l, float3 albedo, float roughness, float metallic) {
    float nl = saturate(dot(n, l)), nv = max(dot(n, v), 1e-4f);
    float3 h = normalize(l + v);
    float nh = saturate(dot(n, h)), vh = saturate(dot(v, h));
    float a2 = max(powr(roughness, 4.0f), 1e-5f);
    float d = nh * nh * (a2 - 1) + 1;
    float distribution = a2 / max(M_PI_F * d * d, 1e-8f);
    float visibility = 0.5f / max(nl * sqrt(nv * nv * (1-a2) + a2)
                                   + nv * sqrt(nl * nl * (1-a2) + a2), 1e-5f);
    float3 f0 = mix(float3(0.04), albedo, metallic);
    float3 fresnel = f0 + (1-f0) * powr(1-vh, 5.0f);
    return nl * ((1-fresnel) * albedo * (1-metallic) / M_PI_F + distribution * visibility * fresnel);
}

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
