#include "Split.h"
#include "IndexDecoder.h"
#include "basisu_transcoder.h"
#include <algorithm>
#include <chrono>
#include <cstring>
#include <mutex>
#include <span>

namespace {
using Bytes = std::span<const uint8_t>;
using Clock = std::chrono::steady_clock;
double elapsed(Clock::time_point start) {
    return std::chrono::duration<double, std::milli>(Clock::now() - start).count();
}
// All offset and length fields are little-endian on the Apple silicon target.
template<class T> T field(Bytes bytes, size_t offset) {
    T value;
    std::memcpy(&value, bytes.data() + offset, sizeof(value));
    return value;
}
Bytes section(Bytes parent, uint64_t offset, uint64_t length) {
    if (offset > parent.size() || length > parent.size() - offset) return {};
    return parent.subspan(size_t(offset), size_t(length));
}
}

bool recoverETC1S(const uint8_t *bytes, size_t length, uint32_t width, uint32_t height,
                  uint32_t levels, SplitETC1S &out, bool specialize) {
    Bytes file(bytes, length);
    // KTX2 header, level index, BasisLZ global header, then one image descriptor per mip.
    if (!levels || levels > 15 || length < 80 + levels * 24) return false;
    auto global = section(file, field<uint64_t>(file, 64), field<uint64_t>(file, 72));
    size_t pos = 20 + levels * 20;
    if (global.size() < pos) return false;
    uint32_t ne = field<uint16_t>(global, 0), ns = field<uint16_t>(global, 2);
    auto take = [&](size_t lengthField) {
        uint32_t size = field<uint32_t>(global, lengthField);
        auto part = section(global, pos, size);
        pos += size;
        return part;
    };
    auto ep = take(4), sel = take(8), tables = take(12);
    if (!ne || !ns || ep.empty() || sel.empty() || tables.empty()) return false;

    auto start = Clock::now();
    static std::once_flag init;
    std::call_once(init, basist::basisu_transcoder_init);
    basist::basisu_lowlevel_etc1s_transcoder decoder;
    if (!decoder.decode_palettes(ne, ep.data(), uint32_t(ep.size()), ns, sel.data(), uint32_t(sel.size())) ||
        !decoder.decode_tables(tables.data(), uint32_t(tables.size()))) return false;
    size_t count = 0;
    for (uint32_t level = 0; level < levels; ++level) {
        uint32_t w = std::max(1u, width >> level), h = std::max(1u, height >> level);
        count = (count + 31) & ~size_t(31); // 32 eight-byte output blocks per 256-byte blit alignment
        out.mipOffsets.push_back(count);
        count += size_t((w + 3) / 4) * ((h + 3) / 4);
    }
    out.endpointOffset = count;
    out.selectorOffset = count + ne;
    out.length = (count + ne + ns) * sizeof(uint32_t);
    auto *mapping = mmap(nullptr, out.length, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mapping == MAP_FAILED) return false;
    out.words = static_cast<uint32_t *>(mapping);
    // Fresh anonymous pages have zero indices in the alignment gaps.

    for (uint32_t i = 0; i < ne; ++i) {
        auto &p = decoder.get_endpoints()[i];
        const uint32_t flags = (p.m_inten5 << 5) | (p.m_inten5 << 2) | 2u;
        out.words[out.endpointOffset + i] = (uint32_t(p.m_color5.r) << 3) | (uint32_t(p.m_color5.g) << 11) |
                           (uint32_t(p.m_color5.b) << 19) | (flags << 24);
    }
    for (uint32_t i = 0; i < ns; ++i)
        std::memcpy(out.words + out.selectorOffset + i, decoder.get_selectors()[i].m_bytes, 4);
    out.tablesMS = elapsed(start);
    for (uint32_t level = 0; level < levels; ++level) {
        const size_t entry = 80 + level * 24, desc = 20 + level * 20;
        auto mip = section(file, field<uint64_t>(file, entry), field<uint64_t>(file, entry + 8));
        auto rgb = section(mip, field<uint32_t>(global, desc + 4), field<uint32_t>(global, desc + 8));
        if (rgb.empty() || field<uint32_t>(global, desc) != 0) return false;
        uint32_t w = std::max(1u, width >> level), h = std::max(1u, height >> level);
        uint32_t bx = (w + 3) / 4, by = (h + 3) / 4;
        auto sliceStart = Clock::now();
        auto *dst = out.words + out.mipOffsets[level];
        bool ok = specialize
            ? basist::decodeStillIndices(decoder, dst, bx, by, rgb.data(), uint32_t(rgb.size()), level, w, h)
            : decoder.transcode_slice(dst, bx, by, rgb.data(), uint32_t(rgb.size()),
                basist::block_format::cIndices, 4, false, false, false, level, w, h);
        if (!ok) return false;
        double ms = elapsed(sliceStart);
        if (!level) out.largestMipMS = ms;
        out.indicesMS += ms;
    }
    return true;
}
