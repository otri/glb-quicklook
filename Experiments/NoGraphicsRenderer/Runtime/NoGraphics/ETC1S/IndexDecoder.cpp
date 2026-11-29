// Compile Basis in this translation unit so Clang can specialize its full block
// loop for still RGB slices, contiguous index pairs, and a known output format.
#include "IndexDecoder.h"
#include "basisu_transcoder.cpp"

namespace basist {
bool decodeStillIndices(basisu_lowlevel_etc1s_transcoder &decoder, uint32_t *dst,
                        uint32_t bx, uint32_t by, const uint8_t *bytes, uint32_t length,
                        uint32_t level, uint32_t width, uint32_t height) {
    [[clang::always_inline]] return decoder.transcode_slice(dst, bx, by, bytes, length,
        block_format::cIndices, sizeof(*dst), false, false, false, level, width, height, bx);
}
}
