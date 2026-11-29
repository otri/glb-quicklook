// Extend the pinned Metal backend where its allocation registry and residency set are visible.
#include "NoGraphicsAPIMetal.mm"
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

namespace gpu {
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
