#include "Split.h"
#include <cstring>

// Synchronous FFI for the corpus probe. Each call starts from the embedded KTX2.
extern "C" int probeIndices(const uint8_t *bytes, size_t length, uint32_t width,
                            uint32_t height, uint32_t levels, bool compare) {
    SplitETC1S reference;
    if (!recoverETC1S(bytes, length, width, height, levels, reference, false)) return 0;
    if (!compare) return 1;
    SplitETC1S specialized;
    return recoverETC1S(bytes, length, width, height, levels, specialized, true) &&
           reference.length == specialized.length && reference.mipOffsets == specialized.mipOffsets &&
           reference.endpointOffset == specialized.endpointOffset &&
           reference.selectorOffset == specialized.selectorOffset &&
           std::memcmp(reference.words, specialized.words, reference.length) == 0;
}
