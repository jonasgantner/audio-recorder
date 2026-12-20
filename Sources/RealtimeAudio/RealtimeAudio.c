#include "RealtimeAudio.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <mach/mach_time.h>

struct CRAudioRing {
    uint32_t slots, maxFrames;
    _Atomic uint64_t head, tail, dropped, callbacks, fallback;
    CRPacketInfo *metadata;
    float *samples;
};
struct CRCaptureContext {
    CRAudioRing *ring;
    AudioStreamBasicDescription format;
    bool firstChannelOnly;
    float *scratch;
};

CRAudioRing *CRRingCreate(uint32_t slots, uint32_t maxFrames) {
    if (slots < 2 || !maxFrames) return NULL;
    CRAudioRing *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    r->slots = slots; r->maxFrames = maxFrames;
    r->metadata = calloc(slots, sizeof(CRPacketInfo));
    r->samples = calloc((size_t)slots * maxFrames, sizeof(float));
    if (!r->metadata || !r->samples) { CRRingDestroy(r); return NULL; }
    return r;
}
void CRRingDestroy(CRAudioRing *r) { if (r) { free(r->metadata); free(r->samples); free(r); } }
bool CRRingPushMono(CRAudioRing *r, const float *samples, uint32_t frames, uint64_t host, double rate) {
    atomic_fetch_add_explicit(&r->callbacks, 1, memory_order_relaxed);
    const uint64_t head = atomic_load_explicit(&r->head, memory_order_relaxed);
    const uint64_t tail = atomic_load_explicit(&r->tail, memory_order_acquire);
    if (!frames) return true;
    if (frames > r->maxFrames || head - tail >= r->slots) {
        atomic_fetch_add_explicit(&r->dropped, frames, memory_order_relaxed); return false;
    }
    const uint32_t index = (uint32_t)(head % r->slots);
    memcpy(r->samples + (size_t)index * r->maxFrames, samples, frames * sizeof(float));
    r->metadata[index] = (CRPacketInfo){host, frames, rate};
    atomic_store_explicit(&r->head, head + 1, memory_order_release);
    return true;
}
bool CRRingPop(CRAudioRing *r, float *destination, uint32_t capacity, CRPacketInfo *info) {
    const uint64_t tail = atomic_load_explicit(&r->tail, memory_order_relaxed);
    if (tail == atomic_load_explicit(&r->head, memory_order_acquire)) return false;
    const uint32_t index = (uint32_t)(tail % r->slots);
    *info = r->metadata[index];
    if (capacity < info->frames) return false;
    memcpy(destination, r->samples + (size_t)index * r->maxFrames, info->frames * sizeof(float));
    atomic_store_explicit(&r->tail, tail + 1, memory_order_release);
    return true;
}
uint64_t CRRingDroppedFrames(CRAudioRing *r) { return atomic_load_explicit(&r->dropped, memory_order_relaxed); }
uint64_t CRRingCallbacks(CRAudioRing *r) { return atomic_load_explicit(&r->callbacks, memory_order_relaxed); }
uint64_t CRRingTimestampFallbacks(CRAudioRing *r) { return atomic_load_explicit(&r->fallback, memory_order_relaxed); }
CRCaptureContext *CRCaptureContextCreate(CRAudioRing *r, AudioStreamBasicDescription format, bool first) {
    CRCaptureContext *c = calloc(1, sizeof(*c));
    if (!c) return NULL;
    c->ring = r; c->format = format; c->firstChannelOnly = first;
    c->scratch = calloc(r->maxFrames, sizeof(float));
    if (!c->scratch) { free(c); return NULL; }
    return c;
}
void CRCaptureContextDestroy(CRCaptureContext *c) { if (c) { free(c->scratch); free(c); } }
static float read_sample(const unsigned char *p, const AudioStreamBasicDescription *f, uint32_t storage) {
    if (f->mFormatFlags & kAudioFormatFlagIsFloat) {
        if (f->mBitsPerChannel == 32) { float x; memcpy(&x,p,4); return isfinite(x) ? x : 0; }
        if (f->mBitsPerChannel == 64) { double x; memcpy(&x,p,8); return isfinite(x) ? (float)x : 0; }
    } else if (f->mFormatFlags & kAudioFormatFlagIsSignedInteger) {
        uint32_t bits = f->mBitsPerChannel, value = 0;
        for (uint32_t i=0; i<storage; i++) value |= (uint32_t)p[i] << (i*8);
        if (f->mFormatFlags & kAudioFormatFlagIsAlignedHigh) value >>= storage*8-bits;
        // Explicit sign extension also handles 24-bit samples in 32-bit containers.
        int32_t sample = (int32_t)(value << (32-bits));
        return (float)((double)sample / 2147483648.0);
    }
    return 0;
}
OSStatus CRCaptureIOProc(AudioObjectID device, const AudioTimeStamp *now, const AudioBufferList *input,
                        const AudioTimeStamp *inputTime, AudioBufferList *output, const AudioTimeStamp *outputTime, void *opaque) {
    (void)device; (void)outputTime;
    CRCaptureContext *c = opaque;
    if (output) for (UInt32 b=0;b<output->mNumberBuffers;b++) if(output->mBuffers[b].mData) memset(output->mBuffers[b].mData,0,output->mBuffers[b].mDataByteSize);
    if (!input || !input->mNumberBuffers || !c->format.mBytesPerFrame) return noErr;
    const uint32_t bytes = (c->format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? c->format.mBytesPerFrame : c->format.mBytesPerFrame/c->format.mChannelsPerFrame;
    if (!bytes) return noErr;
    uint32_t frames = 0;
    for (UInt32 b=0;b<input->mNumberBuffers;b++) if (input->mBuffers[b].mData && input->mBuffers[b].mNumberChannels && input->mBuffers[b].mDataByteSize) { frames=input->mBuffers[b].mDataByteSize/(bytes*input->mBuffers[b].mNumberChannels); break; }
    if (!frames) return noErr;
    if (frames > c->ring->maxFrames) { atomic_fetch_add_explicit(&c->ring->dropped,frames,memory_order_relaxed); return noErr; }
    memset(c->scratch,0,frames*sizeof(float));
    uint32_t used=0;
    for (UInt32 b=0;b<input->mNumberBuffers;b++) {
        const AudioBuffer *buffer=&input->mBuffers[b];
        if (!buffer->mData || !buffer->mNumberChannels) continue;
        const uint32_t channels=buffer->mNumberChannels;
        const uint32_t available=buffer->mDataByteSize/(bytes*channels);
        for (uint32_t ch=0;ch<channels;ch++) {
            if (c->firstChannelOnly && used) break;
            const unsigned char *p=buffer->mData;
            for (uint32_t frame=0;frame<frames && frame<available;frame++) c->scratch[frame]+=read_sample(p+(frame*channels+ch)*bytes,&c->format,bytes);
            used++;
        }
        if (c->firstChannelOnly && used) break;
    }
    if (used > 1) for (uint32_t i=0;i<frames;i++) c->scratch[i]/=used;
    uint64_t host=inputTime->mHostTime;
    if (!(inputTime->mFlags & kAudioTimeStampHostTimeValid)) {
        host=(now->mFlags & kAudioTimeStampHostTimeValid) ? now->mHostTime : mach_absolute_time();
        atomic_fetch_add_explicit(&c->ring->fallback,1,memory_order_relaxed);
    }
    CRRingPushMono(c->ring,c->scratch,frames,host,c->format.mSampleRate);
    return noErr;
}
double CRHostSeconds(uint64_t ticks) {
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    return (double)ticks*(double)tb.numer/(double)tb.denom/1e9;
}
