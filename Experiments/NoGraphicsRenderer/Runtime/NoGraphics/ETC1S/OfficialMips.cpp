#include "OfficialMips.h"
#include <basisu_transcoder.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <algorithm>
#include <chrono>
#include <mutex>

void initializeOfficialBasis() {
    static std::once_flag once;
    std::call_once(once, basist::basisu_transcoder_init);
}

namespace {
using Clock = std::chrono::steady_clock;
using Milliseconds = std::chrono::duration<double, std::milli>;

struct MipRange {
    basist::ktx2_transcoder &transcoder;
    OfficialMips &out;
    uint32_t first, end;
    bool timed, ok{};
    int startCPU{-1}, endCPU{-1};
    Clock::time_point finished{};
};

int currentCPU() {
    size_t cpu;
    return pthread_cpu_number_np(&cpu) == 0 ? static_cast<int>(cpu) : -1;
}

void decodeRange(void *context) {
    auto &job = *static_cast<MipRange *>(context);
    basist::ktx2_transcoder_state state{};
    state.clear();
    if (job.timed) job.startCPU = currentCPU();
    for (uint32_t i = job.first; i < job.end; ++i) {
        auto &blocks = job.out.levels[i];
        if (!job.transcoder.transcode_image_level(i, 0, 0, blocks.data(), uint32_t(blocks.size() / 8),
                basist::transcoder_texture_format::cTFETC1_RGB, 0, 0, 0, -1, -1, &state)) return;
    }
    if (job.timed) {
        job.finished = Clock::now();
        job.endCPU = currentCPU();
    }
    job.ok = true;
}
}

bool transcodeOfficialMips(OfficialMips &out, const ModelTextureSource &src,
                           uint32_t width, uint32_t height, uint32_t levels, bool parallel, bool timed) {
    initializeOfficialBasis();
    basist::ktx2_transcoder transcoder;
    if (src.length > UINT32_MAX || !transcoder.init(src.bytes, uint32_t(src.length)) ||
        transcoder.get_levels() != levels || transcoder.get_width() != width || transcoder.get_height() != height ||
        !transcoder.start_transcoding() || transcoder.is_video()) return false;
    out.levels.resize(levels);
    for (uint32_t i = 0; i < levels; ++i) {
        const size_t columns = (std::max(1u, width >> i) + 3) / 4;
        const size_t rows = (std::max(1u, height >> i) + 3) / 4;
        out.levels[i].resize(columns * rows * 8);
    }
    const bool hasHelper = parallel && levels > 1;
    MipRange owner{transcoder, out, 0, hasHelper ? 1u : levels, timed};
    if (!hasHelper) {
        decodeRange(&owner);
        return owner.ok;
    }
    // One helper handles the entire tail. Both jobs share read-only codebooks.
    MipRange helper{transcoder, out, 1, levels, timed};
    auto group = dispatch_group_create();
    dispatch_group_async_f(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), &helper, decodeRange);
    decodeRange(&owner);
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    dispatch_release(group);
    if (timed && owner.ok && helper.ok) {
        out.schedule = {true, owner.startCPU, owner.endCPU, helper.startCPU, helper.endCPU,
                        Milliseconds(helper.finished - owner.finished).count()};
    }
    return owner.ok && helper.ok;
}
