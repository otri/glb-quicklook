#pragma once
#include "ModelGPU.h"

#ifdef __cplusplus
extern "C" {
#endif
void report_upload(uint32_t slot, bool srgb, const ModelUploadInfo *info);
bool verify_mips(ModelGPU *gpu, uint32_t slot, const uint8_t *source, size_t length, ModelUploadInfo info);
#ifdef __cplusplus
}
#endif
