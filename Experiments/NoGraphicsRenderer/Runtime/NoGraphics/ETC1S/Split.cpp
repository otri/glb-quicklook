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

Bytes rgbSlice(Bytes file, Bytes global, uint32_t level) {
    const size_t entry = 80 + level * 24, desc = 20 + level * 20;
    if (field<uint32_t>(global, desc) != 0) return {};
    auto mip = section(file, field<uint64_t>(file, entry), field<uint64_t>(file, entry + 8));
    return section(mip, field<uint32_t>(global, desc + 4), field<uint32_t>(global, desc + 8));
}

void writePalette(const basist::basisu_lowlevel_etc1s_transcoder &decoder,
                  uint32_t *endpoints, uint32_t *selectors) {
    for (uint32_t i = 0; i < decoder.get_endpoints().size(); ++i) {
        const auto &p = decoder.get_endpoints()[i];
        const uint32_t flags = (p.m_inten5 << 5) | (p.m_inten5 << 2) | 2u;
        endpoints[i] = (uint32_t(p.m_color5.r) << 3) | (uint32_t(p.m_color5.g) << 11) |
                       (uint32_t(p.m_color5.b) << 19) | (flags << 24);
    }
    for (uint32_t i = 0; i < decoder.get_selectors().size(); ++i)
        std::memcpy(selectors + i, decoder.get_selectors()[i].m_bytes, 4);
}

// Upload the upstream 10-bit Huffman lookup and long-code tree for each model.
// The compressed slice is padded for a two-word lookahead on the GPU.
bool prepareStreams(EncodedETC1S &out, const basist::basisu_lowlevel_etc1s_transcoder &decoder,
                    Bytes tables, Bytes file, Bytes global, uint32_t width, uint32_t height, uint32_t levels) {
    auto &t = out.tables;
    t.endpointCount = decoder.get_endpoints().size();
    t.selectorCount = decoder.get_selectors().size();
    t.selectors = t.endpointCount;
    auto &data = out.data;
    data.resize(t.endpointCount + t.selectorCount);
    writePalette(decoder, data.data(), data.data() + t.selectors);
    basist::bitwise_decoder reader;
    if (!reader.init(tables.data(), uint32_t(tables.size()))) return false;
    for (unsigned i = 0; i < 4; ++i) {
        basist::huffman_decoding_table table;
        if (!reader.read_huffman_table(table) || !table.is_valid()) return false;
        const auto lookup = table.get_lookup();
        const auto tree = table.get_tree();
        if (lookup.size() != 1024) return false;
        t.lookup[i] = uint32_t(data.size());
        for (auto v : lookup) data.push_back(v);
        t.tree[i] = uint32_t(data.size());
        for (auto v : tree) data.push_back(int32_t(v));
    }
    t.historyCount = reader.get_bits(13);
    if (!t.historyCount) return false;
    for (uint32_t level = 0; level < levels; ++level) {
        auto rgb = rgbSlice(file, global, level);
        if (rgb.empty() || rgb.size() > UINT32_MAX / 8 || data.size() + rgb.size() / 4 + 3 > UINT32_MAX)
            return false;
        SliceJob job{};
        job.tables = t;
        job.stream = uint32_t(data.size());
        job.byteCount = uint32_t(rgb.size());
        job.widthBlocks = (std::max(1u, width >> level) + 3) / 4;
        job.heightBlocks = (std::max(1u, height >> level) + 3) / 4;
        data.resize(data.size() + (rgb.size() + 3) / 4 + 2);
        std::memcpy(data.data() + job.stream, rgb.data(), rgb.size());
        out.jobs.push_back(job);
    }
    return true;
}
}

bool recoverETC1S(const uint8_t *bytes, size_t length, uint32_t width, uint32_t height,
                  uint32_t levels, SplitETC1S &out, bool specialize, EncodedETC1S *encoded) {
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
    if (!decoder.decode_palettes(ne, ep.data(), uint32_t(ep.size()), ns, sel.data(), uint32_t(sel.size()))) return false;
    if (encoded) {
        bool ok = prepareStreams(*encoded, decoder, tables, file, global, width, height, levels);
        out.tablesMS = elapsed(start);
        return ok;
    }
    if (!decoder.decode_tables(tables.data(), uint32_t(tables.size()))) return false;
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

    writePalette(decoder, out.words + out.endpointOffset, out.words + out.selectorOffset);
    out.tablesMS = elapsed(start);
    for (uint32_t level = 0; level < levels; ++level) {
        auto rgb = rgbSlice(file, global, level);
        if (rgb.empty()) return false;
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
