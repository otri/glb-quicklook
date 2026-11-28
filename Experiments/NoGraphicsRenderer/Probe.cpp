#include <NoGraphicsAPI/NoGraphicsAPI.hpp>
#include <array>
#include <cstdio>
#include <cstring>
#include "packed_shader.h"

namespace {
constexpr uint32 width = 64;
constexpr uint32 rowBytes = width * 4;
constexpr uint32 textureSlot = 1;
using Pixel = std::array<byte, 4>;

struct Probe {
    gpu::Device* device{};
    gpu::TimelineSemaphore* timeline{};
    gpu::CommandPool* pool{};
    gpu::TextureDescriptorHeap* descriptors{};
    gpu::GpuHeap upload{}, readback{};
    gpu::TextureHeap sourceHeap{}, targetHeap{};
    gpu::Texture* source{};
    gpu::Texture* target{};
    gpu::RenderView* view{};
    gpu::PSO* pipeline{};

    ~Probe() {
        gpu::destroy_command_pool(pool);
        gpu::destroy_timeline_semaphore(timeline);
        gpu::destroy_pso(pipeline);
        gpu::destroy_texture_descriptor_heap(descriptors);
        gpu::destroy_render_view(view);
        gpu::destroy_texture(target);
        gpu::destroy_texture(source);
        gpu::destroy_texture_heap(targetHeap);
        gpu::destroy_texture_heap(sourceHeap);
        gpu::destroy_gpu_heap(readback);
        gpu::destroy_gpu_heap(upload);
        gpu::destroy_device(device);
    }

    gpu::Texture* makeTexture(const gpu::TextureDesc& desc, gpu::TextureHeap& heap) {
        const auto size = gpu::get_texture_size_align(device, desc);
        if (!size.size) return nullptr;
        heap = gpu::create_texture_heap(device, size.size);
        return heap.owner ? gpu::create_texture(device, desc, heap, 0) : nullptr;
    }

    bool render() {
        device = gpu::create_device().device;
        if (!device) return false;
        source = makeTexture({.usage = gpu::TextureUsage::sampled | gpu::TextureUsage::transfer_destination}, sourceHeap);
        target = makeTexture({.extent = {width, width, 1},
                              .usage = gpu::TextureUsage::color_attachment | gpu::TextureUsage::transfer_source}, targetHeap);
        if (!source || !target) return false;
        view = gpu::create_render_view(target);
        descriptors = gpu::create_texture_descriptor_heap(device, textureSlot + 1);
        upload = gpu::create_gpu_heap(device, 512);
        readback = gpu::create_gpu_heap(device, width * rowBytes, gpu::MemoryType::readback);
        pool = gpu::create_command_pool(device);
        timeline = gpu::create_timeline_semaphore(device);
        const gpu::ColorTargetDesc colorTarget{.format = gpu::Format::rgba8_unorm};
        const gpu::ByteSpan library{packed_shader, packed_shader_len};
        pipeline = gpu::create_graphics_pso(device, {
            .vertex = {library, "triangleVertex"}, .fragment = {library, "packedMaterial"}, .color_targets = {colorTarget}});
        if (!view || !descriptors || !upload.range.cpu || !readback.range.cpu || !pool || !timeline || !pipeline) return false;

        // First 256 bytes stage the texel. The draw root follows at an aligned GPU address.
        constexpr uint32 rootOffset = 256;
        constexpr Pixel packed{7, 83, 197, 255};
        std::memcpy(upload.range.cpu, packed.data(), packed.size());
        std::memcpy(upload.range.cpu + rootOffset, &textureSlot, sizeof(textureSlot));
        gpu::write_texture_descriptor(descriptors, textureSlot, source, gpu::TextureDescriptorType::sampled);

        auto* commands = gpu::begin_commands(pool);
        if (!commands) return false;
        gpu::initialize_texture(commands, source);
        gpu::initialize_texture(commands, target);
        gpu::copy_memory_to_texture(commands, {upload.range.gpu, rootOffset}, source, {.row_pitch_bytes = 256});
        gpu::barrier(commands, gpu::Stage::transfer, gpu::Access::transfer_write, gpu::Stage::fragment, gpu::Access::shader_read);
        gpu::set_texture_descriptor_heap(commands, descriptors);
        const gpu::ColorAttachment color{.render_view = view, .load = gpu::LoadOp::clear, .clear = {0, 0, 0, 1}};
        gpu::begin_render_pass(commands, {.colors = {color}});
        gpu::bind_pso(commands, pipeline);
        gpu::draw(commands, upload.range.gpu + rootOffset, 3);
        gpu::end_render_pass(commands);
        gpu::barrier(commands, gpu::Stage::color_output, gpu::Access::color_write, gpu::Stage::transfer, gpu::Access::transfer_read);
        gpu::copy_texture_to_memory(commands, target, gpu::gpu_range(readback));
        gpu::barrier(commands, gpu::Stage::transfer, gpu::Access::transfer_write, gpu::Stage::host, gpu::Access::host_read);
        gpu::end_commands(commands);
        gpu::TimelinePoint done{timeline, 1};
        gpu::submit(device, {.commands = {commands}, .completion = done});
        gpu::wait_timeline(done);

        const auto* center = readback.range.cpu + (width / 2) * rowBytes + (width / 2) * 4;
        constexpr Pixel foreground{packed[1], packed[2], 0, 255}, background{0, 0, 0, 255};
        return std::memcmp(center, foreground.data(), 4) == 0 && std::memcmp(readback.range.cpu, background.data(), 4) == 0;
    }
};
}

int main() {
    gpu::set_error_callback([](const char* message, bool) noexcept { std::fprintf(stderr, "%s\n", message); });
    Probe probe;
    if (!probe.render()) {
        std::fputs("Packed material draw or pixel verification failed.\n", stderr);
        return 1;
    }
    std::puts("Packed material triangle passed foreground and background readback.");
}
