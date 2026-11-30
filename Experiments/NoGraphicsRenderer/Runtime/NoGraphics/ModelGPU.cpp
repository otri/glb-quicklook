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
Texture *load_raster(TextureDescriptorHeap *, uint32, const uint8_t *, size_t, bool);
void release_raster(Texture *);
uint64_t make_material_sampler(Device *, unsigned, void **);
void release_material_sampler(void *);
RenderView *surface_view(Device *, void *, uint32x2 *);
void release_surface_view(Device *, RenderView *);
}

namespace {
constexpr auto sampleUsage = gpu::TextureUsage::sampled | gpu::TextureUsage::transfer_destination |
                             gpu::TextureUsage::transfer_source;
struct Image {
    gpu::TextureHeap heap{};
    gpu::Texture *texture{};
    gpu::GpuHeap staging{}, computeRoot{}, indicesAndTables{};
    gpu::PSO *converter{};
    bool uploaded{}, raster{};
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
        if (raster) gpu::release_raster(texture);
        else gpu::destroy_texture(texture);
        gpu::destroy_texture_heap(heap);
        gpu::destroy_gpu_heap(staging);
        gpu::destroy_gpu_heap(computeRoot);
        gpu::release_mapping(indicesAndTables);
    }
};

// Sampled render targets for the viewer's screen-space and light-space passes.
struct Target {
    Image image;
    gpu::RenderView *view{};
    uint32_t width{}, height{};
    ~Target() { gpu::destroy_render_view(view); image.release(); }

    bool ensure(gpu::Device *device, gpu::TextureDescriptorHeap *heap, uint32_t slot,
                uint32_t w, uint32_t h, gpu::Format format) {
        if (view && w == width && h == height) return true;
        Target next;
        const auto usage = format == gpu::Format::d32_float ? gpu::TextureUsage::depth_stencil_attachment
                                                             : gpu::TextureUsage::color_attachment;
        if (!next.image.allocate(device, {.extent = {w, h, 1}, .format = format,
                                          .usage = usage | gpu::TextureUsage::sampled})) return false;
        next.view = gpu::create_render_view(next.image.texture);
        if (!next.view) return false;
        gpu::write_texture_descriptor(heap, slot, next.image.texture, gpu::TextureDescriptorType::sampled);
        std::swap(view, next.view);
        std::swap(image, next.image);
        width = w;
        height = h;
        return true;
    }
};

struct Draw { ModelMaterial material; void *vertices, *normals, *uv; uint32_t stride; simd_float4 scale, translation; simd_float4x4 worldFromClip; simd_float4 background; simd_float2 viewport; void *extraUV, *tangents; };
static_assert(sizeof(ModelExtraUV) == 32 && sizeof(ModelVertex) == 48);
static_assert(offsetof(ModelMaterial, emissiveFactor) == 208 && offsetof(ModelMaterial, emissiveSlot) == 224);
static_assert(offsetof(Draw, vertices) == sizeof(ModelMaterial));

enum class MaterialShader { standard, multiUV, emissive, emissiveUV, unlit, builtIn, linearClamp, linearRepeat, count };
struct ShaderNames { const char *vertex, *fragment; };
constexpr std::array<ShaderNames, size_t(MaterialShader::count)> shaders{{
    {"modelVertex", "modelFragment"}, {"multiUVVertex", "multiUVFragment"},
    {"modelVertex", "emissiveFragment"}, {"emissiveUVVertex", "emissiveUVFragment"},
    {"modelVertex", "unlitFragment"}, {"triangleVertex", "builtInFragment"},
    {"triangleVertex", "linearClampFragment"}, {"triangleVertex", "linearRepeatFragment"}
}};

MaterialShader materialShader(const ModelMaterial &m, const Draw &draw, bool triangle) {
    const bool multiUV = draw.extraUV != nullptr;
    if (m.unlit == 1 || (m.unlit == 2 && simd_all(m.emissiveFactor == 0.0f))) return MaterialShader::unlit;
    if (simd_any(m.emissiveFactor != 0.0f)) return multiUV ? MaterialShader::emissiveUV : MaterialShader::emissive;
    if (multiUV) return MaterialShader::multiUV;
    if (!triangle || draw.tangents) return MaterialShader::standard;
    uint32_t roles = (m.slots.x != UINT32_MAX) | ((m.slots.y != UINT32_MAX) << 1) |
                     ((m.slots.z != UINT32_MAX) << 2) | ((m.separateOcclusionSlot != 0) << 3);
    for (size_t i = 0; i < 4; ++i)
        if (m.customSamplers[i] && (roles & (1u << i))) return MaterialShader::standard;
    if (!(m.nearestMipMask & roles)) {
        uint32_t axes = roles | (roles << 4);
        if (!(m.clampMask & axes)) return MaterialShader::linearRepeat;
        if ((m.clampMask & axes) == axes) return MaterialShader::linearClamp;
    }
    return MaterialShader::builtIn;
}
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
    gpu::PSO *compute{}, *packETC{}, *entropy{};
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
    gpu::PSO *shadow{}, *cameraDepth{}, *lightDepth{}, *fxaa{};
    std::unique_ptr<Target> shadowMap, occlusionDepth, sceneColor;
    bool shadowValid{};
    simd_float4 lastLight{}, lastSpin{};
    Image color, depth;
    std::array<Image, ModelMaxImages> images;
    std::vector<ModelPart> parts;
    gpu::GpuHeap partRoots{};
    std::array<std::array<gpu::PSO *, 4>, shaders.size()> materialPipelines{};
    simd_float4 lastSortEye{};
    static constexpr size_t rootStride = (sizeof(Draw) + 255) & ~size_t(255);


    struct Sampler { uint64_t id{}; void *owner{}; };
    std::array<Sampler, 256> samplers{};

    bool resolveSamplers(ModelMaterial &m) {
        for (auto &code : m.customSamplers) {
            if (!code) continue;
            const auto bits = code - 1;
            if (bits >= samplers.size() || (bits & 3) == 3 || ((bits >> 2) & 3) == 3 || bits >> 6 > 2) return false;
            auto &s = samplers[bits];
            if (!s.id) s.id = gpu::make_material_sampler(device, unsigned(bits), &s.owner);
            if (!s.id) return false;
            code = s.id;
        }
        return true;
    }

    ~ModelGPU() {
        for (auto &s : samplers) if (s.owner) gpu::release_material_sampler(s.owner);
        gpu::destroy_command_pool(pool);
        gpu::destroy_timeline_semaphore(timeline);
        for (auto &variants : materialPipelines)
            for (auto *pso : variants) gpu::destroy_pso(pso);
        gpu::destroy_gpu_heap(partRoots);
        gpu::destroy_pso(shadow);
        gpu::destroy_pso(cameraDepth);
        gpu::destroy_pso(lightDepth);
        gpu::destroy_pso(fxaa);
        shadowMap.reset();
        occlusionDepth.reset();
        sceneColor.reset();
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
    void complete(gpu::CommandBuffer *cmd) {
        gpu::end_commands(cmd);
        gpu::TimelinePoint done{timeline, ++serial};
        const gpu::SubmitDesc submission{.commands = {&cmd, 1}, .completion = done};
        gpu::submit(device, submission);
        gpu::wait_timeline(done);
    }
};

static gpu::PSO *materialPipeline(ModelGPU *g, MaterialShader shader, bool blend, bool doubleSided = false) {
    auto &pso = g->materialPipelines[size_t(shader)][2 * doubleSided + blend];
    if (pso) return pso;
    const auto &names = shaders[size_t(shader)];
    const gpu::ByteSpan library{model_shader, model_shader_len};
    const auto format = g->presents ? gpu::Format::bgra8_srgb : gpu::Format::rgba8_srgb;
    const gpu::ColorTargetDesc color{.format = format, .blend = {.enabled = blend,
        .color = {gpu::BlendFactor::source_alpha, gpu::BlendFactor::one_minus_source_alpha},
        .alpha = {gpu::BlendFactor::one, gpu::BlendFactor::one_minus_source_alpha}}};
    pso = gpu::create_graphics_pso(g->device, {.vertex = {library, names.vertex},
        .fragment = {library, names.fragment},
        .color_targets = {color}, .depth_format = gpu::Format::d32_float,
        .rasterization = {.cull = doubleSided ? gpu::CullMode::none : gpu::CullMode::clockwise}});
    return pso;
}

static ModelGPU *createModel(uint32_t width, uint32_t height, bool interactive) {
    auto g = std::make_unique<ModelGPU>();
    g->presents = interactive;
    g->device = gpu::create_device({}).device;
    if (!g->device) return nullptr;
    g->width = width;
    g->height = height;
    const gpu::uint32x3 extent{width, height, 1};
    const auto colorFormat = interactive ? gpu::Format::bgra8_srgb : gpu::Format::rgba8_srgb;
    const auto depthFormat = gpu::Format::d32_float;
    if (!interactive && (!g->color.allocate(g->device, {.extent = extent, .format = colorFormat, .usage =
            gpu::TextureUsage::color_attachment | gpu::TextureUsage::transfer_source}) ||
        !g->depth.allocate(g->device, {.extent = extent, .format = depthFormat, .usage =
            gpu::TextureUsage::depth_stencil_attachment}))) return nullptr;
    if (!interactive) {
        g->colorView = gpu::create_render_view(g->color.texture);
        g->depthView = gpu::create_render_view(g->depth.texture);
    }
    g->descriptors = gpu::create_texture_descriptor_heap(g->device, g->images.size() + 3);
    g->pool = gpu::create_command_pool(g->device);
    g->timeline = gpu::create_timeline_semaphore(g->device);
    g->root = gpu::create_gpu_heap(g->device, sizeof(Draw));
    if ((!interactive && (!g->colorView || !g->depthView)) || !g->descriptors || !g->pool ||
        !g->timeline || !g->root.range.cpu || !materialPipeline(g.get(), MaterialShader::linearRepeat, false)) return nullptr;
    return g.release();
}

ModelGPU *model_create(uint32_t width, uint32_t height) {
    return createModel(width, height, false);
}

ModelGPU *model_create_presenter() {
    return createModel(0, 0, true);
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

static bool prepareEffects(ModelGPU *g, uint32_t effects) {
    const gpu::ByteSpan lib{model_shader, model_shader_len};
    const auto depth = gpu::Format::d32_float;
    const auto format = g->presents ? gpu::Format::bgra8_srgb : gpu::Format::rgba8_srgb;
    const gpu::ColorTargetDesc color{.format = format};
    if (effects & ModelSSAO) {
        if (!g->cameraDepth) g->cameraDepth = gpu::create_graphics_pso(g->device,
            {.vertex = {lib, "modelVertex"}, .fragment = {lib, "coverageDepth"}, .depth_format = depth});
        if (!g->occlusionDepth) g->occlusionDepth = std::make_unique<Target>();
        if (!g->cameraDepth || !g->occlusionDepth->ensure(g->device, g->descriptors, 4,
                (g->width + 1) / 2, (g->height + 1) / 2, depth)) return false;
    }
    if (effects & ModelSoftShadows) {
        if (!g->lightDepth) g->lightDepth = gpu::create_graphics_pso(g->device,
            {.vertex = {lib, "lightVertex"}, .fragment = {lib, "coverageDepth"}, .depth_format = depth});
        if (!g->shadow) g->shadow = gpu::create_graphics_pso(g->device, {.vertex = {lib, "screenVertex"},
            .fragment = {lib, "groundFragment"}, .color_targets = {color}, .depth_format = depth});
        if (!g->shadowMap) g->shadowMap = std::make_unique<Target>();
        if (!g->lightDepth || !g->shadow || !g->shadowMap->ensure(g->device, g->descriptors, 3, 512, 512, depth)) return false;
    }
    if (effects & ModelFXAA) {
        if (!g->fxaa) g->fxaa = gpu::create_graphics_pso(g->device, {.vertex = {lib, "screenVertex"},
            .fragment = {lib, "fxaaFragment"}, .color_targets = {color}});
        if (!g->sceneColor) g->sceneColor = std::make_unique<Target>();
        if (!g->fxaa || !g->sceneColor->ensure(g->device, g->descriptors, 5, g->width, g->height, format)) return false;
    }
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
    g->shadowMap.reset();
    g->occlusionDepth.reset();
    g->sceneColor.reset();
    g->shadowValid = false;
    g->parts.clear();
    gpu::destroy_gpu_heap(g->partRoots);
    g->partRoots = {};
    g->lastSortEye = {};
    g->draw = {};
    g->indexRange = {};
    g->vertices = {};
    g->indices = {};
    g->indexCount = 0;
    g->hasTimestamps = false;
    g->descriptors = gpu::create_texture_descriptor_heap(g->device, g->images.size() + 3);
    return g->descriptors != nullptr;
}

void model_destroy(ModelGPU *g) { delete g; }

bool model_geometry(ModelGPU *g, const ModelVertex *vertices, uint32_t count,
                    const uint32_t *indices, uint32_t indexCount) {
    return model_geometry_with_uvs(g, vertices, count, indices, indexCount, nullptr);
}

bool model_geometry_with_uvs(ModelGPU *g, const ModelVertex *vertices, uint32_t count,
                             const uint32_t *indices, uint32_t indexCount, const ModelExtraUV *extraUV) {
    return model_geometry_with_attributes(g, vertices, count, indices, indexCount, extraUV, nullptr);
}

bool model_geometry_with_attributes(ModelGPU *g, const ModelVertex *vertices, uint32_t count,
                                    const uint32_t *indices, uint32_t indexCount, const ModelExtraUV *extraUV,
                                    const simd_float4 *tangents) {
    if (g->file.owner || g->vertices.owner || g->indices.owner) return false;
    g->indexCount = indexCount;
    const size_t vertexBytes = sizeof(*vertices) * count;
    const size_t uvBytes = extraUV ? sizeof(*extraUV) * count : 0;
    const size_t tangentBytes = tangents ? sizeof(*tangents) * count : 0;
    g->vertices = gpu::create_gpu_heap(g->device, vertexBytes + uvBytes + tangentBytes);
    g->indices = gpu::create_gpu_heap(g->device, sizeof(*indices) * indexCount);
    if (!g->vertices.range.cpu || !g->indices.range.cpu) return false;
    if (tangents) {
        std::memcpy(g->vertices.range.cpu + vertexBytes + uvBytes, tangents, tangentBytes);
        g->draw.tangents = g->vertices.range.gpu + vertexBytes + uvBytes;
    }
    if (extraUV) {
        std::memcpy(g->vertices.range.cpu + vertexBytes, extraUV, uvBytes);
        g->draw.extraUV = g->vertices.range.gpu + vertexBytes;
    }
    g->draw.vertices = g->vertices.range.gpu;
    g->indexRange = gpu::gpu_range(g->indices);
    g->indexType = gpu::IndexType::uint32;
    std::memcpy(g->vertices.range.cpu, vertices, sizeof(*vertices) * count);
    std::memcpy(g->indices.range.cpu, indices, sizeof(*indices) * indexCount);
    return true;
}

bool model_set_parts(ModelGPU *g, const ModelPart *parts, uint32_t count) {
    if (!parts || !count || g->partRoots.owner) return false;
    uint64_t indices = 0;
    for (uint32_t i = 0; i < count; ++i) {
        const auto &part = parts[i];
        if (!part.count || part.topology > ModelPoints ||
            (part.topology == ModelTriangles && part.count % 3) || (part.topology == ModelLines && part.count % 2)) return false;
        indices += part.count;
    }
    if (indices != g->indexCount) return false;
    g->partRoots = gpu::create_gpu_heap(g->device, size_t(count) * ModelGPU::rootStride);
    if (!g->partRoots.range.cpu) return false;
    g->parts.assign(parts, parts + count);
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
    gpu::write_texture_descriptor(g->descriptors, slot < 3 ? slot : slot + 3, image.texture, gpu::TextureDescriptorType::sampled);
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
        if (g->images[i].texture || !sources[i].bytes || sources[i].length < (sources[i].raster ? 1 : 80)) return false;
    struct Work {
        const ModelTextureSource *sources;
        ModelBatchMode mode;
        bool timed;
        std::vector<PreparedImage> prepared;
        std::vector<uint8_t> ok;
    } work{sources,mode,timings != nullptr, std::vector<PreparedImage>(count), std::vector<uint8_t>(count)};
    dispatch_apply_f(count, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), &work,
        [](void *context, size_t i) {
            auto &w = *static_cast<Work *>(context);
            w.ok[i] = w.sources[i].raster || prepareImage(w.prepared[i], w.sources[i], true, true, true, w.mode, w.timed);
        });
    for (uint32_t i = 0; i < count; ++i) if (!work.ok[i]) return false;
    for (uint32_t i = 0; i < count; ++i) {
        if (sources[i].raster) {
            auto &image = g->images[i];
            image.texture = gpu::load_raster(g->descriptors, i < 3 ? i : i + 3,
                                             sources[i].bytes, sources[i].length, sources[i].srgb);
            if (!image.texture) return false;
            image.raster = image.uploaded = true;
            continue;
        }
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

static bool drawModel(ModelGPU *g, const ModelMaterial *material, simd_float4 background, bool timestamp, double *packMS = nullptr, gpu::RenderView *surface = nullptr) {
    g->hasTimestamps = false;
    if (!g->indexCount) return false;
    g->draw.material = *material;
    if (!g->resolveSamplers(g->draw.material)) return false;
    if (g->presents != (surface != nullptr)) return false;
    const uint32_t effects = material->effects;
    if (effects && !prepareEffects(g, effects)) return false;
    g->draw.worldFromClip = simd_inverse(material->clipFromWorld);
    g->draw.background = background;
    g->draw.viewport = {float(g->width), float(g->height)};
    std::memcpy(g->root.range.cpu, &g->draw, sizeof(Draw));
    // Material ranges share a camera and contiguous index buffer. Blended triangles
    // are sorted in camera depth before drawing them over the opaque ranges.
    struct Range { byte *root; gpu::GpuRange indices; uint32_t count, alpha; gpu::PrimitiveTopology topology; float depth; gpu::PSO *pipeline; };
    std::vector<Range> ranges;
    const size_t count = std::max<size_t>(1, g->parts.size());
    bool needsBlend = false;
    for (size_t i = 0, offset = 0; i < count; ++i) {
        auto root = g->root.range.gpu;
        uint32_t n = g->indexCount, alpha = material->alphaMode;
        auto topology = gpu::PrimitiveTopology::triangles;
        if (!g->parts.empty()) {
            const auto &part = g->parts[i];
            Draw d = g->draw;
            d.material = part.material;
            if (!g->resolveSamplers(d.material)) return false;
            d.material.clipFromWorld = material->clipFromWorld;
            d.material.eye = material->eye;
            d.material.keyLight = material->keyLight;
            d.material.fillLight = material->fillLight;
            d.material.spin = material->spin;
            d.material.effects = effects;
            d.material.slots.w = material->slots.w;
            d.material.factors.w = material->factors.w;
            std::memcpy(g->partRoots.range.cpu + i * ModelGPU::rootStride, &d, sizeof(d));
            root = g->partRoots.range.gpu + i * ModelGPU::rootStride;
            n = part.count;
            alpha = part.material.alphaMode;
            if (part.topology == ModelLines) topology = gpu::PrimitiveTopology::lines;
            if (part.topology == ModelPoints) topology = gpu::PrimitiveTopology::points;
        }
        size_t stride = g->indexType == gpu::IndexType::uint32 ? 4 : 2;
        float partDepth = 0;
        if (alpha == 2 && g->vertices.range.cpu && g->indices.range.cpu) {
            needsBlend = true;
            const auto *v = reinterpret_cast<const ModelVertex *>(g->vertices.range.cpu);
            auto *idx = reinterpret_cast<uint32_t *>(g->indices.range.cpu + offset);
            if (topology == gpu::PrimitiveTopology::triangles && simd_any(material->eye != g->lastSortEye)) {
                struct Triangle { uint32_t a, b, c; float depth; };
                std::vector<Triangle> triangles;
                triangles.reserve(n / 3);
                for (size_t j = 0; j < n; j += 3) {
                    auto center = v[idx[j]].position + v[idx[j+1]].position + v[idx[j+2]].position;
                    triangles.push_back({idx[j], idx[j+1], idx[j+2], simd_mul(material->clipFromWorld, center).w});
                }
                std::stable_sort(triangles.begin(), triangles.end(), [](auto &a, auto &b) { return a.depth > b.depth; });
                for (const auto &t : triangles) { *idx++ = t.a; *idx++ = t.b; *idx++ = t.c; }
            }
            idx = reinterpret_cast<uint32_t *>(g->indices.range.cpu + offset);
            partDepth = simd_mul(material->clipFromWorld, v[idx[0]].position).w;
        }
        const auto &rangeMaterial = g->parts.empty() ? *material : g->parts[i].material;
        auto shader = materialShader(rangeMaterial, g->draw, topology == gpu::PrimitiveTopology::triangles);
        auto *pipeline = materialPipeline(g, shader, alpha == 2, rangeMaterial.doubleSided);
        if (!pipeline) return false;
        ranges.push_back({root, {static_cast<byte *>(g->indexRange.gpu) + offset, n * stride}, n, alpha, topology, partDepth, pipeline});
        offset += n * stride;
    }
    g->lastSortEye = material->eye;
    if (needsBlend) {
        std::stable_sort(ranges.begin(), ranges.end(), [](auto &a, auto &b) {
            if ((a.alpha == 2) != (b.alpha == 2)) return a.alpha != 2;
            return a.alpha == 2 && a.depth > b.depth;
        });
    }
    gpu::reset_command_pool(g->pool);
    auto *cmd = gpu::begin_commands(g->pool);
    if (!cmd) return false;
    auto colorView = surface ? surface : g->colorView;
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
    auto depthPass = [&](Target &target, gpu::PSO *pso) {
        gpu::initialize_texture(cmd, target.image.texture);
        gpu::begin_render_pass(cmd, {.depth = {.render_view = target.view, .load = gpu::LoadOp::clear}});
        gpu::bind_pso(cmd, pso);
        gpu::set_depth_stencil(cmd, {.depth_test = true, .depth_write = true});
        for (const auto &r : ranges) gpu::draw_indexed(cmd, r.root, r.indices, g->indexType, r.count, 1, 0, 0, 0, r.topology);
        gpu::end_render_pass(cmd);
        gpu::barrier(cmd, gpu::Stage::depth_stencil_tests, gpu::Access::depth_stencil_write,
                     gpu::Stage::fragment, gpu::Access::shader_read);
    };
    if ((effects & ModelSoftShadows) && (!g->shadowValid || simd_any(material->keyLight != g->lastLight)
                                                        || simd_any(material->spin != g->lastSpin))) {
        depthPass(*g->shadowMap, g->lightDepth);
        g->lastLight = material->keyLight;
        g->lastSpin = material->spin;
        g->shadowValid = true;
    }
    if (effects & ModelSSAO) depthPass(*g->occlusionDepth, g->cameraDepth);
    if (effects & ModelFXAA) gpu::initialize_texture(cmd, g->sceneColor->image.texture);
    const gpu::ColorAttachment color{.render_view = effects & ModelFXAA ? g->sceneColor->view : colorView,
        .load = gpu::LoadOp::clear, .clear = {background.x, background.y, background.z, background.w}};
    gpu::begin_render_pass(cmd, {.colors = {color}, .depth = {.render_view = g->depthView, .load = gpu::LoadOp::clear}});
    if (effects & ModelSoftShadows) {
        gpu::bind_pso(cmd, g->shadow);
        gpu::set_depth_stencil(cmd, {.depth_test = true, .depth_write = true});
        gpu::draw(cmd, g->root.range.gpu, 3);
    }
    for (const auto &r : ranges) {
        gpu::bind_pso(cmd, r.pipeline);
        gpu::set_depth_stencil(cmd, {.depth_test = true, .depth_write = r.alpha != 2});
        gpu::draw_indexed(cmd, r.root, r.indices, g->indexType, r.count, 1, 0, 0, 0, r.topology);
    }
    gpu::end_render_pass(cmd);
    if (effects & ModelFXAA) {
        gpu::barrier(cmd, gpu::Stage::color_output, gpu::Access::color_write, gpu::Stage::fragment, gpu::Access::shader_read);
        const gpu::ColorAttachment output{.render_view = colorView, .load = gpu::LoadOp::discard};
        gpu::begin_render_pass(cmd, {.colors = {output}});
        gpu::bind_pso(cmd, g->fxaa);
        gpu::draw(cmd, g->root.range.gpu, 3);
        gpu::end_render_pass(cmd);
    }
    if (timestamp) gpu::write_timestamp(cmd, &g->timestamps[3]);
    g->complete(cmd);
    if (g->entropyJobs.range.cpu) {
        const auto *jobs = reinterpret_cast<const SliceJob *>(g->entropyJobs.range.cpu);
        for (uint32_t i = 0; i < g->entropyJobCount; ++i)
            if (!jobs[i].success) return false;
    }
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
    if (packMS) {
        gpu::read_timestamps(g->pool);
        if (!packTicks[0] || packTicks[1] < packTicks[0]) return false;
        *packMS = (packTicks[1] - packTicks[0]) * (gpu::get_device_caps(g->device).timestamp_period_ns / 1e6);
    }
    g->hasTimestamps = timestamp;
    return true;
}

bool model_draw_surface(ModelGPU *g, const ModelMaterial *material, simd_float4 background, void *surface) {
    gpu::uint32x2 size{};
    auto view = gpu::surface_view(g->device, surface, &size);
    if (!view) return false;
    bool drawn = resizeDepth(g, size) && drawModel(g, material, background, false, nullptr, view);
    gpu::release_surface_view(g->device, view);
    return drawn;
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
