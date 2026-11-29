#pragma once
#include "SliceJob.h"
#include <cstddef>
#include <cstdint>
#include <vector>
#include <sys/mman.h>

struct SplitETC1S {
    // One page-aligned mapping contains the padded index planes and the two lookup tables.
    uint32_t *words{};
    size_t length{}, endpointOffset{}, selectorOffset{}; // offsets in words, length in bytes
    std::vector<size_t> mipOffsets;
    SplitETC1S() = default;
    SplitETC1S(const SplitETC1S &) = delete;
    SplitETC1S &operator=(const SplitETC1S &) = delete;
    ~SplitETC1S() { if (words) munmap(words, length); }

    double tablesMS{}, indicesMS{}, largestMipMS{};
};

struct EncodedETC1S {
    SliceTables tables{};
    std::vector<uint32_t> data;
    std::vector<SliceJob> jobs;
};

// Caller has validated the KTX2 image as a single 2D ETC1S texture with libktx.
bool recoverETC1S(const uint8_t *bytes, size_t length, uint32_t width, uint32_t height,
                  uint32_t levels, SplitETC1S &result, bool specialize, EncodedETC1S *encoded = nullptr);
