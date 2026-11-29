#pragma once
#include <bit>
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>

// v0 blocks have no byte-offset table. Recover group starts without reconstructing vertex values.
// Caller allocates stride * ceil(count/512) * 32 entries, one SIMD group per channel and tile.
inline bool locateGroups(const uint8_t *data, size_t size, uint32_t count, uint32_t stride, uint32_t *directory) {
    if (!count || count > (1u << 25) || (stride != 4 && stride != 8) ||
        size < 33 || size >= (1u << 30) || data[0] != 0xa0) return false;
    size_t cursor = 1, end = size - 32;
    uint32_t pitch = ((count + 511) / 512) * 32;
    for (uint32_t first = 0; first < count; first += 256) {
        uint32_t groups = (std::min(256u, count - first) + 15) / 16;
        size_t headers = (groups + 3) / 4;
        for (uint32_t channel = 0; channel < stride; ++channel) {
            if (headers > end - cursor) return false;
            const auto *header = data + cursor;
            cursor += headers;
            for (uint32_t g = 0; g < groups; ++g) {
                uint32_t mode = (header[g / 4] >> (2 * (g % 4))) & 3;
                directory[channel * pitch + first / 16 + g] = (mode << 30) | uint32_t(cursor);
                size_t bytes = mode == 3 ? 16 : mode * 4;
                if (bytes > end - cursor) return false;
                if (mode == 1 || mode == 2) {
                    uint64_t bits = 0;
                    std::memcpy(&bits, data + cursor, bytes);
                    uint64_t pairs = bits & (bits >> 1);
                    auto escapes = mode == 1 ? pairs & 0x55555555ull : pairs & (pairs >> 2) & 0x1111111111111111ull;
                    bytes += std::popcount(escapes);
                    if (bytes > end - cursor) return false;
                }
                cursor += bytes;
            }
        }
    }
    return cursor == end;
}
