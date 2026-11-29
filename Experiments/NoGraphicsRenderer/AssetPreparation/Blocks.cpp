// Offline corpus packer. Returned bytes belong to the ktxTexture until blocks_close.
#include <ktx.h>
#include <algorithm>
#include <bit>
#include <cstdint>

extern "C" ktxTexture2 *blocks_open(const uint8_t *bytes, size_t length, uint32_t *info) {
    ktxTexture2 *image = nullptr;
    if (ktxTexture2_CreateFromMemory(bytes, length, KTX_TEXTURE_CREATE_NO_FLAGS, &image) != KTX_SUCCESS)
        return nullptr;
    const bool etc = ktxTexture2_GetColorModel_e(image) == KHR_DF_MODEL_ETC1S &&
                     ktxTexture2_GetNumComponents(image) == 3;
    const uint32_t width = image->baseWidth, height = image->baseHeight;
    if (!width || !height || std::max(width, height) > 16384 || image->numDimensions != 2 ||
        image->numFaces != 1 || image->isArray || !image->numLevels ||
        image->numLevels > std::bit_width(std::max(width, height)) ||
        !ktxTexture2_NeedsTranscoding(image) ||
        ktxTexture_GetDataSizeUncompressed(ktxTexture(image)) > uint64_t(width) * height * 8 + 512 ||
        ktxTexture_LoadImageData(ktxTexture(image), nullptr, 0) != KTX_SUCCESS ||
        ktxTexture2_TranscodeBasis(image, etc ? KTX_TTF_ETC1_RGB : KTX_TTF_ASTC_4x4_RGBA, 0) != KTX_SUCCESS) {
        ktxTexture_Destroy(ktxTexture(image));
        return nullptr;
    }
    info[0] = width;
    info[1] = height;
    info[2] = image->numLevels;
    info[3] = etc ? 8 : 16;
    return image;
}

extern "C" const uint8_t *blocks_mip(ktxTexture2 *image, uint32_t level, size_t length) {
    size_t offset = 0;
    if (ktxTexture_GetImageOffset(ktxTexture(image), level, 0, 0, &offset) != KTX_SUCCESS ||
        length != ktxTexture_GetImageSize(ktxTexture(image), level) ||
        offset > image->dataSize || length > image->dataSize - offset) return nullptr;
    return image->pData + offset;
}

extern "C" void blocks_close(ktxTexture2 *image) { ktxTexture_Destroy(ktxTexture(image)); }

extern "C" bool indices_fit(const void *data, size_t count, size_t stride, size_t vertices) {
    for (size_t i = 0; i < count; ++i) {
        const auto index = stride == 2 ? static_cast<const uint16_t *>(data)[i]
                                       : static_cast<const uint32_t *>(data)[i];
        if (index >= vertices) return false;
    }
    return true;
}
