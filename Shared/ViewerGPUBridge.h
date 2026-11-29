#ifndef VIEWER_GPU_BRIDGE_H
#define VIEWER_GPU_BRIDGE_H
#include <stdbool.h>
// The optional renderer has a macOS 26 deployment target. Load it only on supported systems.
bool viewer_load_gpu_library(const char *path);
#endif
