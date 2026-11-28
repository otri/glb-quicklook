#include "ModelGPU.h"
#include "model_shader.h"
#include <NoGraphicsAPI/NoGraphicsAPI.hpp>
#include <ktx.h>
#include <algorithm>
#include <array>
#include <bit>
#include <cstdio>
#include <chrono>
#include <cstring>
#include <memory>
#include <vector>

namespace {
constexpr auto sampleUsage = gpu::TextureUsage::sampled | gpu::TextureUsage::transfer_destination |
                             gpu::TextureUsage::transfer_source;
struct Image {
    gpu::TextureHeap heap{};
    gpu::Texture *texture{};
    gpu::GpuHeap staging{}, computeRoot{};
    ktxTexture2 *reference{}; // Held only for independent verification after the timed frame.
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
        if (reference) ktxTexture_Destroy(ktxTexture(reference));
    }
};

struct Draw { ModelMaterial material; void *vertices; };
static_assert(sizeof(ModelVertex) == 48 && offsetof(Draw, vertices) == 160);
bool ktxOK(KTX_error_code error) {
    if (error == KTX_SUCCESS) return true;
    std::fprintf(stderr, "KTX2: %s\n", ktxErrorString(error));
    return false;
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
    uint32_t width{}, height{}, indexCount{};
    uint64_t serial{};
    std::array<uint64, 4> timestamps{};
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

void model_destroy(ModelGPU *g) { delete g; }

bool model_geometry(ModelGPU *g, const ModelVertex *vertices, uint32_t count,
                    const uint32_t *indices, uint32_t indexCount) {
    g->indexCount = indexCount;
    g->vertices = gpu::create_gpu_heap(g->device, sizeof(*vertices) * count);
    g->indices = gpu::create_gpu_heap(g->device, sizeof(*indices) * indexCount);
    if (!g->vertices.range.cpu || !g->indices.range.cpu) return false;
    std::memcpy(g->vertices.range.cpu, vertices, g->vertices.range.size);
    std::memcpy(g->indices.range.cpu, indices, g->indices.range.size);
    return true;
}

bool model_image(ModelGPU *g, uint32_t slot, const uint8_t *bytes, size_t length, bool srgb, bool astc, bool gpuUASTC, bool preferETC) {
    if (slot >= g->images.size()) return false;
    Image &image = g->images[slot];
    if (image.texture) return false;
    using Clock = std::chrono::steady_clock;
    auto start = Clock::now();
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
    if (!ktxOK(ktxTexture_LoadImageData(ktxTexture(raw), nullptr, 0))) return false;
    auto loaded = Clock::now();
    auto target = etc ? KTX_TTF_ETC1_RGB : (astc ? KTX_TTF_ASTC_4x4_RGBA : KTX_TTF_RGBA32);
    if (transcode && !compute && !ktxOK(ktxTexture2_TranscodeBasis(raw, target, 0))) return false;
    const auto layout = gpu::get_texture_format_info(format);
    auto transcoded = Clock::now();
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
    image.staging = gpu::create_gpu_heap(g->device, total);
    if (!image.staging.range.cpu || !image.allocate(g->device, {.extent = {raw->baseWidth, raw->baseHeight, 1},
        .mip_levels = raw->numLevels, .format = format, .usage = sampleUsage})) return false;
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
    if (compute) {
        if (!g->compute) g->compute = gpu::create_compute_pso(g->device,
            {{model_shader, model_shader_len}, "convertUASTC", {64, 1, 1}});
        struct BlockBatch { void *blocks; uint32_t count; };
        const BlockBatch batch{image.staging.range.gpu, static_cast<uint32_t>(total / 16)};
        image.computeRoot = gpu::create_gpu_heap(g->device, sizeof(batch));
        if (!g->compute || !image.computeRoot.range.cpu) return false;
        std::memcpy(image.computeRoot.range.cpu, &batch, sizeof(batch));
        image.reference = owner.release();
    }
    gpu::write_texture_descriptor(g->descriptors, slot, image.texture, gpu::TextureDescriptorType::sampled);
    std::printf("image slot=%u converter=%s format=%s_%s levels=%u payload_bytes=%zu staging_bytes=%zu load_ms=%.3f transcode_ms=%.3f stage_ms=%.3f\n",
                slot, compute ? "metal" : (transcode ? "libktx" : "native"), etc ? "etc2rgb" : (astc ? "astc4x4" : "rgba8"), srgb ? "srgb" : "linear", raw->numLevels, payload, total,
                std::chrono::duration<double, std::milli>(loaded-start).count(),
                std::chrono::duration<double, std::milli>(transcoded-loaded).count(),
                std::chrono::duration<double, std::milli>(Clock::now()-transcoded).count());
    return true;
}

bool model_draw(ModelGPU *g, const ModelMaterial *material, simd_float4 background) {
    const Draw draw{*material, g->vertices.range.gpu};
    std::memcpy(g->root.range.cpu, &draw, sizeof(draw));
    auto *cmd = gpu::begin_commands(g->pool);
    if (!cmd) return false;
    gpu::write_timestamp(cmd, &g->timestamps[0]);
    if (g->compute) {
        gpu::bind_pso(cmd, g->compute);
        for (const auto &image : g->images) {
            if (!image.computeRoot.owner) continue;
            const auto blocks = static_cast<uint32_t>(image.staging.range.size / 16);
            gpu::dispatch(cmd, image.computeRoot.range.gpu, {(blocks + 63) / 64, 1, 1});
        }
        gpu::barrier(cmd, gpu::Stage::compute, gpu::Access::shader_write, gpu::Stage::transfer, gpu::Access::transfer_read);
    }
    gpu::write_timestamp(cmd, &g->timestamps[1]);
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
    gpu::write_timestamp(cmd, &g->timestamps[2]);
    gpu::initialize_texture(cmd, g->color.texture);
    gpu::initialize_texture(cmd, g->depth.texture);
    gpu::set_texture_descriptor_heap(cmd, g->descriptors);
    const gpu::ColorAttachment color{.render_view = g->colorView, .load = gpu::LoadOp::clear, .clear = {background.x, background.y, background.z, background.w}};
    gpu::begin_render_pass(cmd, {.colors = {color}, .depth = {.render_view = g->depthView, .load = gpu::LoadOp::clear}});
    gpu::bind_pso(cmd, g->pipeline);
    gpu::set_depth_stencil(cmd, {.depth_test = true, .depth_write = true});
    gpu::draw_indexed(cmd, g->root.range.gpu, gpu::gpu_range(g->indices), gpu::IndexType::uint32, g->indexCount);
    gpu::end_render_pass(cmd);
    gpu::write_timestamp(cmd, &g->timestamps[3]);
    g->complete(cmd);
    return true;
}

bool model_readback(ModelGPU *g, uint8_t *rgba) {
    gpu::read_timestamps(g->pool);
    const auto &t = g->timestamps;
    const double ms = gpu::get_device_caps(g->device).timestamp_period_ns / 1e6;
    if (t[0] && std::is_sorted(t.begin(), t.end())) {
        std::printf("gpu_compute_ms=%.3f gpu_upload_ms=%.3f gpu_draw_ms=%.3f\n",
                    (t[1]-t[0])*ms, (t[2]-t[1])*ms, (t[3]-t[2])*ms);
    }
    // After the timed frame, verify every uploaded mip against its CPU payload.
    size_t frameBytes = size_t(g->width) * g->height * 4;
    size_t size = frameBytes;
    for (const auto &image : g->images) size = std::max<size_t>(size, image.staging.range.size);
    auto buffer = gpu::create_gpu_heap(g->device, size, gpu::MemoryType::readback);
    if (!buffer.range.cpu) return false;
    bool ok = true;
    for (const auto &image : g->images) {
        if (!image.texture) continue;
        gpu::reset_command_pool(g->pool);
        auto *cmd = gpu::begin_commands(g->pool);
        if (!cmd) { ok = false; break; }
        for (uint32_t i = 0; i < image.mips.size(); ++i) {
            const auto mip = image.mips[i];
            gpu::copy_texture_to_memory(cmd, image.texture, {buffer.range.gpu + mip.offset, mip.size},
                                        {.mip_level = i, .row_pitch_bytes = mip.pitch});
        }
        gpu::barrier(cmd, gpu::Stage::transfer, gpu::Access::transfer_write, gpu::Stage::host, gpu::Access::host_read);
        g->complete(cmd);
        if (image.reference && !ktxOK(ktxTexture2_TranscodeBasis(image.reference, KTX_TTF_ASTC_4x4_RGBA, 0))) { ok = false; break; }
        for (uint32_t i = 0; i < image.mips.size(); ++i) {
            auto mip = image.mips[i];
            const byte *expected = image.staging.range.cpu + mip.offset;
            if (image.reference) {
                size_t offset{};
                if (!ktxOK(ktxTexture_GetImageOffset(ktxTexture(image.reference), i, 0, 0, &offset)) ||
                    offset > image.reference->dataSize || mip.size > image.reference->dataSize - offset) { ok = false; break; }
                expected = image.reference->pData + offset;
            }
            if (std::memcmp(buffer.range.cpu + mip.offset, expected, mip.size)) {
                std::fprintf(stderr, "Mip %u differs from reference\n", i);
                ok = false;
            }
        }
    }
    if (ok) {
        gpu::reset_command_pool(g->pool);
        auto *cmd = gpu::begin_commands(g->pool);
        if (cmd) {
            gpu::copy_texture_to_memory(cmd, g->color.texture, gpu::gpu_range(buffer));
            gpu::barrier(cmd, gpu::Stage::transfer, gpu::Access::transfer_write, gpu::Stage::host, gpu::Access::host_read);
            g->complete(cmd);
            std::memcpy(rgba, buffer.range.cpu, frameBytes);
        } else ok = false;
    }
    gpu::destroy_gpu_heap(buffer);
    return ok;
}
