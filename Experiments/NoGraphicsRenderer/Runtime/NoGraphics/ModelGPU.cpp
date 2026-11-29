#include "ModelGPU.h"
#include "model_shader.h"
#include "ETC1S/Split.h"
#include "ETC1S/OfficialMips.h"
#include <dispatch/dispatch.h>
#include <NoGraphicsAPI/NoGraphicsAPI.hpp>
#include <ktx.h>
#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cstring>
#include <memory>
#include <mutex>
#include <atomic>
#include <vector>

namespace gpu {
GpuHeap map_file(Device *, const char *, size_t);
GpuHeap import_mapping(Device *, void *, size_t);
void release_mapping(GpuHeap);
}

namespace {
constexpr auto sampleUsage = gpu::TextureUsage::sampled | gpu::TextureUsage::transfer_destination |
                             gpu::TextureUsage::transfer_source;
struct Image {
    gpu::TextureHeap heap{};
    gpu::Texture *texture{};
    gpu::GpuHeap staging{}, computeRoot{}, indicesAndTables{};
    gpu::PSO *converter{};
    bool uploaded{};
    uint32_t blockCount{};
    struct Mip { size_t offset, size, pitch; };
    std::vector<Mip> mips;

    bool allocate(gpu::Device *device, const gpu::TextureDesc &desc) {
        auto size = gpu::get_texture_size_align(device, desc);
        if (!size.size) return false;
        heap = gpu::create_texture_heap(device, size.size);
        if (heap.owner) texture = gpu::create_texture(device, desc, heap, 0);
        return texture != nullptr;
    }
    void release() {
        gpu::destroy_texture(texture);
        gpu::destroy_texture_heap(heap);
        gpu::destroy_gpu_heap(staging);
        gpu::destroy_gpu_heap(computeRoot);
        gpu::release_mapping(indicesAndTables);
    }
};

struct Draw { ModelMaterial material; void *vertices, *normals, *uv; uint32_t stride; simd_float4 scale, translation; };
static_assert(sizeof(ModelVertex) == 48 && offsetof(Draw, vertices) == 160);
bool ktxOK(KTX_error_code error) {
    return error == KTX_SUCCESS;
}
}

struct ModelGPU {
    gpu::Device *device{};
    gpu::CommandPool *pool{};
    gpu::TimelineSemaphore *timeline{};
    gpu::TextureDescriptorHeap *descriptors{};
    gpu::RenderView *colorView{}, *depthView{};
    gpu::PSO *pipeline{}, *compute{}, *packETC{}, *entropy{};
    gpu::GpuHeap entropyJobs{};
    std::vector<uint32_t> entropyDispatchSizes;
    uint32_t entropyJobCount{};
    gpu::GpuHeap vertices{}, indices{}, root{};
    gpu::GpuHeap file{};
    Draw draw{};
    gpu::GpuRange indexRange{};
    gpu::IndexType indexType{};
    uint32_t width{}, height{}, indexCount{};
    uint64_t serial{};
    std::array<uint64, 4> timestamps{};
    bool hasTimestamps{}, presents{};
    gpu::PSO *shadow{};
    Image color, depth;
    std::array<Image, 3> images;

    ~ModelGPU() {
        gpu::destroy_command_pool(pool);
        gpu::destroy_timeline_semaphore(timeline);
        gpu::destroy_pso(pipeline);
        gpu::destroy_pso(shadow);
        gpu::destroy_pso(compute);
        gpu::destroy_pso(packETC);
        gpu::destroy_pso(entropy);
        gpu::destroy_gpu_heap(entropyJobs);
        gpu::destroy_texture_descriptor_heap(descriptors);
        gpu::destroy_render_view(colorView);
        gpu::destroy_render_view(depthView);
        color.release();
        depth.release();
        for (auto &image : images) image.release();
        for (auto heap : {vertices, indices, root}) gpu::destroy_gpu_heap(heap);
        gpu::release_mapping(file);
        gpu::destroy_device(device);
    }
    void complete(gpu::CommandBuffer *cmd, bool present = false) {
        gpu::end_commands(cmd);
        gpu::TimelinePoint done{timeline, ++serial};
        const gpu::SubmitDesc submission{.commands = {&cmd, 1}, .completion = done};
        if (present) gpu::submit_and_present(device, submission);
        else gpu::submit(device, submission);
        gpu::wait_timeline(done);
    }
};

static ModelGPU *createModel(uint32_t width, uint32_t height, void *layer) {
    auto g = std::make_unique<ModelGPU>();
    g->presents = layer != nullptr;
    g->device = gpu::create_device({.window = layer, .swapchain_format = gpu::Format::bgra8_srgb}).device;
    if (!g->device) return nullptr;
    g->width = width;
    g->height = height;
    const gpu::uint32x3 extent{width, height, 1};
    const auto colorFormat = layer ? gpu::Format::bgra8_srgb : gpu::Format::rgba8_srgb;
    const auto depthFormat = gpu::Format::d32_float;
    if (!layer && (!g->color.allocate(g->device, {.extent = extent, .format = colorFormat, .usage =
            gpu::TextureUsage::color_attachment | gpu::TextureUsage::transfer_source}) ||
        !g->depth.allocate(g->device, {.extent = extent, .format = depthFormat, .usage =
            gpu::TextureUsage::depth_stencil_attachment}))) return nullptr;
    if (!layer) {
        g->colorView = gpu::create_render_view(g->color.texture);
        g->depthView = gpu::create_render_view(g->depth.texture);
    }
    g->descriptors = gpu::create_texture_descriptor_heap(g->device, g->images.size());
    g->pool = gpu::create_command_pool(g->device);
    g->timeline = gpu::create_timeline_semaphore(g->device);
    g->root = gpu::create_gpu_heap(g->device, sizeof(Draw));
    const gpu::ByteSpan library{model_shader, model_shader_len};
    const gpu::ColorTargetDesc color{.format = colorFormat};
    g->pipeline = gpu::create_graphics_pso(g->device, {.vertex = {library, "modelVertex"},
        .fragment = {library, "modelFragment"}, .color_targets = {color}, .depth_format = depthFormat});
    if (layer) {
        g->shadow = gpu::create_graphics_pso(g->device, {.vertex = {library, "shadowVertex"},
            .fragment = {library, "shadowFragment"}, .color_targets = {color}, .depth_format = depthFormat});
        if (!g->shadow) return nullptr;
    }
    if ((!layer && (!g->colorView || !g->depthView)) || !g->descriptors || !g->pool ||
        !g->timeline || !g->root.range.cpu || !g->pipeline) return nullptr;
    return g.release();
}

ModelGPU *model_create(uint32_t width, uint32_t height) {
    return createModel(width, height, nullptr);
}

ModelGPU *model_create_presenter(void *metalLayer) {
    return metalLayer ? createModel(0, 0, metalLayer) : nullptr;
}

static bool resizeDepth(ModelGPU *g, gpu::uint32x2 size) {
    if (!size.x || !size.y) return false;
    if (size.x == g->width && size.y == g->height) return true;
    Image depth;
    if (!depth.allocate(g->device, {.extent = {size.x, size.y, 1}, .format = gpu::Format::d32_float,
                                    .usage = gpu::TextureUsage::depth_stencil_attachment})) {
        depth.release();
        return false;
    }
    auto view = gpu::create_render_view(depth.texture);
    if (!view) { depth.release(); return false; }
    gpu::destroy_render_view(g->depthView);
    g->depth.release();
    g->depth = std::move(depth);
    g->depthView = view;
    g->width = size.x;
    g->height = size.y;
    return true;
}

bool model_clear_scene(ModelGPU *g) {
    gpu::reset_command_pool(g->pool);
    gpu::destroy_gpu_heap(g->entropyJobs);
    g->entropyJobs = {};
    g->entropyDispatchSizes.clear();
    g->entropyJobCount = 0;
    gpu::destroy_texture_descriptor_heap(g->descriptors);
    for (auto &image : g->images) {
        image.release();
        image = {};
    }
    gpu::destroy_gpu_heap(g->vertices);
    gpu::destroy_gpu_heap(g->indices);
    gpu::release_mapping(g->file);
    g->file = {};
    g->draw = {};
    g->indexRange = {};
    g->vertices = {};
    g->indices = {};
    g->indexCount = 0;
    g->hasTimestamps = false;
    g->descriptors = gpu::create_texture_descriptor_heap(g->device, g->images.size());
    return g->descriptors != nullptr;
}

void model_destroy(ModelGPU *g) { delete g; }

bool model_geometry(ModelGPU *g, const ModelVertex *vertices, uint32_t count,
                    const uint32_t *indices, uint32_t indexCount) {
    if (g->file.owner || g->vertices.owner || g->indices.owner) return false;
    g->indexCount = indexCount;
    g->vertices = gpu::create_gpu_heap(g->device, sizeof(*vertices) * count);
    g->indices = gpu::create_gpu_heap(g->device, sizeof(*indices) * indexCount);
    if (!g->vertices.range.cpu || !g->indices.range.cpu) return false;
    g->draw.vertices = g->vertices.range.gpu;
    g->indexRange = gpu::gpu_range(g->indices);
    g->indexType = gpu::IndexType::uint32;
    std::memcpy(g->vertices.range.cpu, vertices, g->vertices.range.size);
    std::memcpy(g->indices.range.cpu, indices, g->indices.range.size);
    return true;
}

const uint8_t *model_map_file(ModelGPU *g, const char *path, size_t length) {
    if (g->file.owner || g->vertices.owner || g->indices.owner) return nullptr;
    g->file = gpu::map_file(g->device, path, length);
    return reinterpret_cast<const uint8_t *>(g->file.range.cpu);
}

bool model_bind_mapped(ModelGPU *g, const ModelMappedGeometry *m) {
    const auto file = g->file.range;
    if (!file.cpu || !m->vertexCount || !m->indexCount || m->indexCount % 3 ||
        m->stride < 12 || m->stride % 4 || (m->indexBytes != 2 && m->indexBytes != 4)) return false;
    const size_t last = size_t(m->vertexCount - 1) * m->stride;
    auto fits = [&](size_t offset, size_t bytes) {
        return offset % 4 == 0 && offset <= file.size && bytes <= file.size - offset;
    };
    const size_t indexLength = size_t(m->indexCount) * m->indexBytes;
    if (!fits(m->position, last + 12) || !fits(m->normal, last + 12) ||
        !fits(m->uv, last + 8) || !fits(m->indices, indexLength)) return false;
    auto validIndices = [&]<typename Index>() {
        for (uint32_t i = 0; i < m->indexCount; ++i) {
            Index index;
            std::memcpy(&index, file.cpu + m->indices + size_t(i) * sizeof(Index), sizeof(Index));
            if (index >= m->vertexCount) return false;
        }
        return true;
    };
    if (m->indexBytes == 2 ? !validIndices.operator()<uint16_t>() : !validIndices.operator()<uint32_t>()) return false;
    g->draw = {{}, file.gpu + m->position, file.gpu + m->normal, file.gpu + m->uv,
               m->stride, m->scale, m->translation};
    g->indexCount = m->indexCount;
    g->indexRange = {file.gpu + m->indices, indexLength};
    g->indexType = m->indexBytes == 2 ? gpu::IndexType::uint16 : gpu::IndexType::uint32;
    return true;
}

bool model_image(ModelGPU *g, uint32_t slot, const uint8_t *bytes, size_t length, bool srgb, bool astc, bool gpuUASTC, bool preferETC) {
    return model_image_with_info(g, slot, bytes, length, srgb, astc, gpuUASTC, preferETC, nullptr);
}

namespace {
using Clock = std::chrono::steady_clock;
using Milliseconds = std::chrono::duration<double, std::milli>;
struct PreparedImage {
    ktxTexture2 *raw{};
    OfficialMips official;
    SplitETC1S split;
    EncodedETC1S encoded;
    gpu::Format format{};
    bool compute{}, metalPack{};
    ModelUploadInfo info{};

    ~PreparedImage() { if (raw) ktxTexture_Destroy(ktxTexture(raw)); }
};

// The bundled libktx lazily initializes process-global transcoder tables on the first call.
bool transcodeBasis(ktxTexture2 *texture, ktx_transcode_fmt_e target) {
    initializeOfficialBasis();
    static std::mutex lock;
    static std::atomic<bool> ready{false};
    if (!ready.load(std::memory_order_acquire)) {
        std::unique_lock guard(lock);
        if (!ready.load(std::memory_order_relaxed)) {
            bool ok = ktxOK(ktxTexture2_TranscodeBasis(texture, target, 0));
            if (ok) ready.store(true, std::memory_order_release);
            return ok;
        }
    }
    return ktxOK(ktxTexture2_TranscodeBasis(texture, target, 0));
}

bool prepareImage(PreparedImage &p, const ModelTextureSource &src, bool astc, bool gpuUASTC,
                  bool preferETC, ModelBatchMode mode, bool timed) {
    const auto *bytes = src.bytes;
    const auto length = src.length;
    const bool srgb = src.srgb;
    auto stamp = [timed] { return timed ? Clock::now() : Clock::time_point{}; };
    auto start = stamp();
    auto &raw = p.raw;
    if (!ktxOK(ktxTexture2_CreateFromMemory(bytes, length, KTX_TEXTURE_CREATE_NO_FLAGS, &raw))) return false;
    if (raw->numDimensions != 2 || raw->isArray || raw->numFaces != 1 ||
        !raw->baseWidth || !raw->baseHeight || raw->baseWidth > 16384 || raw->baseHeight > 16384 ||
        !raw->numLevels || raw->numLevels > std::bit_width(std::max(raw->baseWidth, raw->baseHeight))) return false;
    bool transcode = ktxTexture2_NeedsTranscoding(raw);
    const auto encoding = ktxTexture2_GetColorModel_e(raw);
    const bool compute = gpuUASTC && transcode && encoding == KHR_DF_MODEL_UASTC;
    const bool basisLZ = transcode && encoding == KHR_DF_MODEL_ETC1S;
    const auto components = basisLZ ? ktxTexture2_GetNumComponents(raw) : 0;
    const bool etc = preferETC && basisLZ && (components == 3 || (src.discardAlpha && components == 4));
    if (!transcode) {
        // Native Vulkan RGBA8 and ASTC 4x4 payloads can be staged directly.
        bool nativeASTC = raw->vkFormat == 157 || raw->vkFormat == 158;
        bool nativeRGBA = raw->vkFormat == 37 || raw->vkFormat == 43;
        if (astc ? !nativeASTC : !nativeRGBA) return false;
    }
    auto format = astc ? (srgb ? gpu::Format::astc_4x4_srgb : gpu::Format::astc_4x4_unorm)
                       : (srgb ? gpu::Format::rgba8_srgb : gpu::Format::rgba8_unorm);
    if (etc) format = srgb ? gpu::Format::etc2_rgb8_srgb : gpu::Format::etc2_rgb8_unorm;

    // Bound the optional inflation before libktx allocates the destination.
    // Allow every mip and alignment padding even for very small images.
    size_t inflatedLimit = 0;
    for (uint32_t i = 0; i < raw->numLevels; ++i) {
        size_t w = std::max(1u, raw->baseWidth >> i), h = std::max(1u, raw->baseHeight >> i);
        inflatedLimit += std::max(w * h * 4, ((w + 3) / 4) * ((h + 3) / 4) * 16) + 16;
    }
    if (ktxTexture_GetDataSizeUncompressed(ktxTexture(raw)) > inflatedLimit) return false;
    const auto scheme = raw->supercompressionScheme;
    const auto inspected = stamp();
    const bool officialMips = etc && (mode == ModelOfficialSerialMips || mode == ModelOfficialParallelMips);
    const bool split = etc && mode != ModelBatchLibKTX && !officialMips;
    if (!split && !officialMips && !ktxOK(ktxTexture_LoadImageData(ktxTexture(raw), nullptr, 0))) return false;
    auto loaded = stamp();
    auto target = etc ? KTX_TTF_ETC1_RGB : (astc ? KTX_TTF_ASTC_4x4_RGBA : KTX_TTF_RGBA32);
    if (officialMips) {
        if (!transcodeOfficialMips(p.official, src, raw->baseWidth, raw->baseHeight, raw->numLevels,
                                   mode == ModelOfficialParallelMips, timed)) return false;
    } else if (split) {
#if MODEL_SPLIT_ETC1S
        if (!recoverETC1S(bytes, length, raw->baseWidth, raw->baseHeight, raw->numLevels, p.split,
                          mode == ModelBatchStillIndicesMetal,
                          (mode == ModelEntropyPerTexture || mode == ModelEntropyWithinModel) ? &p.encoded : nullptr)) return false;
#else
        return false;
#endif
    } else if (transcode && !compute && !transcodeBasis(raw, target)) return false;
    p.compute = compute;
    p.format = format;
    p.metalPack = split && (mode == ModelBatchSplitMetal || mode == ModelBatchStillIndicesMetal);
    p.info.format = etc ? ModelETC2RGB : (astc ? ModelASTC4x4 : ModelRGBA8);
    if (compute || p.metalPack || !p.encoded.jobs.empty()) p.info.converter = ModelMetal;
    else if (split) p.info.converter = ModelSplitCPU;
    else p.info.converter = transcode ? ModelLibKTX : ModelNative;
    p.info.width = raw->baseWidth;
    p.info.height = raw->baseHeight;
    p.info.levels = raw->numLevels;
    p.info.sourceColorModel = uint32_t(encoding);
    p.info.supercompression = uint32_t(scheme);
    if (timed) {
        p.info.inspectMS = Milliseconds(inspected-start).count();
        p.info.imageDataMS = Milliseconds(loaded-inspected).count();
        p.info.loadMS = Milliseconds(loaded-start).count();
        p.info.transcodeMS = Milliseconds(stamp()-loaded).count();
    }
    return true;
}

bool stageImage(ModelGPU *g, uint32_t slot, PreparedImage &p, ModelUploadInfo *info) {
    Image &image = g->images[slot];
    if (image.texture || !gpu::supports_texture_format(g->device, p.format, sampleUsage)) return false;
    const bool entropy = !p.encoded.jobs.empty();
    const bool compute = p.compute, split = p.split.words != nullptr || entropy;
    const bool externalBlocks = split || !p.official.levels.empty();
    const auto format = p.format;
    auto raw = p.raw;
    auto stamp = [info] { return info ? Clock::now() : Clock::time_point{}; };
    const auto transcoded = stamp();
    const auto layout = gpu::get_texture_format_info(format);
    size_t total = 0, payload = 0;
    for (uint32_t level = 0; level < raw->numLevels; ++level) {
        const size_t pitch = (compute || externalBlocks) ? ((std::max(1u, raw->baseWidth >> level) + 3) / 4) * layout.bytes_per_block
                                     : ktxTexture_GetRowPitch(ktxTexture(raw), level);
        const size_t size = externalBlocks ? pitch * ((std::max(1u, raw->baseHeight >> level) + 3) / 4) : ktxTexture_GetImageSize(ktxTexture(raw), level);
        const size_t w = std::max(1u, raw->baseWidth >> level), h = std::max(1u, raw->baseHeight >> level);
        const size_t block = layout.block_extent.x;
        if (pitch != ((w + block - 1) / block) * layout.bytes_per_block ||
            size != pitch * ((h + block - 1) / block)) return false;
        total = (total + 255) & ~size_t(255);
        image.mips.push_back({total, size, pitch});
        total += size;
        payload += size;
    }
    const auto laidOut = stamp();
    image.staging = gpu::create_gpu_heap(g->device, total);
    if (!image.staging.range.cpu || !image.allocate(g->device, {.extent = {raw->baseWidth, raw->baseHeight, 1},
        .mip_levels = raw->numLevels, .format = format, .usage = sampleUsage})) return false;
    const auto allocated = stamp();
    // The compute dispatch spans the whole staging buffer, including mip alignment gaps.
    if (compute) {
        size_t previousEnd = 0;
        for (auto mip : image.mips) {
            std::memset(image.staging.range.cpu + previousEnd, 0, mip.offset - previousEnd);
            previousEnd = mip.offset + mip.size;
        }
    }
    if (entropy) {
        if (!g->entropy) g->entropy = gpu::create_compute_pso(g->device,
            {{model_shader, model_shader_len}, "decodeETC1SSlices", {32, 1, 1}});
        size_t bytes = p.encoded.data.size() * sizeof(uint32_t);
        image.computeRoot = gpu::create_gpu_heap(g->device, bytes);
        if (!g->entropy || !image.computeRoot.range.cpu) return false;
        std::memcpy(image.computeRoot.range.cpu, p.encoded.data.data(), bytes);
        for (size_t i = 0; i < p.encoded.jobs.size(); ++i) {
            auto &job = p.encoded.jobs[i];
            job.data = reinterpret_cast<const uint32_t *>(image.computeRoot.range.gpu);
            job.output = reinterpret_cast<uint32_t *>(image.staging.range.gpu + image.mips[i].offset);
        }
    }
    struct ETCBatch { void *output, *indices, *endpoints, *selectors; uint32_t count; };
    if (p.metalPack) {
        if (p.split.endpointOffset != total / 8) return false;
        image.indicesAndTables = gpu::import_mapping(g->device, p.split.words, p.split.length);
        if (!image.indicesAndTables.owner) return false;
        p.split.words = nullptr; // Metal now owns the pages populated by the CPU decoder.
        auto range = image.indicesAndTables.range;
        if (!g->packETC) g->packETC = gpu::create_compute_pso(g->device,
            {{model_shader, model_shader_len}, "packETC1S", {64, 1, 1}});
        const ETCBatch batch{image.staging.range.gpu, range.gpu, range.gpu + p.split.endpointOffset * 4,
                             range.gpu + p.split.selectorOffset * 4, uint32_t(total / 8)};
        image.computeRoot = gpu::create_gpu_heap(g->device, sizeof(batch));
        if (!g->packETC || !image.computeRoot.range.cpu) return false;
        std::memcpy(image.computeRoot.range.cpu, &batch, sizeof(batch));
        image.converter = g->packETC;
        image.blockCount = batch.count;
    }
    for (uint32_t level = 0; level < raw->numLevels; ++level) {
        if (entropy) continue;
        if (!p.official.levels.empty()) {
            const auto &mip = image.mips[level];
            const auto &bytes = p.official.levels[level];
            if (bytes.size() != mip.size) return false;
            std::memcpy(image.staging.range.cpu + mip.offset, bytes.data(), mip.size);
            continue;
        }
        if (split) {
            const auto &mip = image.mips[level];
            if (p.split.mipOffsets[level] != mip.offset / 8) return false;
            if (!p.metalPack) {
                const auto *indices = p.split.words + p.split.mipOffsets[level];
                auto *dest = reinterpret_cast<uint32_t *>(image.staging.range.cpu + mip.offset);
                for (size_t block = 0; block < mip.size / 8; ++block) {
                    uint32_t pair = indices[block];
                    *dest++ = p.split.words[p.split.endpointOffset + (pair & 65535)];
                    *dest++ = p.split.words[p.split.selectorOffset + (pair >> 16)];
                }
            }
            continue;
        }
        size_t offset{};
        const auto &mip = image.mips[level];
        if (!ktxOK(ktxTexture_GetImageOffset(ktxTexture(raw), level, 0, 0, &offset)) ||
            offset > raw->dataSize || mip.size > raw->dataSize - offset) return false;
        std::memcpy(image.staging.range.cpu + mip.offset, raw->pData + offset, mip.size);
    }
    const auto copied = stamp();
    if (compute) {
        if (!g->compute) g->compute = gpu::create_compute_pso(g->device,
            {{model_shader, model_shader_len}, "convertUASTC", {64, 1, 1}});
        struct BlockBatch { void *blocks; uint32_t count; };
        const BlockBatch batch{image.staging.range.gpu, static_cast<uint32_t>(total / 16)};
        image.computeRoot = gpu::create_gpu_heap(g->device, sizeof(batch));
        if (!g->compute || !image.computeRoot.range.cpu) return false;
        std::memcpy(image.computeRoot.range.cpu, &batch, sizeof(batch));
        image.converter = g->compute;
        image.blockCount = batch.count;
    }
    gpu::write_texture_descriptor(g->descriptors, slot, image.texture, gpu::TextureDescriptorType::sampled);
    if (info) {
        const auto staged = stamp();
        *info = p.info;
        info->payloadBytes = payload;
        info->stagingBytes = total;
        info->stageMS = Milliseconds(staged-transcoded).count();
        info->layoutMS = Milliseconds(laidOut-transcoded).count();
        info->allocateMS = Milliseconds(allocated-laidOut).count();
        info->copyMS = Milliseconds(copied-allocated).count();
        info->descriptorMS = Milliseconds(staged-copied).count();
        ktxTexture_Destroy(ktxTexture(p.raw));
        p.raw = nullptr;
        info->destroyMS = Milliseconds(stamp()-staged).count();
    }
    return true;
}
}

bool model_image_with_info(ModelGPU *g, uint32_t slot, const uint8_t *bytes, size_t length, bool srgb,
                           bool astc, bool gpuUASTC, bool preferETC, ModelUploadInfo *info) {
    PreparedImage image;
    return slot < g->images.size() && !g->images[slot].texture &&
           prepareImage(image, {bytes,length,srgb,false}, astc, gpuUASTC, preferETC, ModelBatchLibKTX, info != nullptr) &&
           stageImage(g, slot, image, info);
}

bool model_batch_available(ModelBatchMode mode) {
    if (mode == ModelBatchLibKTX || mode == ModelOfficialSerialMips || mode == ModelOfficialParallelMips) return true;
#if MODEL_SPLIT_ETC1S
    return mode == ModelBatchSplitCPU || mode == ModelBatchSplitMetal || mode == ModelBatchStillIndicesMetal ||
           mode == ModelEntropyPerTexture || mode == ModelEntropyWithinModel;
#else
    return false;
#endif
}

bool model_image_batch(ModelGPU *g, const ModelTextureSource *sources, uint32_t count,
                       ModelBatchMode mode, ModelTextureTiming *timings) {
    if (!g || !sources || !count || count > g->images.size() || !model_batch_available(mode)) return false;
    for (uint32_t i = 0; i < count; ++i)
        if (g->images[i].texture || !sources[i].bytes || sources[i].length < 80) return false;
    struct Work {
        const ModelTextureSource *sources;
        ModelBatchMode mode;
        bool timed;
        std::array<PreparedImage, 3> prepared{};
        std::array<bool, 3> ok{};
    } work{sources,mode,timings != nullptr};
    dispatch_apply_f(count, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), &work,
        [](void *context, size_t i) {
            auto &w = *static_cast<Work *>(context);
            w.ok[i] = prepareImage(w.prepared[i], w.sources[i], true, true, true, w.mode, w.timed);
        });
    for (uint32_t i = 0; i < count; ++i) if (!work.ok[i]) return false;
    for (uint32_t i = 0; i < count; ++i) {
        auto &p = work.prepared[i];
        if (!stageImage(g, i, p, timings ? &timings[i].upload : nullptr)) return false;
        if (timings) {
            timings[i].schedule = p.official.schedule;
            timings[i].tablesMS = p.split.tablesMS;
            timings[i].indicesMS = p.split.indicesMS;
            timings[i].largestMipMS = p.split.largestMipMS;
        }
    }
    std::vector<SliceJob> jobs;
    std::vector<uint32_t> sizes;
    for (const auto &p : work.prepared) {
        if (p.encoded.jobs.empty()) continue;
        sizes.push_back(uint32_t(p.encoded.jobs.size()));
        jobs.insert(jobs.end(), p.encoded.jobs.begin(), p.encoded.jobs.end());
    }
    if (!jobs.empty()) {
        size_t bytes = jobs.size() * sizeof(SliceJob);
        g->entropyJobs = gpu::create_gpu_heap(g->device, bytes);
        if (!g->entropyJobs.range.cpu) return false;
        std::memcpy(g->entropyJobs.range.cpu, jobs.data(), bytes);
        if (mode == ModelEntropyWithinModel) sizes = {uint32_t(jobs.size())};
        g->entropyDispatchSizes = std::move(sizes);
        g->entropyJobCount = uint32_t(jobs.size());
    }
    return true;
}

static bool drawModel(ModelGPU *g, const ModelMaterial *material, simd_float4 background, bool timestamp, double *packMS = nullptr) {
    g->hasTimestamps = false;
    if (!g->indexCount) return false;
    g->draw.material = *material;
    std::memcpy(g->root.range.cpu, &g->draw, sizeof(Draw));
    if (g->presents && !resizeDepth(g, gpu::get_drawable_extent(g->device))) return false;
    gpu::reset_command_pool(g->pool);
    auto *cmd = gpu::begin_commands(g->pool);
    if (!cmd) return false;
    auto colorView = g->colorView;
    if (g->presents) {
        const auto frame = gpu::acquire(cmd);
        if (!frame.render_view) { gpu::end_commands(cmd); return false; }
        if (frame.extent.x != g->width || frame.extent.y != g->height) {
            g->complete(cmd, true);
            return false;
        }
        colorView = frame.render_view;
    }
    if (timestamp) gpu::write_timestamp(cmd, &g->timestamps[0]);
    std::array<uint64, 2> packTicks{};
    bool dispatched = false;
    if (!g->entropyDispatchSizes.empty()) {
        gpu::bind_pso(cmd, g->entropy);
        size_t first = 0;
        for (auto count : g->entropyDispatchSizes) {
            gpu::dispatch(cmd, g->entropyJobs.range.gpu + first * sizeof(SliceJob), {count, 1, 1});
            first += count;
        }
        dispatched = true;
    }
    for (auto *pipeline : {g->packETC, g->compute}) {
        if (!pipeline) continue;
        bool bound = false;
        for (const auto &image : g->images) {
            if (image.uploaded || image.converter != pipeline) continue;
            if (!bound) {
                if (packMS && pipeline == g->packETC) gpu::write_timestamp(cmd, &packTicks[0]);
                gpu::bind_pso(cmd, pipeline);
                bound = true;
            }
            gpu::dispatch(cmd, image.computeRoot.range.gpu, {(image.blockCount + 63) / 64, 1, 1});
            dispatched = true;
        }
        if (bound && packMS && pipeline == g->packETC) gpu::write_timestamp(cmd, &packTicks[1]);
    }
    if (dispatched)
        gpu::barrier(cmd, gpu::Stage::compute, gpu::Access::shader_write, gpu::Stage::transfer, gpu::Access::transfer_read);
    if (timestamp) gpu::write_timestamp(cmd, &g->timestamps[1]);
    for (const auto &image : g->images) {
        if (image.uploaded || !image.texture) continue;
        gpu::initialize_texture(cmd, image.texture);
        for (uint32_t i = 0; i < image.mips.size(); ++i) {
            auto mip = image.mips[i];
            gpu::copy_memory_to_texture(cmd, {image.staging.range.gpu + mip.offset, mip.size}, image.texture,
                                        {.mip_level = i, .row_pitch_bytes = mip.pitch});
        }
    }
    gpu::barrier(cmd, gpu::Stage::transfer, gpu::Access::transfer_write, gpu::Stage::fragment, gpu::Access::shader_read);
    if (timestamp) gpu::write_timestamp(cmd, &g->timestamps[2]);
    if (!g->presents) gpu::initialize_texture(cmd, g->color.texture);
    gpu::initialize_texture(cmd, g->depth.texture);
    gpu::set_texture_descriptor_heap(cmd, g->descriptors);
    const gpu::ColorAttachment color{.render_view = colorView, .load = gpu::LoadOp::clear, .clear = {background.x, background.y, background.z, background.w}};
    gpu::begin_render_pass(cmd, {.colors = {color}, .depth = {.render_view = g->depthView, .load = gpu::LoadOp::clear}});
    if (g->shadow && background.x > 0.5f) {
        gpu::bind_pso(cmd, g->shadow);
        gpu::set_depth_stencil(cmd, {.depth_test = true, .depth_write = true});
        gpu::draw_indexed(cmd, g->root.range.gpu, g->indexRange, g->indexType, g->indexCount);
    }
    gpu::bind_pso(cmd, g->pipeline);
    gpu::set_depth_stencil(cmd, {.depth_test = true, .depth_write = true});
    gpu::draw_indexed(cmd, g->root.range.gpu, g->indexRange, g->indexType, g->indexCount);
    gpu::end_render_pass(cmd);
    if (timestamp) gpu::write_timestamp(cmd, &g->timestamps[3]);
    g->complete(cmd, g->presents);
    if (g->entropyJobs.range.cpu) {
        const auto *jobs = reinterpret_cast<const SliceJob *>(g->entropyJobs.range.cpu);
        for (uint32_t i = 0; i < g->entropyJobCount; ++i)
            if (!jobs[i].success) return false;
    }
    if (g->presents) {
        g->entropyDispatchSizes.clear();
        gpu::destroy_gpu_heap(g->entropyJobs);
        g->entropyJobs = {};
        for (auto &image : g->images) {
            if (!image.texture || image.uploaded) continue;
            image.uploaded = true;
            gpu::destroy_gpu_heap(image.staging);
            image.staging = {};
            gpu::destroy_gpu_heap(image.computeRoot);
            image.computeRoot = {};
        }
    }
    if (packMS) {
        gpu::read_timestamps(g->pool);
        if (!packTicks[0] || packTicks[1] < packTicks[0]) return false;
        *packMS = (packTicks[1] - packTicks[0]) * (gpu::get_device_caps(g->device).timestamp_period_ns / 1e6);
    }
    g->hasTimestamps = timestamp;
    return true;
}

bool model_draw(ModelGPU *g, const ModelMaterial *material, simd_float4 background) {
    return drawModel(g, material, background, false);
}

bool model_draw_with_timestamps(ModelGPU *g, const ModelMaterial *material, simd_float4 background) {
    return drawModel(g, material, background, true);
}

bool model_draw_measuring_etc_pack(ModelGPU *g, const ModelMaterial *material, simd_float4 background, double *ms) {
    return ms && drawModel(g, material, background, false, ms);
}

bool model_draw_times(ModelGPU *g, ModelDrawTimes *times) {
    if (!g->hasTimestamps) return false;
    gpu::read_timestamps(g->pool);
    const auto &t = g->timestamps;
    if (!t[0] || !std::is_sorted(t.begin(), t.end())) return false;
    const double ms = gpu::get_device_caps(g->device).timestamp_period_ns / 1e6;
    *times = {(t[1]-t[0])*ms, (t[2]-t[1])*ms, (t[3]-t[2])*ms};
    return true;
}

static bool readTexture(ModelGPU *g, gpu::Texture *texture, uint32_t level, size_t pitch,
                        uint8_t *bytes, size_t length) {
    auto buffer = gpu::create_gpu_heap(g->device, length, gpu::MemoryType::readback);
    if (!buffer.range.cpu) return false;
    gpu::reset_command_pool(g->pool);
    auto *cmd = gpu::begin_commands(g->pool);
    if (cmd) {
        gpu::copy_texture_to_memory(cmd, texture, gpu::gpu_range(buffer), {.mip_level = level, .row_pitch_bytes = pitch});
        gpu::barrier(cmd, gpu::Stage::transfer, gpu::Access::transfer_write, gpu::Stage::host, gpu::Access::host_read);
        g->complete(cmd);
        std::memcpy(bytes, buffer.range.cpu, length);
    }
    gpu::destroy_gpu_heap(buffer);
    return cmd != nullptr;
}

bool model_read_mip(ModelGPU *g, uint32_t slot, uint32_t level, uint8_t *bytes, size_t length) {
    if (slot >= g->images.size()) return false;
    const auto &image = g->images[slot];
    if (!image.texture || level >= image.mips.size() || length != image.mips[level].size) return false;
    return readTexture(g, image.texture, level, image.mips[level].pitch, bytes, length);
}

bool model_readback(ModelGPU *g, uint8_t *rgba) {
    return g && g->color.texture && rgba && readTexture(g, g->color.texture, 0, 0, rgba, size_t(g->width) * g->height * 4);
}
