#pragma once
#include <cstdint>

namespace basist {
class basisu_lowlevel_etc1s_transcoder;
bool decodeStillIndices(basisu_lowlevel_etc1s_transcoder &decoder, uint32_t *dst,
                        uint32_t bx, uint32_t by, const uint8_t *bytes, uint32_t length,
                        uint32_t level, uint32_t width, uint32_t height);
}
