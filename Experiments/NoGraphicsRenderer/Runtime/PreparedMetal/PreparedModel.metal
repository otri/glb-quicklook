#include <metal_stdlib>
using namespace metal;
#include "../Shaders/StudioLighting.metalh"

struct Params {
    float4x4 clip;
    float4 scale, shift, eye, base, factors, emissiveCutoff;
    uint4 flags; // texture mask, alpha mode, float UV, unused
};
struct Raster { float4 clip [[position]]; float3 world, normal; float2 uv; };

vertex Raster preparedModelVertex(uint id [[vertex_id]], constant Params &p [[buffer(0)]],
        device const short4 *positions [[buffer(1)]], device const char4 *normals [[buffer(2)]],
        device const uchar *coords [[buffer(3)]]) {
    float3 pos = max(float3(-1), float3(positions[id].xyz) / 32767) * p.scale.xyz + p.shift.xyz;
    float3 normal = normalize(float3(normals[id].xyz) / p.scale.xyz);
    float2 uv = p.flags.z ? ((device const float2 *)coords)[id] : float2(((device const ushort2 *)coords)[id]) / 65535;
    return {p.clip * float4(pos, 1), pos, normal, uv};
}

fragment float4 preparedModelFragment(Raster in [[stage_in]], constant Params &p [[buffer(0)]],
        array<texture2d<float>, 5> maps [[texture(0)]], array<sampler, 5> samplers [[sampler(0)]]) {
    uint mask = p.flags.x;
    float4 base = p.base;
    if (mask & 1) base *= maps[0].sample(samplers[0], in.uv);
    if (p.flags.y == 1 && base.a < p.emissiveCutoff.w) discard_fragment();
    float2 rm = p.factors.xy;
    if (mask & 2) rm *= maps[1].sample(samplers[1], in.uv).gb;
    float3 n = normalize(in.normal);
    if (mask & 4) {
        float3 mapped = maps[2].sample(samplers[2], in.uv).xyz * 2 - 1;
        mapped.xy *= p.factors.z;
        float3 dx = dfdx(in.world), dy = dfdy(in.world);
        float2 ux = dfdx(in.uv), uy = dfdy(in.uv);
        float det = ux.x * uy.y - ux.y * uy.x;
        float3 t = (dx * uy.y - dy * ux.y) * sign(det);
        t -= n * dot(n,t);
        if (dot(t,t) > 1e-20 && abs(det) > 1e-14) {
            t = normalize(t);
            float3 b = cross(n,t);
            b *= sign(dot(b, (dy * ux.x - dx * uy.x) * sign(det)));
            n = normalize(t * mapped.x + b * mapped.y + n * mapped.z);
        }
    }
    float3 v = normalize(p.eye.xyz-in.world);
    float3 lit = 3 * illuminate(n,v,normalize(float3(-0.5,0.85,1)),base.rgb,rm.x,rm.y)
                   + illuminate(n,v,normalize(float3(0.8,0.5,-0.4)),base.rgb,rm.x,rm.y);
    float occlusion = mask & 8 ? mix(1.0f, maps[3].sample(samplers[3],in.uv).r, p.factors.w) : 1;
    float3 emission = p.emissiveCutoff.xyz;
    if (mask & 16) emission *= maps[4].sample(samplers[4],in.uv).rgb;
    // Occlusion applies to the ambient term, leaving direct lights and emission intact.
    lit += 0.025f * occlusion * base.rgb * (1-rm.y);
    return float4(lit + emission, p.flags.y == 2 ? base.a : 1);
}
