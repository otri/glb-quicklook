#include <metal_stdlib>
using namespace metal;
#include "SliceJob.h"

namespace {
struct Reader {
    device const uint *words;
    uint cursor, end;
    bool valid;

    uint peek() const {
        uint i = cursor >> 5, shift = cursor & 31;
        return (words[i] >> shift) | (shift ? words[i + 1] << (32 - shift) : 0u);
    }
    void consume(uint count) {
        if (!count || count > end - cursor) valid = false;
        else cursor += count;
    }
    uint symbol(device const SliceJob &job, uint model) {
        uint bits = peek();
        int entry = int(job.data[job.tables.lookup[model] + (bits & 1023)]);
        if (entry >= 0) {
            consume(uint(entry) >> 16);
            return uint(entry) & 65535;
        }
        uint n = 10;
        while (entry < 0 && n < 16) {
            entry = int(job.data[job.tables.tree[model] + uint(~entry) + ((bits >> n) & 1)]);
            ++n;
        }
        if (entry < 0) valid = false;
        consume(n);
        return uint(max(entry, 0));
    }
    uint run(uint width, uint maximum) {
        uint value = 0, mask = (1u << width) - 1;
        for (uint shift = 0; shift < 32; shift += width) {
            uint bits = peek();
            consume(width + 1);
            uint part = bits & mask;
            if (!valid || part > (maximum >> shift)) break;
            value |= part << shift;
            if (!(bits & (mask + 1)) && value <= maximum) return value;
        }
        valid = false;
        return 0;
    }
};
}

// Each workgroup starts at a real RGB slice boundary. Only its reader advances
// the variable-length stream and mutates the predictor and selector histories.
kernel void decodeETC1SSlices(device SliceJob *jobs [[buffer(0)]],
                              uint group [[threadgroup_position_in_grid]],
                              uint lane [[thread_index_in_threadgroup]]) {
    device SliceJob &job = jobs[group];
    threadgroup ushort history[8192], row[4096];
    threadgroup uchar predictions[2048];
    for (uint i = lane; i < job.tables.historyCount; i += 32) history[i] = 0;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (lane) return;
    job.success = 0;
    Reader r{job.data + job.stream, 0, job.byteCount * 8, true};
    const uint w = job.widthBlocks, h = job.heightBlocks, total = w * h;
    const uint ne = job.tables.endpointCount, ns = job.tables.selectorCount, nh = job.tables.historyCount;
    uint previous = 0, predBits = 0, lastPred = 0, repeats = 0, selectorRun = 0, rover = nh / 2;
    for (uint y = 0; y < h; ++y) {
        uint upperLeft = 0;
        for (uint x = 0; x < w; ++x) {
            if (!(x & 1)) {
                if (y & 1) predBits = predictions[x / 2];
                else {
                    if (repeats) --repeats;
                    else {
                        uint v = r.symbol(job, 0);
                        if (v == 256) repeats = r.run(4, total) + 2;
                        else if (v < 256) lastPred = v;
                        else return;
                    }
                    predBits = lastPred;
                    predictions[x / 2] = uchar(predBits >> 4);
                }
            }
            uint pred = predBits & 3;
            predBits >>= 2;
            uint upper = y ? row[x] : 0, endpoint = previous;
            switch (pred) {
            case 0: if (!x) return; break;
            case 1: if (!y) return; endpoint = upper; break;
            case 2: if (!x || !y) return; endpoint = upperLeft; break;
            default:
                endpoint += r.symbol(job, 1);
                if (endpoint >= ne) endpoint -= ne;
            }
            upperLeft = upper;
            row[x] = ushort(endpoint);
            previous = endpoint;
            uint sym = ns;
            if (selectorRun) --selectorRun;
            else {
                sym = r.symbol(job, 2);
                if (sym == ns + nh) {
                    uint runCode = r.symbol(job, 3);
                    if (runCode > 63) return;
                    uint length = (runCode == 63 ? r.run(7, total) : runCode) + 3;
                    if (length > total) return;
                    selectorRun = length - 1;
                    sym = ns;
                }
            }
            uint selector = sym;
            if (sym >= ns) {
                uint i = sym - ns;
                if (i >= nh) return;
                selector = history[i];
                if (i) { history[i] = history[i / 2]; history[i / 2] = ushort(selector); }
            } else {
                history[rover++] = ushort(selector);
                if (rover == nh) rover = nh / 2;
            }
            if (!r.valid || endpoint >= ne || selector >= ns) return;
            uint offset = 2 * (y * w + x);
            job.output[offset] = job.data[job.tables.endpoints + endpoint];
            job.output[offset + 1] = job.data[job.tables.selectors + selector];
        }
    }
    job.success = repeats == 0;
}
