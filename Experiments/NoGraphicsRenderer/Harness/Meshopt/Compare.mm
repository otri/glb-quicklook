#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "GroupDirectory.h"
#include "meshoptimizer.h"
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <vector>
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>

using Buffer = id<MTLBuffer>;
using Pipeline = id<MTLComputePipelineState>;
using Clock = std::chrono::steady_clock;
static double ms(Clock::time_point since) { return std::chrono::duration<double,std::milli>(Clock::now()-since).count(); }
static void require(bool ok, const char *what) {
    if (!ok) { fprintf(stderr, "%s\n", what); exit(1); }
}
struct Params { uint32_t start, count, stride, tiles, seed, oct; };
struct View {
    Params p;
    uint32_t length;
    bool triangles;
    Buffer output, directory, carry;
    std::vector<uint8_t> reference;
};

static void cpu(const View &v, const uint8_t *file) {
    const Params &p = v.p;
    int result = v.triangles ? meshopt_decodeIndexBuffer(v.output.contents, p.count, p.stride, file+p.start, v.length)
                             : meshopt_decodeVertexBuffer(v.output.contents, p.count, p.stride, file+p.start, v.length);
    require(result == 0, "meshopt rejected input");
    if (p.oct) meshopt_decodeFilterOct(v.output.contents, p.count, p.stride);
}

static Buffer mapFile(id<MTLDevice> device, const char *path, size_t &length) {
    int fd = open(path, O_RDONLY);
    struct stat st{};
    require(fd >= 0 && fstat(fd,&st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0 && st.st_size <= UINT32_MAX, "Invalid file");
    length = st.st_size;
    size_t page = getpagesize(), span = (length + page - 1) / page * page;
    void *memory = mmap(nullptr, span, PROT_READ|PROT_WRITE, MAP_PRIVATE, fd, 0);
    close(fd);
    require(memory != MAP_FAILED, "mmap failed");
    Buffer result = [device newBufferWithBytesNoCopy:memory length:span options:MTLResourceStorageModeShared
        deallocator:^(void *p, NSUInteger n){ munmap(p,n); }];
    require(result != nil, "Metal file import failed");
    return result;
}

int main(int argc, char **argv) { @autoreleasepool {
    require(argc == 7, "Usage: compare metallib model.glb four offset,length,count,stride,kind descriptors");
    auto device = MTLCreateSystemDefaultDevice();
    auto queue = [device newCommandQueue];
    NSError *error = nil;
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
    auto library = [device newLibraryWithURL:url error:&error];
    Pipeline pipelines[3];
    unsigned i = 0;
    for (NSString *name in @[@"unpackGroups", @"prefixTiles", @"finishVertices"]) {
        pipelines[i] = [device newComputePipelineStateWithFunction:[library newFunctionWithName:name] error:&error];
        require(pipelines[i] != nil && pipelines[i].threadExecutionWidth == 32, "Expected Apple SIMD32 pipeline");
        ++i;
    }
    size_t length = 0;
    Buffer file = mapFile(device, argv[2], length);
    const auto *bytes = static_cast<const uint8_t *>(file.contents);
    std::vector<View> views;
    size_t triangle = SIZE_MAX;
    for (int k = 3; k < argc; ++k) {
        View v{};
        unsigned kind;
        auto &p = v.p;
        require(sscanf(argv[k], "%u,%u,%u,%u,%u", &p.start,&v.length,&p.count,&p.stride,&kind) == 5, "Invalid descriptor");
        require(p.start <= length && v.length <= length-p.start && v.length > p.stride &&
                p.count && p.count < (1u<<25) && kind <= 2, "Invalid stream bounds");
        v.triangles = kind == 2;
        if (v.triangles) {
            require(triangle == SIZE_MAX && (p.stride==2 || p.stride==4) && p.count%3==0, "Invalid topology");
            triangle = views.size();
        } else require((p.stride==4 || p.stride==8) && (!kind || p.stride==4), "Invalid attribute layout");
        p.oct = kind == 1;
        p.seed = p.start + v.length - p.stride;
        p.tiles = (p.count + 511) / 512;
        v.output = [device newBufferWithLength:size_t(p.count)*p.stride options:MTLResourceStorageModeShared];
        if (!v.triangles) {
            v.directory = [device newBufferWithLength:size_t(p.tiles)*p.stride*32*4 options:MTLResourceStorageModeShared];
            v.carry = [device newBufferWithLength:size_t(p.tiles)*p.stride options:MTLResourceStorageModePrivate];
        }
        require(v.output && (v.triangles || (v.directory && v.carry)), "Allocation failed");
        cpu(v, bytes);
        auto *out = static_cast<const uint8_t *>(v.output.contents);
        v.reference.assign(out, out + v.output.length);
        views.push_back(std::move(v));
    }
    require(triangle != SIZE_MAX, "Missing topology");
    const auto *streams = views.data();
    auto workers = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    for (int round = -1; round < 18; ++round) { @autoreleasepool {
        double serial = 0, indices = 0, attributes = 0, parallel = 0, hybrid = 0, directory = 0, gpu = 0;
        unsigned maxNormalError = 0;
        for (int step = 0; step < 3; ++step) {
            int mode = (round + 1 + step) % 3;
            for (auto &v : views) memset(v.output.contents, 0xcd, v.output.length);
            const auto start = Clock::now();
            if (mode == 0) {
                cpu(views[triangle],bytes);
                indices = ms(start);
                for (auto &v : views) if (!v.triangles) cpu(v,bytes);
                serial = ms(start);
                attributes = serial - indices;
            } else if (mode == 1) {
                dispatch_apply(views.size(),workers,^(size_t k){ cpu(streams[k],bytes); });
                parallel = ms(start);
            } else {
                for (auto &v : views) if (!v.triangles) {
                    require(locateGroups(bytes + v.p.start, v.length, v.p.count, v.p.stride,
                                         static_cast<uint32_t *>(v.directory.contents)), "Invalid v0 group directory");
                }
                directory = ms(start);
                auto cmd = [queue commandBuffer];
                // Separate encoders give a tracked producer/consumer dependency between passes.
                for (int pass = 0; pass < 3; ++pass) {
                    auto encoder = [cmd computeCommandEncoder];
                    [encoder setComputePipelineState:pipelines[pass]];
                    [encoder setBuffer:file offset:0 atIndex:0];
                    for (auto &v : views) if (!v.triangles) {
                        [encoder setBuffer:v.directory offset:0 atIndex:1];
                        [encoder setBuffer:v.output offset:0 atIndex:2];
                        [encoder setBuffer:v.carry offset:0 atIndex:3];
                        [encoder setBytes:&v.p length:sizeof(v.p) atIndex:4];
                        unsigned threads = pass == 0 ? v.p.tiles * v.p.stride * 32 : pass == 1 ? v.p.stride : v.p.count;
                        [encoder dispatchThreads:MTLSizeMake(threads,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
                    }
                    [encoder endEncoding];
                }
                [cmd commit];
                cpu(views[triangle],bytes);
                [cmd waitUntilCompleted];
                hybrid = ms(start);
                require(cmd.status == MTLCommandBufferStatusCompleted, "GPU failed");
                gpu = (cmd.GPUEndTime - cmd.GPUStartTime) * 1e3;
            }
            // All three routes overwrite the same output buffers. Verify each before reuse.
            for (auto &v : views) {
                auto *out = static_cast<const uint8_t *>(v.output.contents);
                if (!memcmp(out,v.reference.data(),v.output.length)) continue;
                require(mode == 2 && v.p.oct, "Decoded attribute or topology mismatch");
                for (size_t b = 0; b < v.output.length; ++b) {
                    unsigned e = abs(int(int8_t(out[b])) - int(int8_t(v.reference[b])));
                    require(e <= 1 && (b%4 != 3 || e == 0), "Octahedral normal mismatch");
                    maxNormalError = std::max(maxNormalError,e);
                }
            }
        }
        if (round >= 0) printf("%d,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%u\n",
            round,serial,indices,attributes,parallel,hybrid,directory,gpu,maxNormalError);
    }}
    return 0;
}}
