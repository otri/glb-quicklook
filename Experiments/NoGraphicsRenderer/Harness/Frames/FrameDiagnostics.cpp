#include "FrameDiagnostics.h"
#include <ktx.h>
#include <cstdio>
#include <cstring>
#include <memory>
#include <vector>

void report_upload(uint32_t slot, bool srgb, const ModelUploadInfo *info) {
    const char *format = info->format == ModelETC2RGB ? "etc2rgb" : (info->format == ModelASTC4x4 ? "astc4x4" : "rgba8");
    const char *converter = info->converter == ModelMetal ? "metal" : (info->converter == ModelLibKTX ? "libktx" : "native");
    std::printf("image slot=%u converter=%s format=%s_%s levels=%u payload_bytes=%zu staging_bytes=%zu load_ms=%.3f transcode_ms=%.3f stage_ms=%.3f\n",
                slot, converter, format, srgb ? "srgb" : "linear", info->levels, info->payloadBytes, info->stagingBytes,
                info->loadMS, info->transcodeMS, info->stageMS);
}

bool verify_mips(ModelGPU *gpu, uint32_t slot, const uint8_t *source, size_t length, ModelUploadInfo info) {
    ktxTexture2 *image{};
    if (ktxTexture2_CreateFromMemory(source, length, KTX_TEXTURE_CREATE_LOAD_IMAGE_DATA_BIT, &image) != KTX_SUCCESS)
        return false;
    auto destroy = [](ktxTexture2 *p) { ktxTexture_Destroy(ktxTexture(p)); };
    std::unique_ptr<ktxTexture2, decltype(destroy)> owner(image, destroy);
    const auto target = info.format == ModelETC2RGB ? KTX_TTF_ETC1_RGB :
                        (info.format == ModelASTC4x4 ? KTX_TTF_ASTC_4x4_RGBA : KTX_TTF_RGBA32);
    if (ktxTexture2_NeedsTranscoding(image) && ktxTexture2_TranscodeBasis(image, target, 0) != KTX_SUCCESS)
        return false;
    if (image->numLevels != info.levels) return false;
    std::vector<uint8_t> actual;
    for (uint32_t level = 0; level < info.levels; ++level) {
        const size_t size = ktxTexture_GetImageSize(ktxTexture(image), level);
        size_t offset{};
        if (ktxTexture_GetImageOffset(ktxTexture(image), level, 0, 0, &offset) != KTX_SUCCESS ||
            offset > image->dataSize || size > image->dataSize - offset) return false;
        actual.resize(size);
        if (!model_read_mip(gpu, slot, level, actual.data(), size) ||
            std::memcmp(actual.data(), image->pData + offset, size)) {
            std::fprintf(stderr, "Texture %u mip %u differs from reference\n", slot, level);
            return false;
        }
    }
    return true;
}
