#include "FrameDiagnostics.h"
#include <ktx.h>
#include <array>
#include <chrono>
#include <dispatch/dispatch.h>
#include <cstdio>
#include <cstring>
#include <memory>
#include <vector>

void report_upload(uint32_t slot, bool srgb, const ModelUploadInfo *info) {
    const char *format = info->format == ModelETC2RGB ? "etc2rgb" : (info->format == ModelASTC4x4 ? "astc4x4" : "rgba8");
    const char *converter = info->converter == ModelMetal ? "metal" : (info->converter == ModelLibKTX ? "libktx" : "native");
    if (info->converter == ModelSplitCPU) converter = "split-cpu";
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

namespace {
// Replay only the libktx portion of model_image_with_info on preflighted corpus inputs.
// Each job owns its decoder. The normal-map result is inflated UASTC ready for Metal.
struct CPUImages {
    const ProfileTextureSource *sources;
    std::array<ktxTexture2 *, 3> images{};
    std::array<bool, 3> ready{};

    ~CPUImages() {
        for (auto *image : images) if (image) ktxTexture_Destroy(ktxTexture(image));
    }

    static void prepare(void *context, size_t i) {
        auto &batch = *static_cast<CPUImages *>(context);
        const auto &src = batch.sources[i];
        auto &image = batch.images[i];
        if (ktxTexture2_CreateFromMemory(src.bytes, src.length, KTX_TEXTURE_CREATE_NO_FLAGS, &image) != KTX_SUCCESS) return;
        auto encoding = ktxTexture2_GetColorModel_e(image);
        if (encoding != KHR_DF_MODEL_ETC1S && encoding != KHR_DF_MODEL_UASTC) return;
        bool rgb = ktxTexture2_GetNumComponents(image) == 3;
        if (ktxTexture_LoadImageData(ktxTexture(image), nullptr, 0) != KTX_SUCCESS) return;
        batch.ready[i] = encoding == KHR_DF_MODEL_UASTC ||
            ktxTexture2_TranscodeBasis(image, rgb ? KTX_TTF_ETC1_RGB : KTX_TTF_ASTC_4x4_RGBA, 0) == KTX_SUCCESS;
    }

    double run(bool parallel) {
        auto start = std::chrono::steady_clock::now();
        if (parallel) {
            dispatch_apply_f(images.size(), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), this, prepare);
        } else {
            for (size_t i = 0; i < images.size(); ++i) prepare(this, i);
        }
        return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count();
    }
};
}

bool compare_cpu_images(const ProfileTextureSource sources[3], bool parallelFirst,
                        double *serialMS, double *parallelMS) {
    CPUImages serial{sources}, parallel{sources};
    if (parallelFirst) {
        *parallelMS = parallel.run(true);
        *serialMS = serial.run(false);
    } else {
        *serialMS = serial.run(false);
        *parallelMS = parallel.run(true);
    }
    for (size_t i = 0; i < serial.images.size(); ++i) {
        if (!serial.ready[i] || !parallel.ready[i]) return false;
        auto *a = ktxTexture(serial.images[i]), *b = ktxTexture(parallel.images[i]);
        if (a->numLevels != b->numLevels) return false;
        for (uint32_t mip = 0; mip < a->numLevels; ++mip) {
            size_t oa{}, ob{};
            const size_t bytes = ktxTexture_GetImageSize(a, mip);
            if (ktxTexture_GetImageSize(b, mip) != bytes ||
                ktxTexture_GetImageOffset(a, mip, 0, 0, &oa) != KTX_SUCCESS ||
                ktxTexture_GetImageOffset(b, mip, 0, 0, &ob) != KTX_SUCCESS ||
                oa > a->dataSize || bytes > a->dataSize - oa || ob > b->dataSize || bytes > b->dataSize - ob ||
                std::memcmp(a->pData + oa, b->pData + ob, bytes)) return false;
        }
    }
    return true;
}
