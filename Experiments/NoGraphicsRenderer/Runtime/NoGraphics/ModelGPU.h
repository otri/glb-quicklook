#pragma once
#include <simd/simd.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct ModelGPU ModelGPU;
typedef struct {
    simd_float4 position, normal;
    simd_float2 uv;
    simd_half4 solidColor;
} ModelVertex;

enum { ModelMaxImages = 64 };
enum { ModelSSAO = 1, ModelSoftShadows = 2, ModelFXAA = 4 };
typedef struct {
    simd_float4x4 clipFromWorld;
    simd_float4 eye, keyLight, fillLight, baseColor;
    simd_float4 factors; // roughness, metallic, normal scale
    simd_uint4 slots;    // base color, metallic/roughness, normal, diagnostic mode
    float occlusionStrength;
    uint32_t nearestMipMask, solid, effects;
    simd_float4 spin; // normalized pivot xyz, rotation about Y in radians
    uint32_t alphaMode; // glTF OPAQUE, MASK, BLEND
    float alphaCutoff;
    uint32_t clampMask; // roles 0..3 use bits 0..3 (S) and 4..7 (T); emissive uses bits 8 (S), 9 (T)
    uint32_t separateOcclusionSlot; // slot plus one, zero uses the packed red channel
    simd_float3 emissiveFactor;
    uint32_t emissiveSlot; // slot plus one, zero uses the constant factor
    uint32_t unlit;
    uint32_t doubleSided;
    // Per-role sampler descriptor codes on input, resolved to Metal resource IDs in GPU draw constants.
    uint64_t customSamplers[5];
} ModelMaterial;
enum { ModelTriangles, ModelLines, ModelPoints };
typedef struct { ModelMaterial material; uint32_t count, topology; } ModelPart;

typedef enum { ModelRGBA8, ModelASTC4x4, ModelETC2RGB } ModelImageFormat;
typedef enum { ModelNative, ModelLibKTX, ModelMetal, ModelSplitCPU } ModelConverter;
typedef struct {
    ModelImageFormat format;
    ModelConverter converter;
    uint32_t levels;
    size_t payloadBytes, stagingBytes;
    double loadMS, transcodeMS, stageMS;
    // Subintervals of loadMS and stageMS, followed by libktx teardown.
    double inspectMS, imageDataMS, layoutMS, allocateMS, copyMS, descriptorMS, destroyMS;
    uint32_t width, height, sourceColorModel, supercompression;
} ModelUploadInfo;
typedef struct {
    double computeMS, uploadMS, drawMS;
} ModelDrawTimes;

#ifdef __cplusplus
extern "C" {
#endif
ModelGPU *model_create(uint32_t width, uint32_t height);
// Render into a BGRA IOSurface. The completed frame can be retained by Core Animation.
ModelGPU *model_create_presenter(void);
bool model_draw_surface(ModelGPU *gpu, const ModelMaterial *material, simd_float4 background, void *surface);
// Drop the completed scene while retaining pipelines, queue and render targets.
bool model_clear_scene(ModelGPU *gpu);
void model_destroy(ModelGPU *gpu);
bool model_set_parts(ModelGPU *gpu, const ModelPart *parts, uint32_t count);
bool model_geometry(ModelGPU *gpu, const ModelVertex *vertices, uint32_t count,
                    const uint32_t *indices, uint32_t indexCount);
typedef struct { simd_float2 metallicRoughness, normal, occlusion, emissive; } ModelExtraUV;
bool model_geometry_with_uvs(ModelGPU *gpu, const ModelVertex *vertices, uint32_t count,
                             const uint32_t *indices, uint32_t indexCount, const ModelExtraUV *extraUV);
bool model_geometry_with_attributes(ModelGPU *gpu, const ModelVertex *vertices, uint32_t count,
                                    const uint32_t *indices, uint32_t indexCount, const ModelExtraUV *extraUV,
                                    const simd_float4 *tangents);
// The mapped bytes are valid until scene reset or destruction.
const uint8_t *model_map_file(ModelGPU *gpu, const char *path, size_t length);
typedef struct {
    size_t position, normal, uv, indices;
    uint32_t stride, vertexCount, indexBytes, indexCount;
    simd_float4 scale, translation;
} ModelMappedGeometry;
bool model_bind_mapped(ModelGPU *gpu, const ModelMappedGeometry *geometry);
bool model_image(ModelGPU *gpu, uint32_t slot, const uint8_t *bytes, size_t length, bool srgb, bool astc, bool gpuUASTC, bool preferETC);
bool model_draw(ModelGPU *gpu, const ModelMaterial *material, simd_float4 background);
// Batch preparation for independent embedded textures. GPU resource creation stays on the calling thread.
typedef enum { ModelBatchLibKTX, ModelBatchSplitCPU, ModelBatchSplitMetal, ModelBatchStillIndicesMetal,
               ModelEntropyPerTexture, ModelEntropyWithinModel, ModelOfficialSerialMips, ModelOfficialParallelMips } ModelBatchMode;
// discardAlpha opts in to RGB for an ETC1S map whose alpha has no material semantics.
typedef struct { const uint8_t *bytes; size_t length; bool srgb, discardAlpha, raster; } ModelTextureSource;
typedef struct {
    bool sampled;
    int ownerStartCPU, ownerEndCPU, helperStartCPU, helperEndCPU;
    double helperMinusOwnerMS;
} ModelMipSchedule;
typedef struct {
    ModelMipSchedule schedule;
    ModelUploadInfo upload;
    double tablesMS, indicesMS, largestMipMS;
} ModelTextureTiming;
bool model_batch_available(ModelBatchMode mode);
// Source pointers stay borrowed through return. Slots [0,count) must be empty. Clear the scene after failure.
bool model_image_batch(ModelGPU *gpu, const ModelTextureSource *sources, uint32_t count,
                       ModelBatchMode mode, ModelTextureTiming *timings);
// Optional instrumentation for clients that collect upload and GPU timings.
bool model_image_with_info(ModelGPU *gpu, uint32_t slot, const uint8_t *bytes, size_t length,
                           bool srgb, bool astc, bool gpuUASTC, bool preferETC, ModelUploadInfo *info);
bool model_draw_with_timestamps(ModelGPU *gpu, const ModelMaterial *material, simd_float4 background);
// Separate diagnostic draw bracketing ETC1S pack dispatches only. Returns after GPU completion.
bool model_draw_measuring_etc_pack(ModelGPU *gpu, const ModelMaterial *material, simd_float4 background, double *packMS);
bool model_draw_times(ModelGPU *gpu, ModelDrawTimes *times);
// Copy one uploaded mip in its native pixel format. Length must equal its encoded size.
bool model_read_mip(ModelGPU *gpu, uint32_t slot, uint32_t level, uint8_t *bytes, size_t length);
bool model_readback(ModelGPU *gpu, uint8_t *rgba);
#ifdef __cplusplus
}
#endif
