#pragma once
#include <simd/simd.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct ModelGPU ModelGPU;
typedef struct {
    simd_float4 position, normal;
    simd_float2 uv;
} ModelVertex;

typedef struct {
    simd_float4x4 clipFromWorld;
    simd_float4 eye, keyLight, fillLight, baseColor;
    simd_float4 factors; // roughness, metallic, normal scale
    simd_uint4 slots;    // base color, metallic/roughness, normal, diagnostic mode
} ModelMaterial;

#ifdef __cplusplus
extern "C" {
#endif
ModelGPU *model_create(uint32_t width, uint32_t height);
void model_destroy(ModelGPU *gpu);
bool model_geometry(ModelGPU *gpu, const ModelVertex *vertices, uint32_t count,
                    const uint32_t *indices, uint32_t indexCount);
bool model_image(ModelGPU *gpu, uint32_t slot, const uint8_t *bytes, size_t length, bool srgb, bool astc, bool gpuUASTC, bool preferETC);
bool model_draw(ModelGPU *gpu, const ModelMaterial *material, simd_float4 background);
bool model_readback(ModelGPU *gpu, uint8_t *rgba);
#ifdef __cplusplus
}
#endif
