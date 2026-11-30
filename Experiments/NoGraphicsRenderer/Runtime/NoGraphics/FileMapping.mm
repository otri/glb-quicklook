#import <IOSurface/IOSurface.h>
#import <MetalKit/MetalKit.h>
#import <ImageIO/ImageIO.h>
// Extend the pinned Metal backend where its allocation registry and residency set are visible.
#include "NoGraphicsAPIMetal.mm"
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

namespace gpu {
// Descriptor bits match the Swift material loader. Zero in the draw constants
// selects the shader's existing inline sampler and never allocates an object.
uint64_t make_material_sampler(Device *device, unsigned bits, void **owner) {
    static const MTLSamplerAddressMode address[] = {
        MTLSamplerAddressModeRepeat, MTLSamplerAddressModeClampToEdge, MTLSamplerAddressModeMirrorRepeat
    };
    auto descriptor = [MTLSamplerDescriptor new];
    descriptor.supportArgumentBuffers = YES;
    descriptor.sAddressMode = address[bits & 3];
    descriptor.tAddressMode = address[(bits >> 2) & 3];
    descriptor.minFilter = bits & 16 ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    descriptor.magFilter = bits & 32 ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    descriptor.mipFilter = static_cast<MTLSamplerMipFilter>(bits >> 6);
    auto state = [device->metal newSamplerStateWithDescriptor:descriptor];
    [descriptor release];
    *owner = state;
    return state ? state.gpuResourceID._impl : 0;
}

void release_material_sampler(void *owner) { [(id<MTLSamplerState>)owner release]; }

// Decode embedded raster images into mipmapped textures and bind their sampling views.
Texture *load_raster(TextureDescriptorHeap *heap, uint32 index, const uint8_t *bytes, size_t length, bool srgb) {
    auto device = heap->device;
    @autoreleasepool {
        auto data = [NSData dataWithBytesNoCopy:const_cast<uint8_t *>(bytes) length:length freeWhenDone:NO];
        auto source = CGImageSourceCreateWithData((CFDataRef)data, nullptr);
        if (!source) return nullptr;
        auto image = CGImageSourceCreateImageAtIndex(source, 0, nullptr);
        CFRelease(source);
        if (!image) return nullptr;
        auto loader = [[MTKTextureLoader alloc] initWithDevice:device->metal];
        auto options = @{MTKTextureLoaderOptionSRGB: @(srgb), MTKTextureLoaderOptionGenerateMipmaps: @YES,
                         MTKTextureLoaderOptionTextureUsage: @(MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView)};
        auto texture = [loader newTextureWithCGImage:image options:options error:nullptr];
        [loader release];
        CGImageRelease(image);
        if (!texture) return nullptr;
        Format format;
        switch (texture.pixelFormat) {
            case MTLPixelFormatR8Unorm: format = Format::r8_unorm; break;
            case MTLPixelFormatR8Unorm_sRGB: format = Format::r8_srgb; break;
            case MTLPixelFormatRG8Unorm: format = Format::rg8_unorm; break;
            case MTLPixelFormatRG8Unorm_sRGB: format = Format::rg8_srgb; break;
            case MTLPixelFormatRGBA8Unorm: format = Format::rgba8_unorm; break;
            case MTLPixelFormatRGBA8Unorm_sRGB: format = Format::rgba8_srgb; break;
            case MTLPixelFormatBGRA8Unorm: format = Format::bgra8_unorm; break;
            case MTLPixelFormatBGRA8Unorm_sRGB: format = Format::bgra8_srgb; break;
            default: [texture release]; return nullptr;
        }
        auto view = [MTLTextureViewDescriptor new];
        view.pixelFormat = texture.pixelFormat;
        view.textureType = texture.textureType;
        view.levelRange = NSMakeRange(0, texture.mipmapLevelCount);
        view.sliceRange = NSMakeRange(0, 1);
        // ImageIO grayscale samples supply every color channel. In particular,
        // glTF reads roughness from green even when the source JPEG is grayscale.
        if (format == Format::r8_unorm || format == Format::r8_srgb ||
            format == Format::rg8_unorm || format == Format::rg8_srgb) {
            bool hasAlpha = format == Format::rg8_unorm || format == Format::rg8_srgb;
            view.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleRed,
                MTLTextureSwizzleRed, hasAlpha ? MTLTextureSwizzleGreen : MTLTextureSwizzleOne);
        }
        auto resource = [heap->pool setTextureView:texture descriptor:view atIndex:index];
        [view release];
        if (!resource._impl) { [texture release]; return nullptr; }
        add_resident(device, texture);
        return new Texture{.device = device, .texture = texture, .desc = {
            .extent = {uint32(texture.width), uint32(texture.height), 1},
            .mip_levels = uint32(texture.mipmapLevelCount), .format = format, .usage = TextureUsage::sampled}};
    }
}

void release_raster(Texture *texture) {
    remove_resident(texture->device, texture->texture);
    [texture->texture release];
    delete texture;
}

// Core Animation retains the completed IOSurface for the remote Finder view.
RenderView *surface_view(Device *device, void *surface, uint32x2 *size) {
    auto io = static_cast<IOSurfaceRef>(surface);
    if (!io || IOSurfaceGetPixelFormat(io) != 'BGRA') return nullptr;
    *size = {uint32(IOSurfaceGetWidth(io)), uint32(IOSurfaceGetHeight(io))};
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB
        width:size->x height:size->y mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageRenderTarget;
    auto texture = [device->metal newTextureWithDescriptor:desc iosurface:io plane:0];
    if (!texture) return nullptr;
    add_resident(device, texture);
    return new RenderView{.texture = texture};
}

void release_surface_view(Device *device, RenderView *view) {
    remove_resident(device, view->texture);
    destroy_render_view(view);
}

// The Metal buffer takes ownership of the mapping only on success.
GpuHeap import_mapping(Device *device, void *bytes, size_t size) {
    size_t page = getpagesize();
    if (!size || size > UINT32_MAX) return {};
    size_t span = (size + page - 1) / page * page;
    if (span > device->metal.maxBufferLength) return {};
    auto buffer = [device->metal newBufferWithBytesNoCopy:bytes length:span
        options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked
        deallocator:^(void *ptr, NSUInteger length) { munmap(ptr, length); }];
    if (!buffer) return {};
    auto owner = new GpuHeapOwner{.device = device, .buffer = buffer};
    owner->record = device->buffer_map.insert(buffer.gpuAddress, size, reinterpret_cast<uintptr>(buffer));
    add_resident(device, buffer);
    return {{static_cast<byte *>(bytes), reinterpret_cast<byte *>(buffer.gpuAddress), size}, owner};
}

GpuHeap map_file(Device *device, const char *path, size_t size) {
    const size_t page = getpagesize();
    if (!size || size > UINT32_MAX) return {};
    const size_t span = (size + page - 1) / page * page;
    if (span > device->metal.maxBufferLength) return {};
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return {};
    struct stat status{};
    void *bytes = MAP_FAILED;
    if (fstat(fd, &status) == 0 && S_ISREG(status.st_mode) && status.st_size == size)
        bytes = mmap(nullptr, span, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
    close(fd);
    if (bytes == MAP_FAILED) return {};
    auto result = import_mapping(device, bytes, size);
    if (!result.owner) munmap(bytes, span);
    return result;
}

void release_mapping(GpuHeap file) {
    if (!file.owner) return;
    auto owner = file.owner;
    owner->device->buffer_map.remove(owner->record);
    remove_resident(owner->device, owner->buffer);
    [owner->buffer release];
    delete owner;
}
}
