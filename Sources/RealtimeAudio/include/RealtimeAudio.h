#pragma once
#include <CoreAudio/CoreAudio.h>
#include <stdint.h>
#include <stdbool.h>

// Single producer / single consumer. All storage is allocated before AudioDeviceStart.
typedef struct CRAudioRing CRAudioRing;
typedef struct {
    uint64_t hostTime;
    uint32_t frames;
    double sampleRate;
} CRPacketInfo;

CRAudioRing *CRRingCreate(uint32_t slots, uint32_t maxFrames);
void CRRingDestroy(CRAudioRing *ring);
bool CRRingPushMono(CRAudioRing *ring, const float *samples, uint32_t frames, uint64_t hostTime, double sampleRate);
bool CRRingPop(CRAudioRing *ring, float *destination, uint32_t capacity, CRPacketInfo *info);
uint64_t CRRingDroppedFrames(CRAudioRing *ring);
uint64_t CRRingCallbacks(CRAudioRing *ring);
uint64_t CRRingTimestampFallbacks(CRAudioRing *ring);

typedef struct CRCaptureContext CRCaptureContext;
CRCaptureContext *CRCaptureContextCreate(CRAudioRing *ring, AudioStreamBasicDescription format, bool firstChannelOnly);
void CRCaptureContextDestroy(CRCaptureContext *context);
OSStatus CRCaptureIOProc(AudioObjectID device, const AudioTimeStamp * _Nonnull now,
                        const AudioBufferList * _Nonnull input, const AudioTimeStamp * _Nonnull inputTime,
                        AudioBufferList * _Nonnull output, const AudioTimeStamp * _Nonnull outputTime, void * _Nullable context);
double CRHostSeconds(uint64_t ticks);
