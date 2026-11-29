#pragma once
#include "../ModelGPU.h"
#include <vector>

struct OfficialMips {
    std::vector<std::vector<uint8_t>> levels;
    ModelMipSchedule schedule{};
};

void initializeOfficialBasis();
bool transcodeOfficialMips(OfficialMips &out, const ModelTextureSource &src,
                           uint32_t width, uint32_t height, uint32_t levels, bool parallel, bool timed);
