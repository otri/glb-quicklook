#include "ViewerGPUBridge.h"
#include "ModelGPU.h"
#include <dlfcn.h>
#include <pthread.h>

// Use the declarations from ModelGPU.h for the signatures on both sides of the dylib boundary.
static __typeof__(&model_create_presenter) createPresenter;
static __typeof__(&model_destroy) destroyModel;
static __typeof__(&model_geometry) uploadGeometry;
static __typeof__(&model_image_batch) uploadImages;
static __typeof__(&model_draw) drawModel;

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static void *library;

bool viewer_load_gpu_library(const char *path) {
    pthread_mutex_lock(&lock);
    if (!library) {
        void *handle = dlopen(path, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST);
        if (handle) {
            createPresenter = dlsym(handle, "model_create_presenter");
            destroyModel = dlsym(handle, "model_destroy");
            uploadGeometry = dlsym(handle, "model_geometry");
            uploadImages = dlsym(handle, "model_image_batch");
            drawModel = dlsym(handle, "model_draw");
            if (createPresenter && destroyModel && uploadGeometry && uploadImages && drawModel) {
                library = handle;
            } else {
                dlclose(handle);
            }
        }
    }
    bool ready = library != NULL;
    pthread_mutex_unlock(&lock);
    return ready;
}

ModelGPU *model_create_presenter(void *layer) { return createPresenter(layer); }
void model_destroy(ModelGPU *gpu) { destroyModel(gpu); }
bool model_geometry(ModelGPU *gpu, const ModelVertex *v, uint32_t n, const uint32_t *i, uint32_t count) {
    return uploadGeometry(gpu, v, n, i, count);
}
bool model_image_batch(ModelGPU *gpu, const ModelTextureSource *sources, uint32_t count, ModelBatchMode mode, ModelTextureTiming *times) {
    return uploadImages(gpu, sources, count, mode, times);
}
bool model_draw(ModelGPU *gpu, const ModelMaterial *material, simd_float4 background) {
    return drawModel(gpu, material, background);
}
