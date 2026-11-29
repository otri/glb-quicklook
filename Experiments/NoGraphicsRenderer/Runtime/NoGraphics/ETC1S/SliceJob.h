// Layout shared by the host command encoder and Metal kernel.
#pragma once
#ifdef __METAL_VERSION__
#define ETC_DEVICE device
#else
#include <cstdint>
#define ETC_DEVICE
#endif

struct SliceTables {
    uint32_t lookup[4], tree[4];
    uint32_t endpoints, selectors, endpointCount, selectorCount, historyCount;
};

struct SliceJob {
    ETC_DEVICE const uint32_t *data;
    ETC_DEVICE uint32_t *output;
    SliceTables tables;
    uint32_t stream, byteCount, widthBlocks, heightBlocks, success;
};
#undef ETC_DEVICE
#ifndef __METAL_VERSION__
static_assert(sizeof(SliceJob) == 88);
#endif
