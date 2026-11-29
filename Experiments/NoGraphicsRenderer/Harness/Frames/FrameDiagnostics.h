#pragma once
#include "ModelGPU.h"

#ifdef __cplusplus
extern "C" {
#endif
typedef struct {
    const uint8_t *bytes;
    size_t length;
} ProfileTextureSource;
bool compare_cpu_images(const ProfileTextureSource sources[3], bool parallelFirst,
                        double *serialMS, double *parallelMS);
void report_upload(uint32_t slot, bool srgb, const ModelUploadInfo *info);
bool verify_mips(ModelGPU *gpu, uint32_t slot, const uint8_t *source, size_t length, ModelUploadInfo info);
#ifdef __cplusplus
}
#endif
