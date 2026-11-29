#include <metal_stdlib>
using namespace metal;

// The host validates the v0 stream and locates each variable-length group of 16.
struct Stream { uint start, count, stride, tiles, seed, oct; };

kernel void unpackGroups(device const uchar *file [[buffer(0)]], device const uint *directory [[buffer(1)]],
                         device uchar *output [[buffer(2)]], device uchar *carry [[buffer(3)]],
                         constant Stream &s [[buffer(4)]], uint group [[thread_position_in_grid]],
                         uint lane [[thread_index_in_simdgroup]]) {
    uint channel = group / (s.tiles * 32), ordinal = group % (s.tiles * 32);
    uint first = ordinal * 16, count = min(16u, s.count - min(first, s.count));
    uint entry = count ? directory[group] : 0;
    uint mode = entry >> 30, bits = mode * 2, mask = (1u << bits) - 1;
    device const uchar *input = file + s.start + (entry & 0x3fffffff);
    uint escape = bits * 2;
    uchar local[16], value = 0;
    for (uint i = 0; i < count; ++i) {
        uint code = 0;
        if (mode == 3) code = input[i];
        else if (bits) {
            uint shift = 8 - bits - (i * bits % 8);
            code = (input[i * bits / 8] >> shift) & mask;
            if (code == mask) code = input[escape++];
        }
        value += uchar((code >> 1) ^ (0u - (code & 1)));
        local[i] = value;
    }
    uchar prefix = uchar(simd_prefix_exclusive_sum(uint(value)));
    for (uint i = 0; i < count; ++i) output[(first + i) * s.stride + channel] = local[i] + prefix;
    if (lane == 31) carry[group / 32] = prefix + value;
}

kernel void prefixTiles(device const uchar *file [[buffer(0)]], device uchar *carry [[buffer(3)]],
                        constant Stream &s [[buffer(4)]], uint channel [[thread_position_in_grid]]) {
    uchar base = file[s.seed + channel];
    for (uint i = 0; i < s.tiles; ++i) {
        uint address = channel * s.tiles + i;
        uchar next = base + carry[address];
        carry[address] = base;
        base = next;
    }
}

kernel void finishVertices(device uchar *output [[buffer(2)]], device const uchar *carry [[buffer(3)]],
                           constant Stream &s [[buffer(4)]], uint id [[thread_position_in_grid]]) {
    device uchar *v = output + id * s.stride;
    for (uint k = 0; k < s.stride; ++k) v[k] += carry[k * s.tiles + id / 512];
    if (s.oct) {
        float x = as_type<char>(v[0]), y = as_type<char>(v[1]);
        float z = float(as_type<char>(v[2])) - abs(x) - abs(y);
        float t = min(z, 0.0f);
        float3 n(x + (x < 0 ? -t : t), y + (y < 0 ? -t : t), z);
        char3 packed = char3(rint(normalize(n) * 127.0f));
        for (uint k = 0; k < 3; ++k) v[k] = as_type<uchar>(packed[k]);
    }
}
