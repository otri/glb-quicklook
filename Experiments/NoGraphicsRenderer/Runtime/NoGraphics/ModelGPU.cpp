#include "ModelGPU.h"
#include "model_shader.h"
#include <NoGraphicsAPI/NoGraphicsAPI.hpp>
#include <ktx.h>
#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cstring>
#include <memory>
#include <vector>

namespace gpu {
GpuHeap map_file(Device *, const char *, size_t);
void release_file(GpuHeap);
}

namespace {
constexpr auto sampleUsage = gpu::TextureUsage::sampled | gpu::TextureUsage::transfer_destination |
                             gpu::TextureUsage::transfer_source;
struct Image {
    gpu::TextureHeap heap{};
    gpu::Texture *texture{};
    gpu::GpuHeap staging{}, computeRoot{};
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
    gpu::PSO *pipeline{}, *compute{};
    gpu::GpuHeap vertices{}, indices{}, root{};
    gpu::GpuHeap file{};
    Draw draw{};
    gpu::GpuRange indexRange{};
    gpu::IndexType indexType{};
    uint32_t width{}, height{}, indexCount{};
    uint64_t serial{};
    std::array<uint64, 4> timestamps{};
    bool hasTimestamps{};
    Image color, depth;
    std::array<Image, 3> images;

    ~ModelGPU() {
        gpu::destroy_command_pool(pool);
        gpu::destroy_timeline_semaphore(timeline);
        gpu::destroy_pso(pipeline);
        gpu::destroy_pso(compute);
        gpu::destroy_texture_descriptor_heap(descriptors);
        gpu::destroy_render_view(colorView);
        gpu::destroy_render_view(depthView);
        color.release();
        depth.release();
        for (auto &image : images) image.release();
        for (auto heap : {vertices, indices, root}) gpu::destroy_gpu_heap(heap);
        gpu::release_file(file);
        gpu::destroy_device(device);
    }
    void complete(gpu::CommandBuffer *cmd) {
        gpu::end_commands(cmd);
        gpu::TimelinePoint done{timeline, ++serial};
        gpu::submit(device, {.commands = {cmd}, .completion = done});
        gpu::wait_timeline(done);
    }
};

ModelGPU *model_create(uint32_t width, uint32_t height) {
    auto g = std::make_unique<ModelGPU>();
    g->device = gpu::create_device().device;
    if (!g->device) return nullptr;
    g->width = width;
    g->height = height;
    const gpu::uint32x3 extent{width, height, 1};
    const auto colorFormat = gpu::Format::rgba8_srgb;
    const auto depthFormat = gpu::Format::d32_float;
    if (!g->color.allocate(g->device, {.extent = extent, .format = colorFormat, .usage =
            gpu::TextureUsage::color_attachment | gpu::TextureUsage::transfer_source}) ||
        !g->depth.allocate(g->device, {.extent = extent, .format = depthFormat, .usage =
            gpu::TextureUsage::depth_stencil_attachment})) return nullptr;
    g->colorView = gpu::create_render_view(g->color.texture);
    g->depthView = gpu::create_render_view(g->depth.texture);
    g->descriptors = gpu::create_texture_descriptor_heap(g->device, g->images.size());
    g->pool = gpu::create_command_pool(g->device);
    g->timeline = gpu::create_timeline_semaphore(g->device);
    g->root = gpu::create_gpu_heap(g->device, sizeof(Draw));
    const gpu::ByteSpan library{model_shader, model_shader_len};
    const gpu::ColorTargetDesc color{.format = colorFormat};
    g->pipeline = gpu::create_graphics_pso(g->device, {.vertex = {library, "modelVertex"},
        .fragment = {library, "modelFragment"}, .color_targets = {color}, .depth_format = depthFormat});
    if (!g->colorView || !g->depthView || !g->descriptors || !g->pool ||
        !g->timeline || !g->root.range.cpu || !g->pipeline) return nullptr;
    return g.release();
}

bool model_clear_scene(ModelGPU *g) {
    gpu::reset_command_pool(g->pool);
    gpu::destroy_texture_descriptor_heap(g->descriptors);
    for (auto &image : g->images) {
        image.release();
        image = {};
    }
    gpu::destroy_gpu_heap(g->vertices);
    gpu::destroy_gpu_heap(g->indices);
    gpu::release_file(g->file);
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

bool model_image_with_info(ModelGPU *g, uint32_t slot, const uint8_t *bytes, size_t length, bool srgb,
                           bool astc, bool gpuUASTC, bool preferETC, ModelUploadInfo *info) {
    if (slot >= g->images.size()) return false;
    Image &image = g->images[slot];
    if (image.texture) return false;
    using Clock = std::chrono::steady_clock;
    auto stamp = [info] { return info ? Clock::now() : Clock::time_point{}; };
    auto start = stamp();
    ktxTexture2 *raw{};
    if (!ktxOK(ktxTexture2_CreateFromMemory(bytes, length, KTX_TEXTURE_CREATE_NO_FLAGS, &raw))) return false;
    auto destroy = [](ktxTexture2 *image) { ktxTexture_Destroy(ktxTexture(image)); };
    std::unique_ptr<ktxTexture2, decltype(destroy)> owner(raw, destroy);
    if (raw->numDimensions != 2 || raw->isArray || raw->numFaces != 1 ||
        !raw->baseWidth || !raw->baseHeight || raw->baseWidth > 16384 || raw->baseHeight > 16384 ||
        !raw->numLevels || raw->numLevels > std::bit_width(std::max(raw->baseWidth, raw->baseHeight))) return false;
    bool transcode = ktxTexture2_NeedsTranscoding(raw);
    const auto encoding = ktxTexture2_GetColorModel_e(raw);
    const bool compute = gpuUASTC && transcode && encoding == KHR_DF_MODEL_UASTC;
    // An RGB-only representation cannot preserve the alpha channel of an RGBA source.
    const bool etc = preferETC && transcode && encoding == KHR_DF_MODEL_ETC1S && ktxTexture2_GetNumComponents(raw) == 3;
    if (!transcode) {
        // Native Vulkan RGBA8 and ASTC 4x4 payloads can be staged directly.
        bool nativeASTC = raw->vkFormat == 157 || raw->vkFormat == 158;
        bool nativeRGBA = raw->vkFormat == 37 || raw->vkFormat == 43;
        if (astc ? !nativeASTC : !nativeRGBA) return false;
    }
    auto format = astc ? (srgb ? gpu::Format::astc_4x4_srgb : gpu::Format::astc_4x4_unorm)
                       : (srgb ? gpu::Format::rgba8_srgb : gpu::Format::rgba8_unorm);
    if (etc) format = srgb ? gpu::Format::etc2_rgb8_srgb : gpu::Format::etc2_rgb8_unorm;
    if (!gpu::supports_texture_format(g->device, format, sampleUsage)) return false;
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
    if (!ktxOK(ktxTexture_LoadImageData(ktxTexture(raw), nullptr, 0))) return false;
    auto loaded = stamp();
    auto target = etc ? KTX_TTF_ETC1_RGB : (astc ? KTX_TTF_ASTC_4x4_RGBA : KTX_TTF_RGBA32);
    if (transcode && !compute && !ktxOK(ktxTexture2_TranscodeBasis(raw, target, 0))) return false;
    const auto layout = gpu::get_texture_format_info(format);
    auto transcoded = stamp();
    size_t total = 0, payload = 0;
    for (uint32_t level = 0; level < raw->numLevels; ++level) {
        const size_t pitch = compute ? ((std::max(1u, raw->baseWidth >> level) + 3) / 4) * 16
                                     : ktxTexture_GetRowPitch(ktxTexture(raw), level);
        const size_t size = ktxTexture_GetImageSize(ktxTexture(raw), level);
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
    for (uint32_t level = 0; level < raw->numLevels; ++level) {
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
    }
    gpu::write_texture_descriptor(g->descriptors, slot, image.texture, gpu::TextureDescriptorType::sampled);
    if (info) {
        const auto staged = stamp();
        using Milliseconds = std::chrono::duration<double, std::milli>;
        *info = {etc ? ModelETC2RGB : (astc ? ModelASTC4x4 : ModelRGBA8),
                 compute ? ModelMetal : (transcode ? ModelLibKTX : ModelNative),
                 raw->numLevels, payload, total, Milliseconds(loaded-start).count(),
                 Milliseconds(transcoded-loaded).count(), Milliseconds(staged-transcoded).count(),
                 Milliseconds(inspected-start).count(), Milliseconds(loaded-inspected).count(),
                 Milliseconds(laidOut-transcoded).count(), Milliseconds(allocated-laidOut).count(),
                 Milliseconds(copied-allocated).count(), Milliseconds(staged-copied).count(), 0,
                 raw->baseWidth, raw->baseHeight, uint32_t(encoding), uint32_t(scheme)};
        owner.reset();
        info->destroyMS = Milliseconds(stamp()-staged).count();
    }
    return true;
}

static bool drawModel(ModelGPU *g, const ModelMaterial *material, simd_float4 background, bool timestamp) {
    g->hasTimestamps = false;
    if (!g->indexCount) return false;
    g->draw.material = *material;
    std::memcpy(g->root.range.cpu, &g->draw, sizeof(Draw));
    auto *cmd = gpu::begin_commands(g->pool);
    if (!cmd) return false;
    if (timestamp) gpu::write_timestamp(cmd, &g->timestamps[0]);
    if (g->compute) {
        gpu::bind_pso(cmd, g->compute);
        for (const auto &image : g->images) {
            if (!image.computeRoot.owner) continue;
            const auto blocks = static_cast<uint32_t>(image.staging.range.size / 16);
            gpu::dispatch(cmd, image.computeRoot.range.gpu, {(blocks + 63) / 64, 1, 1});
        }
        gpu::barrier(cmd, gpu::Stage::compute, gpu::Access::shader_write, gpu::Stage::transfer, gpu::Access::transfer_read);
    }
    if (timestamp) gpu::write_timestamp(cmd, &g->timestamps[1]);
    for (const auto &image : g->images) {
        if (!image.texture) continue;
        gpu::initialize_texture(cmd, image.texture);
        for (uint32_t i = 0; i < image.mips.size(); ++i) {
            auto mip = image.mips[i];
            gpu::copy_memory_to_texture(cmd, {image.staging.range.gpu + mip.offset, mip.size}, image.texture,
                                        {.mip_level = i, .row_pitch_bytes = mip.pitch});
        }
    }
    gpu::barrier(cmd, gpu::Stage::transfer, gpu::Access::transfer_write, gpu::Stage::fragment, gpu::Access::shader_read);
    if (timestamp) gpu::write_timestamp(cmd, &g->timestamps[2]);
    gpu::initialize_texture(cmd, g->color.texture);
    gpu::initialize_texture(cmd, g->depth.texture);
    gpu::set_texture_descriptor_heap(cmd, g->descriptors);
    const gpu::ColorAttachment color{.render_view = g->colorView, .load = gpu::LoadOp::clear, .clear = {background.x, background.y, background.z, background.w}};
    gpu::begin_render_pass(cmd, {.colors = {color}, .depth = {.render_view = g->depthView, .load = gpu::LoadOp::clear}});
    gpu::bind_pso(cmd, g->pipeline);
    gpu::set_depth_stencil(cmd, {.depth_test = true, .depth_write = true});
    gpu::draw_indexed(cmd, g->root.range.gpu, g->indexRange, g->indexType, g->indexCount);
    gpu::end_render_pass(cmd);
    if (timestamp) gpu::write_timestamp(cmd, &g->timestamps[3]);
    g->complete(cmd);
    g->hasTimestamps = timestamp;
    return true;
}

bool model_draw(ModelGPU *g, const ModelMaterial *material, simd_float4 background) {
    return drawModel(g, material, background, false);
}

bool model_draw_with_timestamps(ModelGPU *g, const ModelMaterial *material, simd_float4 background) {
    return drawModel(g, material, background, true);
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
    return readTexture(g, g->color.texture, 0, 0, rgba, size_t(g->width) * g->height * 4);
}
