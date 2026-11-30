#include <metal_stdlib>
using namespace metal;

struct Vertex { float4 position, normal; float2 uv; half4 solidColor; };
struct Material {
    float4x4 clipFromWorld;
    float4 eye, keyLight, fillLight, baseColor, factors;
    uint4 slots;
    float occlusionStrength;
    uint nearestMipMask, solid, effects;
    float4 spin;
    uint alphaMode;
    float alphaCutoff;
    uint clampMask, separateOcclusionSlot;
    float3 emissiveFactor;
    uint emissiveSlot, unlit, doubleSided;
    ulong customSamplers[5];
};
struct LightingUV { float2 metallicRoughness, normalUV, occlusion; };
struct ExtraUV { LightingUV lighting; float2 emissiveUV; };
struct Draw { Material mat; device const uchar *vertices, *normals, *uv; uint stride; float4 scale, translation; float4x4 worldFromClip; float4 background; float2 viewport; device const ExtraUV *extraUV; device const float4 *tangents; };
struct Raster { float4 clip [[position]]; float3 world, normal; float2 uv; float4 solidColor; float4 tangent; float pointSize [[point_size]]; };
// Single-UV triangles without an authored tangent use the original interpolator layout.
struct TriangleRaster { float4 clip [[position]]; float3 world, normal; float2 uv; float4 solidColor; };
struct MultiUVRaster { Raster base; LightingUV uv; };
struct EmissiveUVRaster { Raster base; ExtraUV uv; };

float3 spinY(float3 p, float angle) {
    float c = cos(angle), s = sin(angle);
    return float3(c*p.x+s*p.z, p.y, -s*p.x+c*p.z);
}

Raster meshVertex(uint id, constant Draw &draw) {
    if (draw.stride) {
        ulong offset = ulong(id) * draw.stride;
        float3 p = *reinterpret_cast<device const packed_float3 *>(draw.vertices + offset);
        float3 n = *reinterpret_cast<device const packed_float3 *>(draw.normals + offset);
        float2 uv = *reinterpret_cast<device const packed_float2 *>(draw.uv + offset);
        p = p * draw.scale.xyz + draw.translation.xyz;
        return {draw.mat.clipFromWorld * float4(p, 1), p, normalize(n / draw.scale.xyz), uv, 1, 0, 1};
    }
    Vertex v = reinterpret_cast<device const Vertex *>(draw.vertices)[id];
    float3 p = v.position.xyz, n = v.normal.xyz;
    float4 tangent = draw.tangents ? draw.tangents[id] : float4(0);
    if (v.normal.w != 0) {
        p = spinY(p - draw.mat.spin.xyz, draw.mat.spin.w) + draw.mat.spin.xyz;
        n = spinY(n, draw.mat.spin.w);
        tangent.xyz = spinY(tangent.xyz, draw.mat.spin.w);
    }
    return {draw.mat.clipFromWorld * float4(p, 1), p, n, v.uv, float4(v.solidColor), tangent, 1};
}

vertex Raster modelVertex(uint id [[vertex_id]], constant Draw &draw [[buffer(0)]]) {
    return meshVertex(id, draw);
}

vertex TriangleRaster triangleVertex(uint id [[vertex_id]], constant Draw &draw [[buffer(0)]]) {
    Raster v = meshVertex(id, draw);
    return {v.clip, v.world, v.normal, v.uv, v.solidColor};
}

vertex MultiUVRaster multiUVVertex(uint id [[vertex_id]], constant Draw &draw [[buffer(0)]]) {
    return {meshVertex(id, draw), draw.extraUV[id].lighting};
}

vertex EmissiveUVRaster emissiveUVVertex(uint id [[vertex_id]], constant Draw &draw [[buffer(0)]]) {
    return {meshVertex(id, draw), draw.extraUV[id]};
}

template<s_address S, t_address T>
float4 sampleLinear(texture2d<float> map, float2 uv, bool nearestMip) {
    constexpr sampler linear(S, T, filter::linear, mip_filter::linear);
    constexpr sampler nearest(S, T, filter::linear, mip_filter::nearest);
    return nearestMip ? map.sample(nearest, uv) : map.sample(linear, uv);
}

enum class Sampling { material, builtIn, linearClamp, linearRepeat };

template<Sampling sampling = Sampling::material>
float4 sampleMap(ulong base, uint slot, float2 uv, constant Material &m, uint role) {
    ulong id = base + slot + (slot >= 3 ? 3 : 0);
    auto map = *reinterpret_cast<thread texture2d<float>*>(&id);
    if (sampling == Sampling::linearClamp)
        return sampleLinear<s_address::clamp_to_edge, t_address::clamp_to_edge>(map, uv, false);
    if (sampling == Sampling::linearRepeat)
        return sampleLinear<s_address::repeat, t_address::repeat>(map, uv, false);
    if (sampling == Sampling::material) {
        ulong custom = m.customSamplers[role];
        if (custom) return map.sample(*reinterpret_cast<thread sampler *>(&custom), uv);
    }
    uint bit = 1u << role;
    bool nearest = m.nearestMipMask & bit;
    bool clampT = m.clampMask & (role == 4 ? 1u << 9 : bit << 4);
    if (m.clampMask & (role == 4 ? 1u << 8 : bit)) {
        return clampT ? sampleLinear<s_address::clamp_to_edge, t_address::clamp_to_edge>(map, uv, nearest)
                      : sampleLinear<s_address::clamp_to_edge, t_address::repeat>(map, uv, nearest);
    }
    return clampT ? sampleLinear<s_address::repeat, t_address::clamp_to_edge>(map, uv, nearest)
                  : sampleLinear<s_address::repeat, t_address::repeat>(map, uv, nearest);
}

#include "../Shaders/StudioLighting.metalh"

// Slots 0..2 belong to the material; 3, 4 and 5 hold light depth, camera depth and scene color.
depth2d<float> depthMap(ulong pool, uint slot) {
    ulong id = pool + slot;
    return *reinterpret_cast<thread depth2d<float>*>(&id);
}

float3 worldAt(float2 uv, float depth, constant Draw &d) {
    float4 h = d.worldFromClip * float4(uv * 2 - 1, depth, 1);
    return h.xyz / h.w;
}

// The GLB is centered and normalized to a one-unit box. This orthographic volume
// encloses every caster and keeps the shadow stable when the viewer camera moves.
float3 lightClip(float3 p, float3 light) {
    float3 right = normalize(cross(float3(0, 1, 0), light));
    float3 up = cross(light, right);
    return float3(dot(p, right), -dot(p, up), 0.5f - 0.5f * dot(p, light));
}

vertex Raster lightVertex(uint id [[vertex_id]], constant Draw &d [[buffer(0)]]) {
    Raster v = meshVertex(id, d);
    v.clip = float4(lightClip(v.world, d.mat.keyLight.xyz), 1);
    return v;
}

constant float2 disk[] = {float2(.18,.10),float2(-.32,.19),float2(.16,-.46),float2(.32,.53),
    float2(-.61,-.20),float2(.66,-.32),float2(-.30,.75),float2(-.27,-.82),
    float2(.86,.28),float2(-.90,.22),float2(.51,-.79),float2(.26,.93)};

float shadowAmount(float3 p, float3 n, ulong pool, constant Draw &d, bool floor) {
    float3 coord = lightClip(p, d.mat.keyLight.xyz);
    float2 uv = coord.xy * 0.5f + 0.5f;
    // The light volume encloses casters. A ground receiver can lie beyond its
    // far plane on the same ray. Compare at most 1 so cleared texels remain lit
    // and occupied texels continue casting all the way to that receiver.
    if (coord.z <= 0 || any(uv <= 0) || any(uv >= 1)) return 0;
    auto depth = depthMap(pool, 3);
    constexpr sampler point(address::clamp_to_edge, filter::nearest);
    float bias = 0.0012f + 0.002f * (1 - saturate(dot(n, d.mat.keyLight.xyz)));
    float blocker = depth.sample(point, uv);
    float radius = floor ? clamp(0.006f + (coord.z - blocker) * 0.09f, 0.006f, 0.035f) : 0.004f;
    constexpr sampler pcf(address::clamp_to_edge, filter::linear, compare_func::less_equal);
    float lit = 0;
    for (float2 offset : disk) lit += depth.sample_compare(pcf, uv + offset * radius, min(1.0f, coord.z - bias));
    return 1 - lit / 12;
}

float ambientOcclusion(Raster in, float3 n, ulong pool, constant Draw &d) {
    auto depth = depthMap(pool, 4);
    constexpr sampler point(address::clamp_to_edge, filter::nearest);
    float2 uv = in.clip.xy / d.viewport;
    float radius = 0.09f;
    // Project a world-space radius into pixels using the vertical projection scale.
    float projectionScale = length(float3(d.mat.clipFromWorld[0].y, d.mat.clipFromWorld[1].y, d.mat.clipFromWorld[2].y));
    float2 offsetScale = 0.5f * radius * projectionScale * in.clip.w * float2(d.viewport.y/d.viewport.x, 1);
    float sum = 0;
    for (uint i = 0; i < 8; ++i) {
        float2 sampleUV = uv + offsetScale * disk[i];
        if (any(sampleUV <= 0) || any(sampleUV >= 1)) continue;
        float z = depth.sample(point, sampleUV);
        if (z >= 1) continue;
        // Reconstruct at the center of the actual half-resolution depth texel.
        float2 size = float2(depth.get_width(), depth.get_height());
        float3 delta = worldAt((floor(sampleUV * size) + .5f) / size, z, d) - in.world;
        float dist = max(length(delta), 1e-5f);
        sum += saturate((dot(n, delta) - .002f) / dist) * (1 - smoothstep(0.02f, radius, dist));
    }
    return saturate(1 - 1.5f * sum / 8);
}

template<Sampling sampling = Sampling::material>
float4 surfaceColor(Raster in, constant Material &m, ulong pool) {
    float4 color = m.solid ? in.solidColor : m.baseColor * in.solidColor;
    if (m.slots.x != UINT_MAX) color *= sampleMap<sampling>(pool, m.slots.x, in.uv, m, 0);
    return color;
}

float4 unlitColor(Raster in, constant Material &m, ulong pool) {
    float4 color = surfaceColor(in, m, pool);
    if (m.alphaMode == 1 && color.a < m.alphaCutoff) discard_fragment();
    return float4(color.rgb, m.alphaMode == 2 ? color.a : 1);
}

fragment void coverageDepth(Raster in [[stage_in]], bool front [[front_facing]], constant Draw &draw [[buffer(0)]],
                            constant ulong &pool [[buffer(1)]]) {
    if (!draw.mat.doubleSided && !front) discard_fragment();
    if (draw.mat.alphaMode == 0) return;
    float alpha = surfaceColor(in, draw.mat, pool).a;
    float cutoff = draw.mat.alphaMode == 1 ? draw.mat.alphaCutoff : 0.5f;
    if (alpha < cutoff) discard_fragment();
}

template<Sampling sampling = Sampling::material>
float4 shadeModel(Raster in, LightingUV uv, constant Draw &draw, ulong pool, bool front) {
    constant Material &m = draw.mat;
    float4 color = surfaceColor<sampling>(in, m, pool);
    if (m.alphaMode == 1 && color.a < m.alphaCutoff) discard_fragment();
    float alpha = m.alphaMode == 2 ? color.a : 1;
    float3 base = color.rgb;
    float3 orm = 1;
    if (m.slots.y != UINT_MAX) orm = sampleMap<sampling>(pool, m.slots.y, uv.metallicRoughness, m, 1).rgb;
    float2 rm = saturate(m.solid ? in.uv : orm.gb * m.factors.xy);
    float3 dx = dfdx(in.world), dy = dfdy(in.world);
    float3 geometric = cross(dy, dx) * (front ? 1.0f : -1.0f);
    float3 normal = dot(in.normal, in.normal) > 1e-12f ? in.normal : geometric;
    float3 n = dot(normal, normal) > 1e-20f ? normalize(normal) : float3(0, 0, 1);
    if (m.slots.z != UINT_MAX) {
        float3 mapped = sampleMap<sampling>(pool, m.slots.z, uv.normalUV, m, 2).xyz * 2 - 1;
        mapped.xy *= m.factors.z;
        float3 tangent = in.tangent.xyz;
        float handedness = in.tangent.w;
        if (handedness == 0) {
            float2 ux = dfdx(uv.normalUV), uy = dfdy(uv.normalUV);
            float det = ux.x * uy.y - ux.y * uy.x;
            tangent = (dx * uy.y - dy * ux.y) * sign(det);
            float3 bitangent = (dy * ux.x - dx * uy.x) * sign(det);
            handedness = sign(dot(cross(n, tangent), bitangent));
        }
        tangent -= n * dot(n, tangent);
        if (dot(tangent, tangent) > 1e-20f && handedness != 0) {
            tangent = normalize(tangent);
            float3 mappedNormal = tangent * mapped.x + cross(n, tangent) * sign(handedness) * mapped.y + n * mapped.z;
            if (dot(mappedNormal, mappedNormal) > 1e-12f) n = normalize(mappedNormal);
        }
    }
    if (!front && m.doubleSided) n = -n;
    if (m.slots.w == 1) return float4(base, 1);
    if (m.slots.w == 2) return float4(0, rm, 1);
    if (m.slots.w == 3) return float4(n * 0.5f + 0.5f, 1);
    float3 v = normalize(m.eye.xyz - in.world);
    float occlusion = m.separateOcclusionSlot ? sampleMap<sampling>(pool, m.separateOcclusionSlot - 1, uv.occlusion, m, 3).r : orm.r;
    float ao = mix(1.0f, occlusion, m.occlusionStrength);
    if (m.effects & 1) ao *= ambientOcclusion(in, n, pool, draw);
    float key = m.keyLight.w;
    if (m.effects & 2) key *= 1 - 0.35f * shadowAmount(in.world, n, pool, draw, false);
    return float4(key * illuminate(n, v, m.keyLight.xyz, base, rm.x, rm.y)
                + mix(1.0f, ao, 0.65f) * m.fillLight.w * illuminate(n, v, m.fillLight.xyz, base, rm.x, rm.y)
                + 0.055f * ao * base * (1-rm.y), alpha);
}

template<Sampling sampling>
float4 shadeTriangle(TriangleRaster in, constant Draw &draw, ulong pool, bool front) {
    Raster v = {in.clip, in.world, in.normal, in.uv, in.solidColor, 0, 1};
    return shadeModel<sampling>(v, {in.uv, in.uv, in.uv}, draw, pool, front);
}

fragment float4 builtInFragment(TriangleRaster in [[stage_in]], bool front [[front_facing]],
                                constant Draw &draw [[buffer(0)]], constant ulong &pool [[buffer(1)]]) {
    return shadeTriangle<Sampling::builtIn>(in, draw, pool, front);
}

fragment float4 linearClampFragment(TriangleRaster in [[stage_in]], bool front [[front_facing]],
                                constant Draw &draw [[buffer(0)]], constant ulong &pool [[buffer(1)]]) {
    return shadeTriangle<Sampling::linearClamp>(in, draw, pool, front);
}

fragment float4 linearRepeatFragment(TriangleRaster in [[stage_in]], bool front [[front_facing]],
                                constant Draw &draw [[buffer(0)]], constant ulong &pool [[buffer(1)]]) {
    return shadeTriangle<Sampling::linearRepeat>(in, draw, pool, front);
}

fragment float4 modelFragment(Raster in [[stage_in]], bool front [[front_facing]], constant Draw &draw [[buffer(0)]],
                              constant ulong &pool [[buffer(1)]]) {
    return shadeModel(in, {in.uv, in.uv, in.uv}, draw, pool, front);
}

fragment float4 multiUVFragment(MultiUVRaster in [[stage_in]], bool front [[front_facing]], constant Draw &draw [[buffer(0)]],
                                constant ulong &pool [[buffer(1)]]) {
    return shadeModel(in.base, in.uv, draw, pool, front);
}

float4 shadeEmissive(Raster in, LightingUV uv, float2 emissiveUV, constant Draw &draw, ulong pool, bool front) {
    float4 color = draw.mat.unlit == 2 ? unlitColor(in, draw.mat, pool) : shadeModel(in, uv, draw, pool, front);
    if (draw.mat.slots.w == 0) {
        float3 emission = draw.mat.emissiveFactor;
        if (draw.mat.emissiveSlot)
            emission *= sampleMap(pool, draw.mat.emissiveSlot - 1, emissiveUV, draw.mat, 4).rgb;
        color.rgb += emission;
    }
    return color;
}

fragment float4 emissiveFragment(Raster in [[stage_in]], bool front [[front_facing]], constant Draw &draw [[buffer(0)]],
                                 constant ulong &pool [[buffer(1)]]) {
    return shadeEmissive(in, {in.uv, in.uv, in.uv}, in.uv, draw, pool, front);
}

fragment float4 emissiveUVFragment(EmissiveUVRaster in [[stage_in]], bool front [[front_facing]], constant Draw &draw [[buffer(0)]],
                                   constant ulong &pool [[buffer(1)]]) {
    return shadeEmissive(in.base, in.uv.lighting, in.uv.emissiveUV, draw, pool, front);
}

fragment float4 unlitFragment(Raster in [[stage_in]], constant Draw &draw [[buffer(0)]],
                              constant ulong &pool [[buffer(1)]]) {
    return unlitColor(in, draw.mat, pool);
}

struct ScreenVertex { float4 position [[position]]; float2 uv; };
vertex ScreenVertex screenVertex(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    return {float4(uv * 2 - 1, 0, 1), uv};
}

struct GroundPixel { float4 color [[color(0)]]; float depth [[depth(any)]]; };
fragment GroundPixel groundFragment(ScreenVertex in [[stage_in]], constant Draw &d [[buffer(0)]],
                                     constant ulong &pool [[buffer(1)]]) {
    float3 ray = worldAt(in.uv, 0.5f, d) - d.mat.eye.xyz;
    if (ray.y >= -1e-8f) discard_fragment();
    float t = (d.mat.factors.w - d.mat.eye.y) / ray.y;
    if (t <= 0) discard_fragment();
    float3 hit = d.mat.eye.xyz + t * ray;
    float shade = shadowAmount(hit, float3(0,1,0), pool, d, true);
    if (shade <= 0) discard_fragment();
    float4 clip = d.mat.clipFromWorld * float4(hit, 1);
    return {float4(d.background.rgb * (1 - 0.32f * shade), d.background.a), clip.z / clip.w};
}

float luma(float3 rgb) { return dot(rgb, float3(0.299f, 0.587f, 0.114f)); }
fragment float4 fxaaFragment(ScreenVertex in [[stage_in]], constant ulong &pool [[buffer(1)]]) {
    ulong id = pool + 5;
    auto scene = *reinterpret_cast<thread texture2d<float>*>(&id);
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    float2 px = 1 / float2(scene.get_width(), scene.get_height());
    float2 uv = in.uv;
    float4 center = scene.sample(s, uv);
    float nw = luma(scene.sample(s, uv + px * float2(-1,-1)).rgb);
    float ne = luma(scene.sample(s, uv + px * float2(1,-1)).rgb);
    float sw = luma(scene.sample(s, uv + px * float2(-1,1)).rgb);
    float se = luma(scene.sample(s, uv + px).rgb);
    float mid = luma(center.rgb);
    float lo = min(mid,min(min(nw,ne),min(sw,se))), hi = max(mid,max(max(nw,ne),max(sw,se)));
    if (hi-lo < max(0.012f, hi*0.10f)) return center;
    float2 dir = float2(sw + se - nw - ne, nw + sw - ne - se);
    float reduce = max((nw+ne+sw+se)*0.03125f, 0.0078125f);
    dir = clamp(dir / (min(abs(dir.x),abs(dir.y)) + reduce), -8.0f, 8.0f) * px;
    float3 a = 0.5f*(scene.sample(s,uv-dir/6).rgb + scene.sample(s,uv+dir/6).rgb);
    float3 b = 0.5f*a + 0.25f*(scene.sample(s,uv-dir/2).rgb + scene.sample(s,uv+dir/2).rgb);
    float y = luma(b);
    return float4(y < lo || y > hi ? a : b, center.a);
}
