#include <metal_stdlib>
using namespace metal;

struct ETCBatch {
    device uint2 *output;
    device const uint *indices, *endpoints, *selectors;
    uint count;
};

kernel void packETC1S(constant ETCBatch &batch [[buffer(0)]], uint id [[thread_position_in_grid]]) {
    if (id >= batch.count) return;
    const uint indices = batch.indices[id];
    batch.output[id] = uint2(batch.endpoints[indices & 65535], batch.selectors[indices >> 16]);
}
