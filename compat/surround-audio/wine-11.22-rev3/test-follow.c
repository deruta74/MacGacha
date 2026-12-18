/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* MacGacha — https://github.com/deruta74/MacGacha */
/* Fake CoreAudio. No audio frameworks are linked and no device is opened. */
#include <AudioUnit/AudioUnit.h>
#include <AudioToolbox/AudioConverter.h>
#include <CoreAudio/CoreAudio.h>
#include <os/lock.h>
#include <assert.h>
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>

typedef unsigned int UINT32;
typedef unsigned char BYTE;
typedef size_t SIZE_T;
typedef int BOOL;
typedef int HRESULT;
typedef unsigned short WCHAR;
enum { S_OK, E_FAIL = -1, E_OUTOFMEMORY = -2 };
#define WARN(...) do { if (0) fprintf(stderr, __VA_ARGS__); } while (0)
static HRESULT osstatus_to_hresult(OSStatus status) { return E_FAIL; }
typedef int EDataFlow;
typedef int AUDCLNT_SHAREMODE;
typedef int64_t REFERENCE_TIME;
enum { eRender, eCapture, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_SHAREMODE_EXCLUSIVE };
enum { MEM_COMMIT, PAGE_READWRITE, MEM_RELEASE };
enum { WAVE_FORMAT_EXTENSIBLE = 0xfffe, KSAUDIO_SPEAKER_7POINT1_SURROUND = 0x63f,
    KSDATAFORMAT_SUBTYPE_IEEE_FLOAT = 3 };
#pragma pack(push, 2)
typedef struct {
    unsigned short wFormatTag, nChannels;
    unsigned nSamplesPerSec, nAvgBytesPerSec;
    unsigned short nBlockAlign, wBitsPerSample, cbSize;
} WAVEFORMATEX;
typedef struct {
    WAVEFORMATEX Format;
    struct { unsigned short wValidBitsPerSample; } Samples;
    UInt32 dwChannelMask;
    __int128 SubFormat;
} WAVEFORMATEXTENSIBLE;
#pragma pack(pop)

#define min(a,b) ((a) < (b) ? (a) : (b))
#define FAILED(x) ((x) < 0)
struct coreaudio_stream {
    os_unfair_lock lock, route_lock;
    struct ca_system *system;
    UINT32 downstream, system_latency;
    float system_master;
    AudioUnit unit, mixer_unit, spatial_mixer, spatial_busy_mixer, spatial_mixers[3];
    AudioDeviceID dev_id, spatial_device;
    unsigned period_frames, cap_bufsize_frames, cap_offs_frames, cap_held_frames;
    REFERENCE_TIME period;
    BYTE *cap_buffer, *wrap_buffer, *resamp_buffer;
    AudioConverterRef converter;
    UInt32 spatial_device_channels, spatial_type, spatial_pulled, spatial_pull_limit;
    uint64_t spatial_probe_at, spatial_retry_at[3];
    UInt32 spatial_failed_slots, spatial_mixer_slot, spatial_retries[3];
    BOOL follows_default_output, stream_muted, apply_gains, playing;
    float *channel_gains;
    AudioDeviceID notified_device, oversized_device;
    BOOL reported_oversized_pull, listening_for_device;
    UINT32 oversized_pull, bufsize_frames, lcl_offs_frames, wri_offs_frames, held_frames;
    UINT32 client_bufsize_frames;
    Float64 spatial_position;
    float *spatial_buffer;
    UInt32 spatial_frames;
    int getbuf_last, flow, share;
    BYTE *local_buffer, *tmp_buffer;
    UINT32 flags, tmp_buffer_frames;
    uint64_t written_frames;
    void *event, *timer_thread;
    AudioStreamBasicDescription dev_desc;
    WAVEFORMATEX *fmt;
};

typedef int NTSTATUS;
enum { STATUS_SUCCESS };
struct set_volumes_params {
    uintptr_t stream;
    float master_volume;
    const float *volumes, *session_volumes;
};
static struct coreaudio_stream *handle_get_stream(uintptr_t handle)
{
    return (struct coreaudio_stream *)handle;
}

enum {
    AUDCLNT_STREAMFLAGS_EVENTCALLBACK = 1, AUDCLNT_BUFFERFLAGS_SILENT = 2,
    AUDCLNT_E_EVENTHANDLE_NOT_SET = -3, AUDCLNT_E_NOT_STOPPED = -4,
    AUDCLNT_E_OUT_OF_ORDER = -5, AUDCLNT_E_BUFFER_TOO_LARGE = -6, AUDCLNT_E_INVALID_SIZE = -7
};
struct get_buffer_size_params { uintptr_t stream; UINT32 *frames; HRESULT result; };
struct get_current_padding_params { uintptr_t stream; UINT32 *padding; HRESULT result; };
enum { S_FALSE = 1, AUDCLNT_E_DEVICE_INVALIDATED = -9, AUDCLNT_E_BUFFER_OPERATION_PENDING = -11 };
struct stop_params { uintptr_t stream; HRESULT result; };
struct reset_params { uintptr_t stream; HRESULT result; };
struct start_params { uintptr_t stream; HRESULT result; };
struct get_render_buffer_params { uintptr_t stream; UINT32 frames; BYTE **data; HRESULT result; };
struct release_render_buffer_params { uintptr_t stream; UINT32 written_frames, flags; HRESULT result; };

static unsigned allocations;
static int fail_alloc;
static unsigned long zero_bits;
#define GetCurrentProcess() 0
static int NtAllocateVirtualMemory(int process, void **buffer, unsigned long bits, SIZE_T *size,
                                   int allocation, int protection)
{
    if (fail_alloc) return 1;
    *buffer = malloc(*size);
    if (*buffer) ++allocations;
    return !*buffer;
}
static int NtFreeVirtualMemory(int process, void **buffer, SIZE_T *size, int kind)
{
    free(*buffer);
    *buffer = NULL;
    --allocations;
    return 0;
}

struct fake_device { UInt32 channels, frames; Float64 rate; UInt32 transport; };
static struct fake_device devices[] = {
    {2, 128, 48000, kAudioDeviceTransportTypeBuiltIn},
    {2, 1024, 96000, kAudioDeviceTransportTypeBluetooth},
    {8, 2048, 44100, kAudioDeviceTransportTypeUSB}
};
static AudioDeviceID current_device = 1;
static uint64_t fake_now;
static BOOL fake_system;
static UInt32 speaker_latency = 108;
static int64_t fake_time, hal_delay, first_flushed = INT64_MAX;
static int queries, creates, fail_latency;
#define clock_gettime_nsec_np(id) fake_now
static unsigned topology_queries[4], live_units, tracking_enables, fake_mixer_renders;
static int fail_mixer, fail_current_property, fail_rate, fail_after_first_pull;
static unsigned physical_property_writes;
static BOOL reject_output_format;
static OSStatus __attribute__((unused)) fake_set_device_property(AudioObjectID id,
        const AudioObjectPropertyAddress *property, UInt32 qualifier_size, const void *qualifier,
        UInt32 size, const void *data)
{
    ++physical_property_writes; /* The volume entry point must not write any hardware property. */
    return noErr;
}

static struct {
    pthread_mutex_t lock;
    pthread_cond_t condition;
    AudioUnit active;
    BOOL enabled, release;
} render_gate = {PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, NULL, FALSE, FALSE};

struct fake_unit {
    OSType subtype;
    AudioDeviceID pinned;
    AudioUnitPropertyListenerProc listener;
    void *listener_context;
    UInt32 mixer_type;
    Float64 time;
    AURenderCallbackStruct callback;
};
static OSStatus fake_property(AudioObjectID id, const AudioObjectPropertyAddress *a,
                              UInt32 qualifier_size, const void *qualifier, UInt32 *size, void *data)
{
    const struct fake_device *d;
    queries++;
    if (a->mSelector == kAudioHardwarePropertyDefaultOutputDevice)
    {
        *(AudioDeviceID *)data = current_device;
        return noErr;
    }
    if (fake_system && (a->mSelector == kAudioDevicePropertyLatency || a->mSelector == kAudioDevicePropertySafetyOffset) && id <= 3)
    {
        *(UInt32 *)data = a->mSelector == kAudioDevicePropertySafetyOffset ? 32 : id == 1 ? speaker_latency : 15360;
        fake_time += hal_delay;
        hal_delay = 0;
        return noErr;
    }
    if (a->mSelector == kAudioStreamPropertyLatency)
    {
        assert(a->mScope == kAudioObjectPropertyScopeGlobal && (id == 21 || id == 22));
        if (fail_latency && id == 22) return kAudioHardwareBadDeviceError;
        *(UInt32 *)data = id == 21 ? 42 : 96;
        return noErr;
    }
    assert(id > 0 && id <= sizeof(devices) / sizeof(devices[0]));
    d = &devices[id - 1];
    switch (a->mSelector)
    {
    case kAudioDevicePropertyStreams:
        assert((fake_system || id == 2) && a->mScope == kAudioDevicePropertyScopeOutput);
        ((AudioStreamID *)data)[0] = 21;
        ((AudioStreamID *)data)[1] = 22;
        if (!fake_system) current_device = 3; /* switch between stream enumeration and latency read */
        break;
    case kAudioDevicePropertyNominalSampleRate:
        if (fail_rate) return kAudioHardwareBadDeviceError;
        *(Float64 *)data = d->rate;
        break;
    case kAudioDevicePropertyBufferFrameSize: *(UInt32 *)data = d->frames; break;
    case kAudioDevicePropertyTransportType: *(UInt32 *)data = d->transport; break;
    case kAudioDevicePropertyStreamConfiguration:
        ++topology_queries[id];
        *(AudioBufferList *)data = (AudioBufferList){1, {{d->channels, 0, NULL}}};
        break;
    default: assert(0);
    }
    return noErr;
}
static OSStatus fake_property_size(AudioObjectID id, const AudioObjectPropertyAddress *a,
                                   UInt32 qualifier_size, const void *qualifier, UInt32 *size)
{
    if (a->mSelector == kAudioDevicePropertyStreams)
    {
        assert((fake_system || id == 2) && a->mScope == kAudioDevicePropertyScopeOutput);
        *size = 2 * sizeof(AudioStreamID);
        return noErr;
    }
    assert(a->mSelector == kAudioDevicePropertyStreamConfiguration);
    *size = sizeof(AudioBufferList);
    return noErr;
}
static Boolean fake_has(AudioObjectID id, const AudioObjectPropertyAddress *a)
{
    assert(a->mSelector == kAudioDevicePropertyDataSource);
    return FALSE;
}
static AudioComponent fake_find(AudioComponent unused, const AudioComponentDescription *desc)
{
    assert(desc->componentSubType == kAudioUnitSubType_SpatialMixer);
    return fail_mixer ? NULL : (AudioComponent)(uintptr_t)desc->componentSubType;
}
static OSStatus fake_new(AudioComponent component, AudioUnit *unit)
{
    struct fake_unit *u = calloc(1, sizeof(*u));
    assert(u);
    ++live_units;
    u->subtype = (OSType)(uintptr_t)component;
    u->time = -1;
    *unit = (AudioUnit)u;
    return noErr;
}
static void assert_unit_not_rendering(AudioUnit unit)
{
    assert(unit);
    if (render_gate.enabled)
    {
        pthread_mutex_lock(&render_gate.lock);
        assert(unit != render_gate.active);
        pthread_mutex_unlock(&render_gate.lock);
    }
}
static OSStatus fake_uninitialize(AudioUnit unit)
{
    assert_unit_not_rendering(unit);
    return noErr;
}
static OSStatus fake_dispose(AudioUnit unit)
{
    assert_unit_not_rendering(unit);
    assert(live_units);
    --live_units;
    free(unit);
    return noErr;
}
static AudioUnit get_audiounit(EDataFlow flow, AudioDeviceID device, BOOL follows)
{
    AudioUnit unit;
    if (!device && !follows) return NULL;
    OSType subtype = follows ? kAudioUnitSubType_DefaultOutput : kAudioUnitSubType_HALOutput;
    assert(!fake_new((AudioComponent)(uintptr_t)subtype, &unit));
    if (!follows) ((struct fake_unit *)unit)->pinned = device;
    return unit;
}
static OSStatus fake_set(AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope,
                         AudioUnitElement element, const void *data, UInt32 size)
{
    struct fake_unit *u = (struct fake_unit *)unit;
    assert(element == 0 && property != kAudioOutputUnitProperty_CurrentDevice);
    if (property == kAudioUnitProperty_AudioChannelLayout && u->subtype == kAudioUnitSubType_DefaultOutput)
        return kAudioUnitErr_InvalidProperty;
    if (property == kAudioUnitProperty_SetRenderCallback) u->callback = *(const AURenderCallbackStruct *)data;
    if (property == kAudioUnitProperty_SpatialMixerOutputType) u->mixer_type = *(const UInt32 *)data;
    if (property == kAudioUnitProperty_SpatialMixerEnableHeadTracking)
    {
        assert(u->mixer_type == kSpatialMixerOutputType_Headphones && *(const UInt32 *)data == 1);
        ++tracking_enables;
    }
    if (property == kAudioUnitProperty_StreamFormat)
    {
        if (reject_output_format && u->subtype == kAudioUnitSubType_DefaultOutput)
            return kAudioUnitErr_FormatNotSupported;
        const AudioStreamBasicDescription *f = data;
        assert(f->mChannelsPerFrame == (u->subtype == kAudioUnitSubType_SpatialMixer &&
                                       scope == kAudioUnitScope_Input ? 8 : 2));
        assert(f->mSampleRate == 48000 && f->mFormatFlags & kAudioFormatFlagIsNonInterleaved);
    }
    return noErr;
}
static OSStatus fake_get(AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope,
                         AudioUnitElement element, void *data, UInt32 *size)
{
    struct fake_unit *u = (struct fake_unit *)unit;
    if (property == kAudioOutputUnitProperty_CurrentDevice)
    {
        if (fail_current_property) return kAudioUnitErr_InvalidProperty;
        *(AudioDeviceID *)data = u->pinned ? u->pinned : current_device;
        return noErr;
    }
    if (property == kAudioUnitProperty_MaximumFramesPerSlice)
    {
        *(UInt32 *)data = u->pinned ? 8192 : 1024;
        return noErr;
    }
    assert(property == kAudioUnitProperty_SpatialMixerEnableHeadTracking && tracking_enables > 0);
    *(UInt32 *)data = 1;
    return noErr;
}
static OSStatus fake_info(AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope,
                          AudioUnitElement element, UInt32 *size, Boolean *writable)
{
    assert(property == kAudioUnitProperty_SpatialMixerEnableHeadTracking);
    *size = sizeof(UInt32);
    *writable = TRUE;
    return noErr;
}
static OSStatus fake_init(AudioUnit unit) { assert(unit); return noErr; }

static OSStatus fake_render(AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                             UInt32 bus, UInt32 frames, AudioBufferList *data)
{
    struct fake_unit *u = (struct fake_unit *)unit;
    float input[8][4096];
    struct { UInt32 count; AudioBuffer buffers[8]; } list = {8, {{0}}};
    assert(u->callback.inputProc && time->mSampleTime > u->time && frames <= 4096);
    if (render_gate.enabled)
    {
        pthread_mutex_lock(&render_gate.lock);
        render_gate.active = unit;
        pthread_cond_signal(&render_gate.condition);
        while (!render_gate.release) pthread_cond_wait(&render_gate.condition, &render_gate.lock);
        pthread_mutex_unlock(&render_gate.lock);
    }
    ++fake_mixer_renders;
    u->time = time->mSampleTime;
    for (unsigned ch = 0; ch < 8; ++ch) list.buffers[ch] = (AudioBuffer){1, frames * sizeof(float), input[ch]};
    if (fail_after_first_pull)
    {
        assert(frames > 1);
        assert(!u->callback.inputProc(u->callback.inputProcRefCon, flags, time, 0, 1, (AudioBufferList *)&list));
        return kAudioUnitErr_FailedInitialization;
    }
    assert(!u->callback.inputProc(u->callback.inputProcRefCon, flags, time, 0, frames, (AudioBufferList *)&list));
    for (unsigned i = 0; i < frames; ++i)
    {
        float sample = 0.01f; /* simulate a nonzero DSP tail, even with silent input */
        for (unsigned ch = 0; ch < 8; ++ch) sample += input[ch][i];
        ((float *)data->mBuffers[0].mData)[i] = ((float *)data->mBuffers[1].mData)[i] = sample;
    }
    if (render_gate.enabled)
    {
        pthread_mutex_lock(&render_gate.lock);
        render_gate.active = NULL;
        pthread_mutex_unlock(&render_gate.lock);
    }
    return noErr;
}

static int ca_get_audiodesc(AudioStreamBasicDescription *out, const WAVEFORMATEX *fmt)
{
    *out = (AudioStreamBasicDescription){.mSampleRate = fmt->nSamplesPerSec,
        .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = kAudioFormatFlagIsFloat,
        .mBytesPerFrame = fmt->nBlockAlign, .mBytesPerPacket = fmt->nBlockAlign,
        .mFramesPerPacket = 1, .mChannelsPerFrame = fmt->nChannels, .mBitsPerChannel = fmt->wBitsPerSample};
    return 0;
}
static void ca_silence_buffer(AudioBufferList *data, struct coreaudio_stream *stream, UINT32 start, UINT32 frames)
{
    memset((BYTE *)data->mBuffers[0].mData + start * stream->fmt->nBlockAlign, 0, frames * stream->fmt->nBlockAlign);
}
static void convert_to_canonical(struct coreaudio_stream *stream, const BYTE *source, AudioBufferList *data,
                                 UInt32 frames, UInt32 offset)
{
    assert(0); /* Neither the plain nor virtual follow path uses the stock discrete mixer. */
}

#define AudioObjectGetPropertyData fake_property
#define AudioObjectSetPropertyData fake_set_device_property
#define AudioObjectGetPropertyDataSize fake_property_size
#define AudioObjectHasProperty fake_has
#define AudioComponentFindNext fake_find
#define AudioComponentInstanceNew fake_new
#define AudioComponentInstanceDispose fake_dispose
#define AudioUnitSetProperty fake_set
static OSStatus fake_listen(AudioUnit unit, AudioUnitPropertyID property,
                            AudioUnitPropertyListenerProc proc, void *context)
{
    struct fake_unit *u = (struct fake_unit *)unit;
    assert(property == kAudioOutputUnitProperty_CurrentDevice && !u->listener);
    u->listener = proc;
    u->listener_context = context;
    return noErr;
}
#define AudioUnitAddPropertyListener fake_listen
#define AudioUnitGetProperty fake_get
#define AudioUnitGetPropertyInfo fake_info
#define AudioUnitInitialize fake_init
#define AudioUnitUninitialize fake_uninitialize
#define AudioUnitRender fake_render
#include "macgacha-follow.h"
#include "macgacha-surround.h"
#include "macgacha-spatial.h"
static int blocked, fail_standby;
static int fake_changed, fake_muted, fake_failed, pushes, flushes;
static int64_t first_pts, last_pts, packet_end;
static int check_packets, short_packets;
static float first_frame[8];
static void *mg_av_create(unsigned rate) { creates++; assert(rate == 48000 || rate == 44100); return &fake_time; }
static void mg_av_destroy(void *handle) { assert(handle == &fake_time); }
static int64_t mg_av_boundary(void *handle, int64_t now)
{
    int64_t end = min(now, first_flushed);
    first_flushed = INT64_MAX;
    return end;
}
static int64_t mg_av_pause(void *handle) { flushes++; return mg_av_boundary(handle, fake_time); }
static void mg_av_start(void *handle) {}
static int mg_av_poll(void *handle, int mute, int64_t *time, int *changed)
{
    *time = fake_time;
    *changed = fake_changed || first_flushed != INT64_MAX;
    fake_changed = 0;
    fake_muted = mute;
    return fake_failed ? -1 : !blocked;
}
static int mg_av_push(void *handle, const float *pcm, unsigned frames, int64_t pts)
{
    assert(frames && frames <= 240 && pts >= fake_time);
    if (check_packets)
    {
        if (pushes) assert(pts == packet_end);
        packet_end = pts + frames;
        if (frames < 221) short_packets++;
    }
    last_pts = pts;
    if (!pushes++) { first_pts = pts; memcpy(first_frame, pcm, sizeof(first_frame)); }
    return 1;
}
static OSStatus fake_start(AudioUnit unit) { return fail_standby ? kAudioUnitErr_FailedInitialization : fake_init(unit); }
#define AudioOutputUnitStart fake_start
#define MACGACHA_FAKE_AV
#define MACGACHA_SURROUND_QUALIFICATION

#include "macgacha-av.h"
static int focused, focus_reads, fullscreen, window_reads;
static int mg_av_fullscreen(void) { assert(focused); window_reads++; return fullscreen; }
static int mg_av_focused(void) { focus_reads++; return focused; }
static int mg_av_feedback(void *av) { assert(0); return MG_NONE; }
#include "macgacha-system.h"


static void ca_service_render_route(struct coreaudio_stream *stream)
{
    if (!ca_system_active(stream) && stream->follows_default_output) ca_follow_render_route(stream);
}
static void capture_resample(struct coreaudio_stream *stream) { assert(0); }
static void unix_timer_loop(void *user) { assert(0); }
static void create_unix_thread(void **thread, const WCHAR *name, void (*proc)(void *), void *user) { assert(0); }
static void silence_buffer(struct coreaudio_stream *stream, BYTE *buffer, UINT32 frames)
{
    memset(buffer, 0, frames * stream->fmt->nBlockAlign);
}
static void ca_wrap_buffer(BYTE *dst, UINT32 offset, UINT32 capacity, BYTE *src, UINT32 bytes)
{
    UINT32 first = min(capacity - offset, bytes);
    memcpy(dst + offset, src, first);
    memcpy(dst, src + first, bytes - first);
}
struct get_position_params { uintptr_t stream; BOOL device; HRESULT result; uint64_t *pos, *qpctime; };
typedef struct { int64_t QuadPart; } LARGE_INTEGER;
#define NtQueryPerformanceCounter(stamp, ignored) ((stamp)->QuadPart = fake_now)
#define FIXME(...) ((void)0)
#define E_NOTIMPL (-10)
#define muldiv(a,b,c) (((uint64_t)(a) * (b)) / (c))
static AudioObjectPropertyScope get_scope(EDataFlow flow)
{
    return flow == eRender ? kAudioDevicePropertyScopeOutput : kAudioDevicePropertyScopeInput;
}
struct get_latency_params { uintptr_t stream; HRESULT result; REFERENCE_TIME *latency; };
struct get_frequency_params { uintptr_t stream; HRESULT result; uint64_t *freq; };
struct is_started_params { uintptr_t stream; HRESULT result; };
#include "macgacha-buffer.h"

static void create_ring(struct coreaudio_stream *stream)
{
    SIZE_T size = stream->bufsize_frames * stream->fmt->nBlockAlign;
    if (stream->follows_default_output && !stream->client_bufsize_frames)
        stream->client_bufsize_frames = stream->bufsize_frames;
    assert(!NtAllocateVirtualMemory(0, (void **)&stream->local_buffer, 0, &size, 0, 0));
    stream->channel_gains = calloc(stream->fmt->nChannels, sizeof(float));
    assert(stream->channel_gains);
    if (!stream->dev_desc.mFormatID)
    {
        stream->dev_desc.mFormatID = kAudioFormatLinearPCM;
        stream->dev_desc.mFormatFlags = kAudioFormatFlagIsFloat;
    }
}

static const float unity[8] = {1, 1, 1, 1, 1, 1, 1, 1};
static void set_test_volume(struct coreaudio_stream *stream, float master, const float *session, const float *volume)
{
    const struct set_volumes_params args = {(uintptr_t)stream, master, volume, session};
    assert(unix_set_volumes((void *)&args) == STATUS_SUCCESS);
    assert(!physical_property_writes);
}
static void set_muted(struct coreaudio_stream *stream, BOOL mute)
{
    set_test_volume(stream, mute ? 0.0f : 1.0f, unity, unity);
}
static void submit_impulse(struct coreaudio_stream *stream, unsigned channel)
{
    float *sample = (float *)(stream->local_buffer + stream->wri_offs_frames * stream->fmt->nBlockAlign);
    assert(!stream->held_frames && stream->wri_offs_frames == stream->lcl_offs_frames);
    memset(sample, 0, stream->fmt->nBlockAlign);
    sample[channel] = 1;
    stream->held_frames = 1;
    stream->wri_offs_frames = (stream->wri_offs_frames + 1) % stream->bufsize_frames;
}
static void release_ring(struct coreaudio_stream *stream)
{
    SIZE_T size = 0;
    NtFreeVirtualMemory(0, (void **)&stream->local_buffer, &size, MEM_RELEASE);
    if (stream->tmp_buffer) NtFreeVirtualMemory(0, (void **)&stream->tmp_buffer, &size, MEM_RELEASE);
    free(stream->channel_gains);
    assert(!allocations);
}
/* Compile the driver's two stream entry points against a removable UID and
 * fake device operations. No CoreAudio frameworks or Wine runtime are linked. */
typedef uintptr_t stream_handle, UINT_PTR;
enum { E_INVALIDARG = -8, AUDCLNT_E_UNSUPPORTED_FORMAT = -10 };
struct is_format_supported_params {
    const char *device;
    EDataFlow flow;
    AUDCLNT_SHAREMODE share;
    const WAVEFORMATEX *fmt_in;
    HRESULT result;
};
struct create_stream_params {
    const char *device;
    EDataFlow flow;
    AUDCLNT_SHAREMODE share;
    unsigned flags;
    REFERENCE_TIME duration, period;
    const WAVEFORMATEX *fmt;
    unsigned *channel_count;
    stream_handle *stream;
    HRESULT result;
};
static AudioDeviceID saved_headphones;
static AudioDeviceID dev_id_from_device(const char *uid)
{
    return !strcmp(macgacha_surround_device(uid), "headphones") ? saved_headphones : kAudioObjectUnknown;
}
static WAVEFORMATEX *clone_format(const WAVEFORMATEX *fmt)
{
    size_t size = fmt->wFormatTag == WAVE_FORMAT_EXTENSIBLE ? sizeof(WAVEFORMATEXTENSIBLE) : sizeof(*fmt);
    WAVEFORMATEX *copy = malloc(size);
    assert(copy);
    memcpy(copy, fmt, size);
    copy->cbSize = size - sizeof(*fmt);
    return copy;
}
static HRESULT get_device_period_frame_range(AudioDeviceID device, EDataFlow flow, unsigned *lo, unsigned *hi)
{
    if (!device || device != current_device) return AUDCLNT_E_DEVICE_INVALIDATED;
    *lo = 64;
    *hi = 4096;
    return S_OK;
}
static HRESULT set_device_period_frame_size(AudioDeviceID device, EDataFlow flow, unsigned frames)
{
    assert(device == current_device && frames >= 64 && frames <= 4096);
    return S_OK;
}
static HRESULT ca_setup_audiounit(AudioDeviceID device, EDataFlow flow, AUDCLNT_SHAREMODE share,
    AudioUnit unit, const WAVEFORMATEX *fmt, AudioStreamBasicDescription *desc, AudioUnit *mixer, AudioConverterRef *converter)
{
    assert(0 && "a saved virtual surround stream must use spatial format validation");
    return E_FAIL;
}
static OSStatus unexpected_capture(void *user, AudioUnitRenderActionFlags *flags,
    const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *data)
{
    abort();
}
#define ca_capture_cb unexpected_capture
#define TRACE(...) ((void)0)
#define max(a,b) ((a) > (b) ? (a) : (b))
#define AudioConverterDispose(c) abort()
#define AudioConverterGetProperty(c,p,s,d) ((void)(s), (void)(d), kAudioUnitErr_InvalidProperty)

#define AudioUnitRemovePropertyListenerWithUserData(u,p,f,c) ((void)0)
struct get_device_period_params {
    const char *device;
    EDataFlow flow;
    HRESULT result;
    REFERENCE_TIME *def_period, *min_period;
};
static HRESULT get_device_sample_rate(AudioDeviceID device, EDataFlow flow, unsigned *rate)
{
    if (!device || device != current_device) return E_FAIL;
    *rate = devices[device - 1].rate;
    return S_OK;
}
static HRESULT get_device_period_frame_size(AudioDeviceID device, EDataFlow flow, unsigned *frames)
{
    *frames = devices[device - 1].frames;
    return S_OK;
}
struct get_mix_format_params {
    const char *device;
    EDataFlow flow;
    WAVEFORMATEXTENSIBLE *fmt;
    HRESULT result;
};
static HRESULT get_device_channel_mask(AudioDeviceID device, EDataFlow flow, unsigned short *channels, UInt32 *mask)
{
    if (!device || device != current_device) return AUDCLNT_E_DEVICE_INVALIDATED;
    *channels = devices[device - 1].channels;
    *mask = *channels == 8 ? KSAUDIO_SPEAKER_7POINT1_SURROUND : 3;
    return S_OK;
}
#include "macgacha-stream.h"

static void negotiation_timing(void)
{
    char endpoint[] = "headphones";
    UINT32 frames = 512, estimate;
    WAVEFORMATEX invalid = {.wFormatTag = WAVE_FORMAT_EXTENSIBLE, .nChannels = 2};
    struct create_stream_params init = {.device = "headphones", .fmt = &invalid,
        .share = AUDCLNT_SHAREMODE_EXCLUSIVE, .flow = eRender};
    REFERENCE_TIME def, minimum;
    struct get_device_period_params query = {"headphones", eRender, E_FAIL, &def, &minimum};

    current_device = saved_headphones = 1;
    ca_mix_candidate(endpoint);
    assert(!unix_get_device_period(&query) && query.result == S_OK && ca_negotiation.stage == CA_EMPTY);
    ca_mix_candidate(endpoint);
    ca_begin_initialize(NULL);
    endpoint[0] = 'x';
    query.device = endpoint;
    assert(!unix_get_device_period(&query) && FAILED(query.result) && ca_negotiation.stage == CA_EMPTY);
    query.device = "headphones";
    ca_mix_candidate(query.device);
    ca_begin_initialize(NULL);
    ca_cancel_initialize(NULL);
    assert(!unix_get_device_period(&query) && ca_negotiation.stage == CA_EMPTY);

    /* Standalone mix followed by exclusive Initialize after a period change. */
    ca_mix_candidate(query.device);
    ca_begin_initialize(NULL);
    ca_negotiation.period = 128;
    devices[0].frames = 960;
    assert(!unix_get_device_period(&query) && query.result == S_OK && def == 200000);
    assert(ca_negotiation.stage == CA_CREATE && ca_negotiation.period == 960);
    assert(!unix_create_stream(&init) && FAILED(init.result) && ca_negotiation.stage == CA_EMPTY);
    devices[0].frames = 128;
    saved_headphones = 0;

    ca_negotiation.rate = 96000;
    ca_negotiation.period = ca_negotiation.minimum = 1024;
    ca_negotiation.maximum = 2048;
    assert(ca_client_period(48000, &frames, &estimate) && frames == 512 && estimate == 512);
    frames = 2000;
    assert(ca_client_period(44100, &frames, &estimate) && frames == 940 && estimate == 471);
    frames = 1;
    assert(ca_client_period(44100, &frames, &estimate) && frames == 471);
    ca_negotiation.rate = 48000;
    assert(ca_client_period(96000, &frames, &estimate) && frames == 2048);
    puts("PASS: one-shot initialization timing and client-rate period bounds");
}

static void removed_shared_initialize(const char *mode, unsigned replacement_channels)
{
    const char *uid = MACGACHA_SURROUND_ENDPOINT "headphones";
    WAVEFORMATEXTENSIBLE fmt = {0};
    REFERENCE_TIME period, minimum;
    unsigned channels;
    stream_handle handle = 0;
    struct get_mix_format_params mix = {"headphones", eRender, &fmt, E_FAIL};
    struct get_device_period_params timing = {"headphones", eRender, E_FAIL, &period, &minimum};
    struct create_stream_params init = {.device = uid, .flow = eRender, .share = AUDCLNT_SHAREMODE_SHARED,
        .fmt = &fmt.Format, .duration = 1000000, .channel_count = &channels, .stream = &handle};
    setenv("MACGACHA_SURROUND", mode, 1);
    current_device = 1;
    saved_headphones = kAudioObjectUnknown;
    assert(!unix_get_mix_format(&mix) && FAILED(mix.result));
    assert(!unix_get_device_period(&timing) && FAILED(timing.result));
    devices[0].channels = replacement_channels;
    mix.device = timing.device = uid;
    assert(!ca_begin_initialize(NULL)); /* exclusive skips GetMixFormat */
    assert(!unix_get_device_period(&timing) && FAILED(timing.result));
    /* Wine 11.22 mmdevapi/client.c shared Initialize call order. */
    assert(!unix_get_mix_format(&mix) && mix.result == S_OK && fmt.Format.nChannels == 8);
    assert(fmt.dwChannelMask == 0x63f && fmt.Format.nBlockAlign == 32 && fmt.Format.nSamplesPerSec == 48000);
    assert(!ca_begin_initialize(NULL));
    assert(!unix_get_device_period(&timing) && timing.result == S_OK && period == 26666);
    init.period = max(100000, period);
    fake_system = !strcmp(mode, "system");
    assert(!unix_create_stream(&init) && init.result == S_OK);
    struct coreaudio_stream *stream = handle_get_stream(handle);
    assert(stream->dev_id == current_device && stream->follows_default_output && channels == 8);
    assert(!!stream->system == fake_system);
    devices[0].channels = 2;
    if (stream->system) ca_system_close(stream);
    else
    {
        fake_dispose(stream->unit);
        macgacha_spatial_dispose(stream);
    }
    release_ring(stream);
    free(stream->fmt);
    free(stream);
    fake_system = FALSE;
    assert(!live_units && !allocations);
}

static void removed_virtual_endpoint(void)
{
    WAVEFORMATEXTENSIBLE fmt = {.Format.nSamplesPerSec = 48000};
    unsigned channels = 0;
    stream_handle handle = 0;
    const char *uid = MACGACHA_SURROUND_ENDPOINT "headphones";
    struct is_format_supported_params probe = {uid, eRender, AUDCLNT_SHAREMODE_SHARED, &fmt.Format, E_FAIL};
    struct create_stream_params init = {.device = uid, .flow = eRender, .share = AUDCLNT_SHAREMODE_SHARED,
        .fmt = &fmt.Format, .duration = 1000000, .period = 100000, .channel_count = &channels, .stream = &handle};
    setenv("MACGACHA_SURROUND", "1", 1);
    current_device = saved_headphones = 2;
    assert(macgacha_surround_endpoint_prefix(eRender, devices[1].channels));
    macgacha_surround_mix_format(&fmt, devices[1].channels);
    current_device = 3;
    saved_headphones = kAudioObjectUnknown;
    assert(!dev_id_from_device(uid));
    assert(unix_is_format_supported(&probe) == STATUS_SUCCESS && probe.result == S_OK);
    assert(unix_create_stream(&init) == STATUS_SUCCESS && init.result == S_OK);
    struct coreaudio_stream *stream = handle_get_stream(handle);
    assert(channels == 8 && stream->follows_default_output && stream->dev_id == current_device);
    assert(stream->spatial_buffer && !stream->spatial_mixer && stream->spatial_device == current_device);
    fake_dispose(stream->unit);
    macgacha_spatial_dispose(stream);
    release_ring(stream);
    free(stream->fmt);
    free(stream);

    reject_output_format = TRUE;
    handle = 0;
    assert(unix_is_format_supported(&probe) == STATUS_SUCCESS && probe.result == AUDCLNT_E_UNSUPPORTED_FORMAT);
    assert(unix_create_stream(&init) == STATUS_SUCCESS && init.result == AUDCLNT_E_UNSUPPORTED_FORMAT && !handle);
    reject_output_format = FALSE;
    fmt.dwChannelMask = 0;
    handle = 0;
    assert(unix_is_format_supported(&probe) == STATUS_SUCCESS && probe.result == AUDCLNT_E_UNSUPPORTED_FORMAT);
    assert(unix_create_stream(&init) == STATUS_SUCCESS && init.result == AUDCLNT_E_UNSUPPORTED_FORMAT && !handle);
    assert(!live_units && !allocations);
}

static void plain_follow(void)
{
    WAVEFORMATEX fmt = {.nSamplesPerSec = 48000, .nBlockAlign = 8, .nChannels = 2};
    struct coreaudio_stream stream = {.follows_default_output = TRUE, .playing = TRUE,
        .bufsize_frames = 128, .fmt = &fmt, .dev_id = 1};
    const AudioDeviceID route[] = {1, 2, 3, 1};
    current_device = 1;
    stream.unit = get_audiounit(eRender, 1, TRUE);
    assert(ca_follow_init_ring(&stream));
    create_ring(&stream);
    set_muted(&stream, TRUE);
    for (unsigned i = 0; i < 4; ++i)
    {
        AudioUnitRenderActionFlags flags = 0;
        AudioTimeStamp time = {0};
        float samples[] = {-1, -1};
        AudioBufferList output = {1, {{2, sizeof(samples), samples}}};
        current_device = route[i];
        fail_current_property = i == 2; /* system default also works when the unit property is absent */
        submit_impulse(&stream, 0);
        if (i == 3)
        {
            assert(ca_follow_render_route(&stream) == current_device);
            float *oversize = malloc(3000 * fmt.nBlockAlign);
            AudioBufferList large = {1, {{2, 3000 * fmt.nBlockAlign, oversize}}};
            assert(oversize && !ca_render_cb(&stream, &flags, &time, 0, 3000, &large));
            free(oversize);
            submit_impulse(&stream, 0);
        }
        assert(ca_follow_render_route(&stream) == current_device && stream.bufsize_frames == 128 + CA_FOLLOW_MAX_FRAMES);
        assert(!ca_render_cb(&stream, &flags, &time, 0, 1, &output));
        assert(!samples[0] && !samples[1] && !stream.held_frames);
        set_muted(&stream, FALSE);
        submit_impulse(&stream, 1);
        assert(!ca_render_cb(&stream, &flags, &time, 0, 1, &output));
        assert(!samples[0] && samples[1] == 1 && !stream.held_frames);
        set_muted(&stream, TRUE);
    }
    fake_dispose(stream.unit);
    release_ring(&stream);
}
static void spatial_follow(void)
{
    WAVEFORMATEXTENSIBLE format = {.Format.nSamplesPerSec = 48000};
    struct coreaudio_stream stream = {.flow = eRender, .share = AUDCLNT_SHAREMODE_SHARED, .dev_id = 1,
        .playing = TRUE, .bufsize_frames = 128, .fmt = &format.Format};
    const AudioDeviceID route[] = {1, 2, 3, 1, 2};
    const int mixer_type[] = {kSpatialMixerOutputType_BuiltInSpeakers, kSpatialMixerOutputType_Headphones,
        -1, kSpatialMixerOutputType_BuiltInSpeakers, kSpatialMixerOutputType_Headphones};
    WAVEFORMATEXTENSIBLE original;
    current_device = 1;
    macgacha_surround_mix_format(&format, 2);
    original = format;
    unsetenv("MACGACHA_SURROUND");
    assert(!macgacha_spatial_follows(stream.flow, stream.share, stream.dev_id, stream.fmt, MACGACHA_SURROUND_ENDPOINT "virtual"));
    assert(!macgacha_spatial_start(&stream) && !stream.unit);
    setenv("MACGACHA_SURROUND", "1", 1);
    assert(macgacha_surround_endpoint_prefix(eRender, 2) == sizeof(MACGACHA_SURROUND_ENDPOINT) - 1);
    assert(!macgacha_surround_endpoint_prefix(eRender, 8));
    stream.share = AUDCLNT_SHAREMODE_EXCLUSIVE;
    assert(!macgacha_spatial_follows(stream.flow, stream.share, stream.dev_id, stream.fmt, MACGACHA_SURROUND_ENDPOINT "virtual"));
    stream.share = AUDCLNT_SHAREMODE_SHARED;
    current_device = 3;
    assert(macgacha_spatial_follows(stream.flow, stream.share, stream.dev_id, stream.fmt, MACGACHA_SURROUND_ENDPOINT "virtual"));
    assert(!macgacha_spatial_follows(stream.flow, stream.share, stream.dev_id, stream.fmt, "discrete"));
    current_device = 1;
    stream.follows_default_output = TRUE;
    assert(macgacha_spatial_start(&stream) == TRUE);
    assert(ca_follow_init_ring(&stream));
    create_ring(&stream);
    struct fake_unit *output = (struct fake_unit *)stream.unit;
    assert(output->subtype == kAudioUnitSubType_DefaultOutput && !output->pinned);
    for (unsigned i = 0; i < sizeof(route) / sizeof(route[0]); ++i)
    {
        AudioTimeStamp time = {0}; /* device sample clock can reset */
        current_device = route[i];
        macgacha_spatial_refresh(&stream, ca_follow_render_route(&stream));
        assert(stream.bufsize_frames == 128 + CA_FOLLOW_MAX_FRAMES);
        assert(stream.unit == (AudioUnit)output && output->callback.inputProc);
        assert(!memcmp(&format, &original, sizeof(format)));
        if (mixer_type[i] >= 0)
            assert(stream.spatial_mixer && ((struct fake_unit *)stream.spatial_mixer)->mixer_type == (UInt32)mixer_type[i]);
        else
            assert(!stream.spatial_mixer);
        for (unsigned ch = 0; ch < 8; ++ch)
        {
            float left = -1, right = -1;
            struct { UInt32 count; AudioBuffer buffers[2]; } data = {2, {{1, 4, &left}, {1, 4, &right}}};
            AudioUnitRenderActionFlags flags = 0;
            /* A muted stream stays muted on each new default, including the DSP tail. */
            set_muted(&stream, TRUE);
            submit_impulse(&stream, ch);
            assert(!output->callback.inputProc(&stream, &flags, &time, 0, 1, (AudioBufferList *)&data));
            assert(!left && !right && !stream.held_frames);
            flags = 0;
            set_muted(&stream, FALSE);
            submit_impulse(&stream, ch);
            assert(!output->callback.inputProc(&stream, &flags, &time, 0, 1, (AudioBufferList *)&data));
            if (mixer_type[i] >= 0) assert(left > 1 && right > 1);
            else assert(left > 0 || right > 0); /* no input channel disappears on the 8-channel device */
            assert(!stream.held_frames);
        }

    }

    /* Set session gain once, before the route changes. Neither the unit
     * handoff nor the fallback may reset any of the eight gains. */
    {
        float left, right, session[8] = {1, 1, 0, 1, 1, 1, 1, 1};
        struct { UInt32 count; AudioBuffer buffers[2]; } data = {2, {{1, 4, &left}, {1, 4, &right}}};
        AudioUnitRenderActionFlags flags = 0;
        AudioTimeStamp time = {0};
        set_test_volume(&stream, .25f, session, unity);
        for (unsigned i = 0; i < sizeof(route) / sizeof(route[0]); ++i)
        {
            current_device = route[i];
            macgacha_spatial_refresh(&stream, ca_follow_render_route(&stream));
            submit_impulse(&stream, 0);
            assert(!output->callback.inputProc(&stream, &flags, &time, 0, 1, (AudioBufferList *)&data));
            assert(fabsf(left - (mixer_type[i] < 0 ? .0625f : .26f)) < .00001f);
            submit_impulse(&stream, 2);
            assert(!output->callback.inputProc(&stream, &flags, &time, 0, 1, (AudioBufferList *)&data));
            assert(left == (mixer_type[i] < 0 ? 0.0f : .01f) && right == left);
        }
        set_muted(&stream, FALSE);
    }
    float left[4097], right[4097];
    struct { UInt32 count; AudioBuffer buffers[2]; } data = {2, {{1, sizeof(left), left}, {1, sizeof(right), right}}};
    AudioTimeStamp time = {0};
    AudioUnitRenderActionFlags flags = 0;
    unsigned renders = fake_mixer_renders;
    submit_impulse(&stream, 7);
    assert(!output->callback.inputProc(&stream, &flags, &time, 0, 4097, (AudioBufferList *)&data));
    assert(fake_mixer_renders == renders + 2 && left[0] > 1 && right[4096] == 0.01f);
    assert(stream.oversized_pull == 4097 && !stream.held_frames);
    ca_follow_render_route(&stream);
    assert(stream.bufsize_frames == 128 + CA_FOLLOW_MAX_FRAMES);
    /* A route can change channel count without CoreAudio assigning it a new ID. */
    devices[1].channels = 8;
    fake_now += 1000000000;
    macgacha_spatial_refresh(&stream, ca_follow_render_route(&stream));
    assert(!stream.spatial_mixer && stream.spatial_device == 2);
    devices[1].channels = 2;
    fake_now += 1000000000;
    macgacha_spatial_refresh(&stream, ca_follow_render_route(&stream));
    assert(stream.spatial_mixer && stream.spatial_device == 2);
    /* Failed mixer after consuming the first frame: downmix both frames,
     * keeping the queued third frame for the next callback. */
    stream.lcl_offs_frames = 0;
    stream.wri_offs_frames = stream.held_frames = 3;
    memset(stream.local_buffer, 0, 3 * format.Format.nBlockAlign);
    ((float *)stream.local_buffer)[0] = 1;
    ((float *)stream.local_buffer)[8 + 1] = 1;
    ((float *)stream.local_buffer)[16 + 2] = 1;
    fail_after_first_pull = 1;
    assert(!output->callback.inputProc(&stream, &flags, &time, 0, 2, (AudioBufferList *)&data));
    fail_after_first_pull = 0;
    assert(left[0] == .25f && !right[0] && !left[1] && right[1] == .25f);
    assert(stream.held_frames == 1 && stream.lcl_offs_frames == 2 && !stream.spatial_mixer);
    fake_now += 1000000000;
    macgacha_spatial_refresh(&stream, ca_follow_render_route(&stream));
    assert(!stream.spatial_mixer); /* backoff before replacing the failed unit */
    fake_now += 1000000000;
    macgacha_spatial_refresh(&stream, ca_follow_render_route(&stream));
    assert(stream.spatial_mixer && tracking_enables == 2);
    assert(live_units == 3 && stream.held_frames == 1);
    assert(!output->callback.inputProc(&stream, &flags, &time, 0, 1, (AudioBufferList *)&data));
    assert(left[0] > 1 && !stream.held_frames); /* center survived the partial failure and replacement */
    submit_impulse(&stream, 0);
    stream.playing = FALSE; /* Stop leaves the output unit running. */
    flags = 0;
    left[0] = right[0] = -1;
    assert(!output->callback.inputProc(&stream, &flags, &time, 0, 1, (AudioBufferList *)&data));
    assert(left[0] == 0 && right[0] == 0 && (flags & kAudioUnitRenderAction_OutputIsSilence));
    assert(stream.held_frames == 1);
    UINT32 observed = stream.oversized_pull;
    assert(output->callback.inputProc(&stream, &flags, &time, 0, 65537, (AudioBufferList *)&data) ==
           kAudioUnitErr_TooManyFramesToProcess);
    assert(stream.held_frames == 1 && stream.oversized_pull == observed);
    assert(topology_queries[1] >= 2 && topology_queries[2] >= 2 && topology_queries[3] >= 1);
    fake_dispose(stream.unit);
    macgacha_spatial_dispose(&stream);
    assert(!live_units);
    release_ring(&stream);

    /* The old virtual UID remains usable if the default changes before Initialize. */
    current_device = 3;
    stream = (struct coreaudio_stream){.flow = eRender, .follows_default_output = TRUE, .fmt = &format.Format};
    assert(macgacha_spatial_start(&stream) == TRUE && stream.spatial_device == 3 && !stream.spatial_mixer);
    fake_dispose(stream.unit);
    macgacha_spatial_dispose(&stream);
    assert(!live_units);

    /* Mixer setup failure still produces a valid output unit and stereo bridge. */
    current_device = 2;
    stream = (struct coreaudio_stream){.flow = eRender, .follows_default_output = TRUE, .fmt = &format.Format};
    fail_mixer = 1;
    assert(macgacha_spatial_start(&stream) == TRUE && stream.unit && stream.spatial_buffer && !stream.spatial_mixer);
    fail_mixer = 0;
    fake_now += 3000000000;
    macgacha_spatial_refresh(&stream, get_stream_device(&stream));
    assert(stream.spatial_mixer);
    fake_dispose(stream.unit);
    macgacha_spatial_dispose(&stream);
    assert(!live_units);

    stream = (struct coreaudio_stream){.flow = eRender, .share = AUDCLNT_SHAREMODE_EXCLUSIVE,
        .dev_id = 1, .fmt = &format.Format};
    assert(macgacha_spatial_start(&stream) == TRUE && stream.spatial_device == 1);
    assert(((struct fake_unit *)stream.unit)->pinned == 1 && current_device == 2);
    fake_dispose(stream.unit);
    macgacha_spatial_dispose(&stream);
    assert(!live_units);
}

static void assert_pull_frames(struct coreaudio_stream *stream, UINT32 frames, UINT32 pcm_frames)
{
    AudioTimeStamp time = {0};
    AudioUnitRenderActionFlags flags = 0;
    float *samples = calloc(frames * 2, sizeof(float));
    assert(samples && pcm_frames <= frames);
    AudioBufferList output = {1, {{2, frames * stream->fmt->nBlockAlign, samples}}};
    assert(!ca_render_cb(stream, &flags, &time, 0, frames, &output));
    for (UINT32 f = 0; f < frames; ++f)
    {
        assert(samples[f * 2] == (f < pcm_frames ? 1.f : 0.f));
        assert(samples[f * 2 + 1] == (f < pcm_frames ? -1.f : 0.f));
    }
    free(samples);
}
static void assert_non_silent_pull(struct coreaudio_stream *stream, UINT32 frames)
{
    assert_pull_frames(stream, frames, frames);
}

static UINT32 unix_client_size(struct coreaudio_stream *stream)
{
    UINT32 frames = UINT_MAX;
    struct get_buffer_size_params params = {(uintptr_t)stream, &frames, E_FAIL};
    assert(unix_get_buffer_size(&params) == STATUS_SUCCESS && params.result == S_OK && frames != UINT_MAX);
    return frames;
}

static UINT32 unix_client_padding(struct coreaudio_stream *stream)
{
    UINT32 frames = UINT_MAX;
    struct get_current_padding_params params = {(uintptr_t)stream, &frames, E_FAIL};
    assert(unix_get_current_padding(&params) == STATUS_SUCCESS && params.result == S_OK && frames != UINT_MAX);
    return frames;
}

static void unix_queue_pcm(struct coreaudio_stream *stream, UINT32 frames)
{
    BYTE *data = NULL;
    struct get_render_buffer_params loan = {(uintptr_t)stream, frames, &data, E_FAIL};
    struct release_render_buffer_params release = {(uintptr_t)stream, frames, 0, E_FAIL};
    assert(unix_get_render_buffer(&loan) == STATUS_SUCCESS && loan.result == S_OK && data);
    for (UINT32 i = 0; i < frames; ++i)
    {
        ((float *)data)[i * 2] = 1.f;
        ((float *)data)[i * 2 + 1] = -1.f;
    }
    assert(unix_release_render_buffer(&release) == STATUS_SUCCESS && release.result == S_OK);
}

static void padding_before_start_and_drain(void)
{
    WAVEFORMATEX fmt = {.nSamplesPerSec = 48000, .nBlockAlign = 8, .nChannels = 2};
    struct coreaudio_stream stream = {.follows_default_output = TRUE,
        .bufsize_frames = 4800, .fmt = &fmt, .dev_id = 3};
    const struct fake_device old_device = devices[2];
    current_device = 3;
    devices[2].frames = 8192;
    devices[2].rate = 48000;
    stream.unit = get_audiounit(eRender, 3, TRUE);
    assert(ca_follow_init_ring(&stream));
    create_ring(&stream);
    (void)unix_client_size(&stream);
    assert(!unix_client_padding(&stream));
    unix_queue_pcm(&stream, 3000);
    assert(!stream.playing && unix_client_padding(&stream) == 3000);
    struct start_params start = {(uintptr_t)&stream, E_FAIL};
    assert(unix_start(&start) == STATUS_SUCCESS && start.result == S_OK);
    assert(unix_client_padding(&stream) == 3000);
    assert_non_silent_pull(&stream, 1024);
    assert(unix_client_padding(&stream) == 1976);
    assert_non_silent_pull(&stream, 1975);
    assert(unix_client_padding(&stream) == 1);
    assert_non_silent_pull(&stream, 1);
    assert(!unix_client_padding(&stream));
    devices[2] = old_device;
    fake_dispose(stream.unit);
    release_ring(&stream);
}

/* Shared-mode WinMM caches GetBufferSize, then fills the affordable room. */
static void fill_to_capacity(struct coreaudio_stream *stream, UINT32 cached)
{
    UINT32 padding = unix_client_padding(stream);
    assert(padding <= cached);
    if (padding < cached) unix_queue_pcm(stream, cached - padding);
    assert(unix_client_padding(stream) == cached);
}

static void ordinary_capacity_and_large_handoff(void)
{
    WAVEFORMATEX fmt = {.nSamplesPerSec = 48000, .nBlockAlign = 8, .nChannels = 2};
    struct coreaudio_stream stream = {.follows_default_output = TRUE, .playing = TRUE,
        .bufsize_frames = fmt.nSamplesPerSec / 10, .fmt = &fmt, .dev_id = 1};
    const struct fake_device old_device = devices[2];
    current_device = 1;
    stream.unit = get_audiounit(eRender, 1, TRUE);
    assert(ca_follow_init_ring(&stream));
    create_ring(&stream);
    const UINT32 cached = unix_client_size(&stream);
    assert(cached == 4800 && stream.bufsize_frames == cached + CA_FOLLOW_MAX_FRAMES);
    for (unsigned i = 0; i < 3; ++i)
    {
        fill_to_capacity(&stream, cached);
        assert(stream.held_frames == 4800);
        if (i < 2) assert_non_silent_pull(&stream, 128);
    }

    /* Pull on the new route before the producer runs. */
    devices[2].frames = 8192;
    devices[2].rate = 48000;
    current_device = 3;
    struct fake_unit *output = (struct fake_unit *)stream.unit;
    output->listener(output->listener_context, stream.unit, kAudioOutputUnitProperty_CurrentDevice,
                     kAudioUnitScope_Global, 0);
    assert_pull_frames(&stream, 8192, cached);
    assert(stream.oversized_device == current_device);
    assert(!stream.reported_oversized_pull && stream.oversized_pull == 8192);
    assert(!unix_client_padding(&stream) && stream.reported_oversized_pull);
    fill_to_capacity(&stream, cached);
    assert(unix_client_size(&stream) == cached);
    fake_dispose(stream.unit);
    release_ring(&stream);

    stream = (struct coreaudio_stream){.follows_default_output = TRUE, .playing = TRUE,
        .bufsize_frames = 4800, .fmt = &fmt, .dev_id = 3};
    stream.unit = get_audiounit(eRender, 3, TRUE);
    assert(ca_follow_init_ring(&stream));
    create_ring(&stream);
    const UINT32 large = unix_client_size(&stream);
    assert(large == 8192);
    fill_to_capacity(&stream, large);
    current_device = 1;
    assert_non_silent_pull(&stream, 4096);
    assert(unix_client_padding(&stream) == 4096);
    assert_non_silent_pull(&stream, 4096);
    for (unsigned i = 0; i < 16; ++i)
    {
        fill_to_capacity(&stream, large);
        assert_non_silent_pull(&stream, large);
    }
    devices[2] = old_device;
    fake_dispose(stream.unit);
    release_ring(&stream);
}

static void cached_capacity(void)
{
    WAVEFORMATEX fmt = {.nSamplesPerSec = 48000, .nBlockAlign = 8, .nChannels = 2};
    struct coreaudio_stream stream = {.follows_default_output = TRUE, .playing = TRUE, .fmt = &fmt,
        .bufsize_frames = 4096, .dev_id = 3};
    const struct fake_device old_device = devices[2];
    current_device = 1;
    devices[2].frames = 4096;
    devices[2].rate = 44100;
    stream.unit = get_audiounit(eRender, 1, TRUE);
    assert(ca_follow_init_ring(&stream));
    create_ring(&stream);
    const UINT32 cached = unix_client_size(&stream);
    assert(cached == 4459 && !stream.oversized_pull);

    current_device = 3; /* 4,096 physical frames now need 4,459 client frames. */
    for (unsigned i = 0; i < 3; ++i)
    {
        fill_to_capacity(&stream, cached);
        assert_non_silent_pull(&stream, 4459);
        assert(!unix_client_padding(&stream) && !stream.oversized_pull);
    }
    devices[2] = old_device;
    fake_dispose(stream.unit);
    release_ring(&stream);
}

static void underestimated_quantum_preserves_capacity(void)
{
    WAVEFORMATEX fmt = {.nSamplesPerSec = 44100, .nBlockAlign = 8, .nChannels = 2};
    struct coreaudio_stream stream = {.follows_default_output = TRUE, .playing = TRUE, .fmt = &fmt,
        .bufsize_frames = 4096, .dev_id = 3};
    const struct fake_device old_device = devices[2];
    current_device = 3;
    devices[2].frames = 4096;
    stream.unit = get_audiounit(eRender, 3, TRUE);
    assert(ca_follow_init_ring(&stream));
    create_ring(&stream);
    UINT32 cached = unix_client_size(&stream);
    assert(cached == 4096 && !stream.oversized_pull);
    fill_to_capacity(&stream, cached);

    assert_pull_frames(&stream, 4459, cached);
    assert(!unix_client_padding(&stream) && stream.reported_oversized_pull);
    assert(unix_client_size(&stream) == cached && stream.oversized_pull == 4459);
    fill_to_capacity(&stream, cached);
    assert_non_silent_pull(&stream, cached);
    devices[2] = old_device;
    fake_dispose(stream.unit);
    release_ring(&stream);
}

static void *render_one_frame(void *user)
{
    struct coreaudio_stream *stream = user;
    struct fake_unit *output = (struct fake_unit *)stream->unit;
    AudioTimeStamp time = {0};
    AudioUnitRenderActionFlags flags = 0;
    float left, right;
    struct { UInt32 count; AudioBuffer buffers[2]; } data = {2, {{1, 4, &left}, {1, 4, &right}}};
    assert(!output->callback.inputProc(stream, &flags, &time, 0, 1, (AudioBufferList *)&data));
    assert(left > 1 && right > 1);
    return NULL;
}

static void mixer_render_lease(void)
{
    WAVEFORMATEXTENSIBLE format = {.Format.nSamplesPerSec = 48000};
    struct coreaudio_stream stream = {.flow = eRender, .share = AUDCLNT_SHAREMODE_SHARED, .dev_id = 2,
        .follows_default_output = TRUE, .playing = TRUE, .bufsize_frames = 128, .fmt = &format.Format};
    pthread_t renderer;
    current_device = 2;
    macgacha_surround_mix_format(&format, 2);
    assert(macgacha_spatial_start(&stream) == TRUE);
    create_ring(&stream);
    submit_impulse(&stream, 0);
    const UInt32 slot = stream.spatial_mixer_slot;
    AudioUnit leased = stream.spatial_mixer;
    assert(leased && live_units == 2);
    render_gate.enabled = TRUE;
    assert(!pthread_create(&renderer, NULL, render_one_frame, &stream));

    pthread_mutex_lock(&render_gate.lock);
    while (!render_gate.active) pthread_cond_wait(&render_gate.condition, &render_gate.lock);
    assert(render_gate.active == leased);
    pthread_mutex_unlock(&render_gate.lock);

    /* Inject retirement while AudioUnitRender is paused with the lease.
     * The producer may unpublish, but may not uninitialize or free it. */
    os_unfair_lock_lock(&stream.lock);
    assert(stream.spatial_busy_mixer == leased);
    stream.spatial_failed_slots |= 1u << slot;
    os_unfair_lock_unlock(&stream.lock);
    fake_now += 1000000000;
    macgacha_spatial_refresh(&stream, current_device);
    assert(!stream.spatial_mixer && stream.spatial_mixers[slot] == leased && live_units == 2);
    pthread_mutex_lock(&render_gate.lock);
    render_gate.release = TRUE;
    pthread_cond_signal(&render_gate.condition);
    pthread_mutex_unlock(&render_gate.lock);
    assert(!pthread_join(renderer, NULL));
    render_gate.enabled = FALSE;

    fake_now += 1000000000;
    macgacha_spatial_refresh(&stream, current_device);
    assert(!stream.spatial_mixers[slot] && live_units == 1);
    fake_dispose(stream.unit);
    macgacha_spatial_dispose(&stream);
    release_ring(&stream);
}

static void unix_volume_is_stream_only(void)
{
    WAVEFORMATEX fmt = {.nSamplesPerSec = 48000, .nBlockAlign = 8, .nChannels = 2};
    struct coreaudio_stream stream = {.bufsize_frames = 2, .fmt = &fmt, .dev_id = 1};
    const float session[2] = {1, .5f}, channel[2] = {.5f, 1};
    create_ring(&stream);
    set_test_volume(&stream, .25f, session, channel); /* physically pinned output */
    assert(stream.channel_gains[0] == .125f && stream.channel_gains[1] == .125f);
    stream.flow = eCapture;
    set_test_volume(&stream, .5f, session, channel); /* physically pinned input */
    assert(stream.channel_gains[0] == .25f && stream.channel_gains[1] == .25f);
    release_ring(&stream);
}

static void retry_budget_resets_on_device_change(void)
{
    WAVEFORMATEXTENSIBLE format = {.Format.nSamplesPerSec = 48000};
    struct coreaudio_stream stream = {.flow = eRender, .share = AUDCLNT_SHAREMODE_SHARED, .dev_id = 2,
        .follows_default_output = TRUE, .playing = TRUE, .bufsize_frames = 128, .fmt = &format.Format};
    AudioTimeStamp time = {0};
    AudioUnitRenderActionFlags flags = 0;
    float left[2], right[2];
    struct { UInt32 count; AudioBuffer buffers[2]; } data = {2, {{1, sizeof(left), left}, {1, sizeof(right), right}}};
    current_device = 2;
    macgacha_surround_mix_format(&format, 2);
    assert(macgacha_spatial_start(&stream) == TRUE);
    create_ring(&stream);
    struct fake_unit *output = (struct fake_unit *)stream.unit;
    unsigned starting_enables = tracking_enables;
    fail_after_first_pull = 1;
    for (unsigned attempt = 0; attempt <= 3; ++attempt)
    {
        assert(stream.spatial_mixer && live_units == 2);
        assert(!output->callback.inputProc(&stream, &flags, &time, 0, 2, (AudioBufferList *)&data));
        assert(!stream.spatial_mixer);
        fake_now += 2000000000;
        macgacha_spatial_refresh(&stream, current_device);
        assert(!stream.spatial_mixer && live_units == 1);
        fake_now += 2000000000;
        macgacha_spatial_refresh(&stream, current_device);
    }
    fail_after_first_pull = 0;
    assert(!stream.spatial_mixer && tracking_enables == starting_enables + 3);
    current_device = 3;
    macgacha_spatial_refresh(&stream, current_device);
    current_device = 2;
    macgacha_spatial_refresh(&stream, current_device);
    assert(stream.spatial_mixer && tracking_enables == starting_enables + 4);
    fake_dispose(stream.unit);
    macgacha_spatial_dispose(&stream);
    assert(!live_units);
    release_ring(&stream);
}

static void pcm_and_companded_gains(void)
{
    AudioStreamBasicDescription desc = {.mFormatID = kAudioFormatLinearPCM};
    BYTE pcm8 = 0;
    ca_scale_sample(&pcm8, 1, &desc, .25f);
    assert(pcm8 == 96);
    desc.mFormatFlags = kAudioFormatFlagIsSignedInteger;
    BYTE pcm24[] = {0, 0, 0x80};
    ca_scale_sample(pcm24, sizeof(pcm24), &desc, .25f);
    assert(!pcm24[0] && !pcm24[1] && pcm24[2] == 0xe0);
    for (unsigned alaw = 0; alaw <= 1; ++alaw)
    {
        desc.mFormatID = alaw ? kAudioFormatALaw : kAudioFormatULaw;
        BYTE sample = ca_encode_g711(8192, alaw);
        ca_scale_sample(&sample, 1, &desc, .25f);
        int amplitude = ca_decode_g711(sample, alaw);
        assert(amplitude > 1950 && amplitude < 2200);
        ca_scale_sample(&sample, 1, &desc, 0.0f);
        assert(sample == (alaw ? 0xd5 : 0xff));
    }
}

/* Cooperating producer waits until Stop has published the request. The
 * synchronizer advances independently while the caller waits for the ACK. */
struct delayed_tick { struct coreaudio_stream *s; int64_t advance; };
static void *finish_stop(void *context)
{
    struct delayed_tick *tick = context;
    BOOL playing;
    do
    {
        os_unfair_lock_lock(&tick->s->lock);
        playing = tick->s->playing;
        os_unfair_lock_unlock(&tick->s->lock);
        if (playing) sched_yield();
    } while (playing);
    fake_time += tick->advance;
    assert(ca_system_tick(tick->s));
    return NULL;
}

static void stop_and_check(struct coreaudio_stream *s, int64_t advance, uint64_t position)
{
    struct stop_params stop = {(uintptr_t)s, E_FAIL};
    struct delayed_tick tick = {s, advance};
    int previous = flushes;
    pthread_t worker;
    assert(!pthread_create(&worker, NULL, finish_stop, &tick));
    assert(!unix_stop(&stop) && stop.result == S_OK);
    assert(ca_played(s) == position && flushes == previous + 1 && !s->system->running);
    assert(!pthread_join(worker, NULL));
    fake_time += 48000;
    assert(ca_system_tick(s) && ca_played(s) == position);
}

static void partial_client(unsigned rate, unsigned refill, int slack)
{
    WAVEFORMATEXTENSIBLE fmt = {.Format.nSamplesPerSec = rate};
    unsigned channels = 0;
    stream_handle handle = 0;
    struct create_stream_params init = {.device = MACGACHA_SURROUND_ENDPOINT "headphones",
        .flow = eRender, .share = AUDCLNT_SHAREMODE_SHARED, .fmt = &fmt.Format,
        .duration = 1000000, .period = 100000, .channel_count = &channels, .stream = &handle};
    setenv("MACGACHA_SURROUND", "system", 1);
    current_device = 1;
    /* Vary HAL latency in 48 kHz hardware frames under a fixed 220 ms override. */
    setenv("MACGACHA_SURROUND_LOW_LATENCY", "1", 1);
    setenv("MACGACHA_SURROUND_LEAD_UNFOCUSED_MS", "220", 1);
    speaker_latency = 10560 - slack - 2400 - 32 - 128 - 96;
    fake_system = TRUE;
    fake_time = pushes = short_packets = 0;
    check_packets = 1;
    macgacha_surround_mix_format(&fmt, 2);
    assert(!unix_create_stream(&init) && init.result == S_OK);
    struct coreaudio_stream *s = handle_get_stream(handle);
    struct start_params start = {(uintptr_t)s, E_FAIL};
    assert(unix_client_size(s) == rate / 10 && s->period_frames == rate / 100);
    assert(!unix_start(&start) && start.result == S_OK);
    /* A refill every 512 frames need not align with a producer tick. */
    unsigned next_write = 0, seed = rate ^ refill ^ (unsigned)slack, period = 1;
    /* With a 240-frame target the 5 ms refill sees 48 frames left.
     * The next producer tick after 9 ms arrives at frame 485. */
    unsigned target = refill == 480 ? (slack ? 480 : 960) : refill;
    for (unsigned tick = 0; tick <= 2000; tick++)
    {
        unsigned delta = 48;
        if (!refill)
        {
            /* Deterministic producer jitter. Refill by 1..960 frames at
             * variable intervals, keeping PCM available at every deadline. */
            seed = seed * 1664525u + 1013904223u;
            delta = 24 + (seed >> 16) % 60;
            if (tick >= next_write)
            {
                period = 1 + (seed >> 8) % 8;
                unsigned padding = unix_client_padding(s);
                unsigned need = period * 84;
                unsigned write = 1 + seed % (tick < 1000 ? 128 : 960);
                if (padding < need) write = max(write, need - padding);
                if (padding < 1800) unix_queue_pcm(s, write);
                next_write = tick + period;
            }
        }
        if (!refill) fake_time += tick ? delta : 0;
        else fake_time = tick * rate / 1000 + (refill == 240 && tick == 10 ? 5 : 0);
        fake_now += (uint64_t)delta * 1000000000 / rate + (refill == 240 && tick == 10 ? 104167 : 0);
        if (refill == 128 || (refill == 240 && !(tick % 5)))
        {
            unsigned padding = unix_client_padding(s);
            if (refill == 240 && tick == 5) assert(padding == 48);
            assert(padding <= target);
            if (padding < target) unix_queue_pcm(s, target - padding);
        }
        else if (refill && refill != 240 && fake_time >= next_write)
        {
            unsigned padding = unix_client_padding(s);
            if (refill == 512) unix_queue_pcm(s, refill);
            else
            {
                assert(padding <= target);
                if (padding < target) unix_queue_pcm(s, target - padding);
            }
            next_write += refill;
        }
        assert(ca_system_tick(s) && s->system->lead == rate * 22 / 100);
        if (pushes) assert(ca_played(s) == (uint64_t)max(0, fake_time - first_pts));
        if (pushes) assert((uint64_t)(packet_end - first_pts) == ca_played(s) + s->system->submitted);
        assert(s->written_frames == ca_played(s) + s->downstream + unix_client_padding(s));
    }
    if (refill == 512 || !refill) assert(short_packets);
    if (refill == 128) assert(pushes > 300 && first_pts == 10560);
    check_packets = 0;
    stop_and_check(s, 0, ca_played(s));
    ca_system_close(s);
    release_ring(s);
    free(s->fmt);
    free(s);
    speaker_latency = 108;
    fake_system = FALSE;
    unsetenv("MACGACHA_SURROUND_LOW_LATENCY");
    unsetenv("MACGACHA_SURROUND_LEAD_UNFOCUSED_MS");
    if (!refill) return;
    printf("PASS: continuous %u-frame refill at %u Hz with 220 ms lead and synchronous Stop\n", refill, rate);
}

static void timing_changes(unsigned delay_ms, unsigned extra_frame)
{
    WAVEFORMATEXTENSIBLE fmt = {.Format.nSamplesPerSec = 48000};
    unsigned channels = 0;
    stream_handle handle = 0;
    struct create_stream_params init = {.device = MACGACHA_SURROUND_ENDPOINT "headphones",
        .flow = eRender, .share = AUDCLNT_SHAREMODE_SHARED, .fmt = &fmt.Format,
        .duration = 1000000, .period = 100000, .channel_count = &channels, .stream = &handle};
    setenv("MACGACHA_SURROUND", "system", 1);
    setenv("MACGACHA_SURROUND_LOW_LATENCY", "1", 1);
    setenv("MACGACHA_SURROUND_LEAD_UNFOCUSED_MS", delay_ms == 500 ? "500" : "220", 1);
    current_device = 1;
    speaker_latency = 205 * 48 - 2400 - 32 - 128 - 96;
    fake_system = TRUE;
    fake_time = pushes = flushes = 0;
    macgacha_surround_mix_format(&fmt, 2);
    assert(!unix_create_stream(&init) && init.result == S_OK);
    struct coreaudio_stream *s = handle_get_stream(handle);
    struct start_params start = {(uintptr_t)s, E_FAIL};
    unix_queue_pcm(s, 4800);
    assert(!unix_start(&start) && start.result == S_OK && ca_system_tick(s));
    assert(first_pts == delay_ms * 48 && s->system->safe == 205 * 48);
    if (delay_ms == 220)
    {
        /* 225 - 20 = 205 ms. One more frame misses the HAL deadline. */
        fake_time = 960 + extra_frame;
        fake_now += 20000000 + extra_frame * 20834;
        assert(ca_system_tick(s) && pushes == 2);
        assert(last_pts == (extra_frame ? fake_time + first_pts : first_pts + 240));
    }
    else
    {
        for (unsigned ms = 1; ms <= 2000; ++ms)
        {
            fake_now += 1000000;
            fake_time = ms * 48;
            if (!(ms % 250)) speaker_latency += ms % 500 ? 48 : -48;
            assert(ca_system_tick(s) && !flushes && s->system->lead == 24000);
            assert(ca_played(s) == (ms > 500 ? (ms - 500) * 48 : 0));
            unsigned padding = unix_client_padding(s);
            if (padding < 4800) unix_queue_pcm(s, 4800 - padding);
        }
    }
    stop_and_check(s, 0, ca_played(s));
    ca_system_close(s);
    release_ring(s);
    free(s->fmt);
    free(s);
    speaker_latency = 108;
    fake_system = FALSE;
    unsetenv("MACGACHA_SURROUND_LOW_LATENCY");
    unsetenv("MACGACHA_SURROUND_LEAD_UNFOCUSED_MS");
}

static void small_client(void)
{
    WAVEFORMATEXTENSIBLE fmt = {.Format.nSamplesPerSec = 48000};
    unsigned channels = 0;
    stream_handle handle = 0;
    struct create_stream_params init = {.device = MACGACHA_SURROUND_ENDPOINT "headphones",
        .flow = eRender, .share = AUDCLNT_SHAREMODE_SHARED, .fmt = &fmt.Format,
        .duration = 26667, .period = 26667, .channel_count = &channels, .stream = &handle};
    current_device = 1;
    fake_system = TRUE;
    pushes = fake_failed = fake_time = 0;
    setenv("MACGACHA_SURROUND", "system", 1);
    macgacha_surround_mix_format(&fmt, 2);
    assert(!unix_create_stream(&init) && init.result == S_OK);
    struct coreaudio_stream *s = handle_get_stream(handle);
    struct start_params start = {(uintptr_t)s, E_FAIL};
    struct reset_params reset = {(uintptr_t)s, E_FAIL};
    assert(unix_client_size(s) == 128);
    assert(!unix_start(&start) && start.result == S_OK);
    unix_queue_pcm(s, 128);
    assert(ca_system_tick(s) && pushes == 1 && !unix_client_padding(s));
    unix_queue_pcm(s, 128);
    assert(ca_system_tick(s) && pushes == 2 && s->system->submitted == 256);
    UINT32 safe = s->system->safe, latency;
    fail_latency = TRUE;
    fake_now += 250000000;
    assert(ca_system_tick(s) && s->system->route_failures == 1 && s->system->safe == safe);
    assert(!s->system->running && safe > 0);
    assert(ca_get_max_stream_latency(1, kAudioDevicePropertyScopeOutput, &latency) == S_OK && latency == 42);
    fail_latency = FALSE;
    assert(ca_system_tick(s) && !s->system->route_failures && s->system->safe == safe);
    stop_and_check(s, 0, ca_played(s));
    assert(!unix_reset(&reset) && reset.result == S_OK);
    assert(!unix_start(&start) && start.result == S_OK);
    unix_queue_pcm(s, 64);
    BYTE *data = NULL;
    struct get_render_buffer_params acquire = {handle, 64, &data, E_FAIL};
    struct release_render_buffer_params release = {handle, 64, 0, S_OK};
    assert(!unix_get_render_buffer(&acquire) && acquire.result == S_OK && data && s->getbuf_last == 64);
    blocked = fail_standby = TRUE;
    assert(ca_system_tick(s) && unix_client_padding(s) == 64);
    fake_now += 1000000000;
    assert(!ca_system_tick(s));
    assert(!unix_release_render_buffer(&release) && release.result == AUDCLNT_E_DEVICE_INVALIDATED);
    assert(!s->getbuf_last && s->written_frames == 64 && s->held_frames == 64 && s->wri_offs_frames == 64);
    UINT32 padding;
    struct get_current_padding_params get = {(uintptr_t)s, &padding, E_FAIL};
    assert(!unix_get_current_padding(&get) && get.result == AUDCLNT_E_DEVICE_INVALIDATED);
    uint64_t position = UINT64_MAX;
    struct get_position_params clock = {(uintptr_t)s, FALSE, S_OK, &position, NULL};
    assert(!unix_get_position(&clock) && clock.result == AUDCLNT_E_DEVICE_INVALIDATED);
    assert(position == UINT64_MAX);
    UINT32 frames = UINT_MAX;
    REFERENCE_TIME delay = -1;
    struct get_buffer_size_params size = {handle, &frames, S_OK};
    struct get_latency_params get_delay = {handle, S_OK, &delay};
    struct get_frequency_params freq = {handle, S_OK, &position};
    struct is_started_params started = {handle, S_OK};
    struct stop_params stop = {handle, S_OK};
    assert(!unix_get_buffer_size(&size) && size.result == AUDCLNT_E_DEVICE_INVALIDATED && frames == UINT_MAX);
    assert(!unix_get_latency(&get_delay) && get_delay.result == AUDCLNT_E_DEVICE_INVALIDATED && delay == -1);
    assert(!unix_get_frequency(&freq) && freq.result == AUDCLNT_E_DEVICE_INVALIDATED && position == UINT64_MAX);
    assert(!unix_is_started(&started) && started.result == AUDCLNT_E_DEVICE_INVALIDATED);
    assert(!unix_get_render_buffer(&acquire) && acquire.result == AUDCLNT_E_DEVICE_INVALIDATED);
    assert(!unix_stop(&stop) && stop.result == AUDCLNT_E_DEVICE_INVALIDATED);
    assert(!unix_reset(&reset) && reset.result == AUDCLNT_E_DEVICE_INVALIDATED);
    puts("PASS: permanent failure cancels an outstanding reservation and invalidates render queries");
    ca_system_close(s);
    fake_dispose(s->unit);
    macgacha_spatial_dispose(s);
    release_ring(s);
    free(s->fmt);
    free(s);
    assert(!live_units && !allocations);
    blocked = fail_standby = fake_system = FALSE;
}

static void latency_policy(void)
{
    struct ca_system a = {.rate = 48000, .safe = 10560, .lead = 10560};
    const char *bad[] = {"", "0", "01", "1 ", "true", " 1", "+1"};
    const char *bad_ms[] = {"", "-1", "059", "060", " 60", "60 ", "60ms", "60.0", "+60", "59", "501", "4294967356"};
    for (unsigned i = 0; i < sizeof(bad_ms)/sizeof(*bad_ms); i++)
        assert(!ca_decimal_ms(bad_ms[i], 500));
    assert(!ca_decimal_ms(NULL, 1000) && !ca_decimal_ms("1001", 1000));
    assert(ca_decimal_ms("60", 500) == 60 && ca_decimal_ms("500", 500) == 500);
    assert(ca_decimal_ms("1000", 1000) == 1000);
    for (unsigned i = 0; i < sizeof(bad)/sizeof(*bad); i++) assert(!ca_exact_one(bad[i]));
    assert(!ca_exact_one(NULL) && ca_exact_one("1"));
    assert(mg_classify("subaq_enqueueAQBufferIntoAudioQueue ... total: 0.050") == MG_HIGH);
    assert(mg_classify("subaq_enqueueAQBufferIntoAudioQueue total: 0.030") == MG_STEADY);
    assert(mg_classify("subaq_enqueueAQBufferIntoAudioQueue total: 0.029") == MG_LOW);
    assert(mg_classify("sbufIsOld: 1 ... WILL discard") == MG_LOW);
    assert(mg_classify("Resyncing AQ timeline") == MG_LOW);
    assert(mg_classify("total: 0.9") == MG_NONE);
    assert(mg_classify("subaq_enqueueAQBufferIntoAudioQueue total: <private>") == MG_NONE);
    assert(ca_adapt(&a, MG_HIGH, 1) == a.safe);
    assert(ca_adapt(&a, MG_HIGH, 3000000000ULL) == a.safe);
    a.lead = ca_adapt(&a, MG_HIGH, 3000000001ULL);
    assert(a.lead == 10080);
    assert(ca_adapt(&a, MG_STEADY, 6000000001ULL) == a.lead);
    a.lead = ca_adapt(&a, MG_LOW, 7000000000ULL);
    assert(a.lead == a.safe);
    assert(ca_adapt(&a, MG_HIGH, 16999999999ULL) == a.safe);
    assert(ca_adapt(&a, MG_HIGH, 17000000000ULL) == a.safe);
    assert(ca_adapt(&a, MG_HIGH, 20000000000ULL) == 10080);
    a.low = TRUE;
    a.focus_ms = 125;
    a.background_ms = 240;
    assert(ca_target(&a, 0, FALSE, FALSE) == 11520);
    assert(ca_target(&a, 1, TRUE, FALSE) == 11520);
    assert(ca_target(&a, 2000000001ULL, TRUE, FALSE) == 6000);
    a.safe_focused = TRUE;
    assert(ca_target(&a, 3000000000ULL, TRUE, FALSE) == 6000);
    a.focus_ms = 0;
    assert(ca_target(&a, 3000000000ULL, TRUE, FALSE) == a.safe);
    assert(ca_target(&a, 4000000000ULL, TRUE, TRUE) == a.safe);
    assert(ca_target(&a, 7000000000ULL, TRUE, TRUE) == a.safe);
    a.safe_focused = FALSE;
    a.focus_ms = 125;
    assert(ca_target(&a, 8000000000ULL, TRUE, FALSE) == 11520);
    a.safe = 3000;
    assert(ca_target(&a, 11000000000ULL, TRUE, FALSE) == 6000);
    a.focus_ms = 0;
    a.background_ms = 0;
    assert(ca_target(&a, 11000000000ULL, TRUE, FALSE) == 3000);
    assert(ca_target(&a, 12000000000ULL, TRUE, TRUE) == 3000);
    assert(ca_target(&a, 14000000000ULL, TRUE, TRUE) == 3000);
    assert(ca_target(&a, 14000000001ULL, FALSE, FALSE) == 3000);
}

static void focus_overrides(void)
{
    struct ca_system a = {.rate = 48000, .safe = 10560, .lead = 10560, .safe_focused = TRUE,
                          .low = TRUE, .background_ms = 100};
    struct coreaudio_stream s = {.system = &a, .period_frames = 480, .bufsize_frames = 65536};
    focused = fullscreen = 1;
    window_reads = 0;
    ca_select_lead(&s, 0, FALSE, FALSE);
    ca_select_lead(&s, 3000000000ULL, FALSE, FALSE);
    assert(!window_reads && a.lead == a.safe);
    /* A manual focused lead still applies in a window with Game Mode off. */
    fullscreen = 0;
    a.focus_ms = 125;
    for (unsigned i = 0; i < 10; i++) ca_select_lead(&s, 3100000000ULL + i * 50000000, FALSE, FALSE);
    assert(!window_reads && a.lead == 6000);
    a.focus_ms = a.safe_focused = 0;
    a.safe = 7200;
    ca_select_lead(&s, 4000000000ULL, TRUE, FALSE);
    assert(!window_reads && a.lead == a.safe);
    focused = 0;
    puts("PASS: Game Mode off and explicit windowed lead skip the full-screen probe");
}

static void system_playback(BOOL stalled)
{
    WAVEFORMATEXTENSIBLE fmt = {.Format.nSamplesPerSec = 48000};
    unsigned channels = 0;
    stream_handle handle = 0;
    pushes = fake_failed = flushes = fake_time = 0;
    struct create_stream_params init = {.device = MACGACHA_SURROUND_ENDPOINT "headphones",
        .flow = eRender, .share = AUDCLNT_SHAREMODE_SHARED, .fmt = &fmt.Format,
        .duration = 1000000, .period = 100000, .channel_count = &channels, .stream = &handle};
    const char *invalid[] = {"", "0", "System", "system ", "system1", "01"};
    for (unsigned i = 0; i < sizeof(invalid) / sizeof(*invalid); i++)
    {
        setenv("MACGACHA_SURROUND", invalid[i], 1);
        assert(!macgacha_surround_enabled());
    }
    setenv("MACGACHA_SURROUND", "system", 1);
    assert(macgacha_system_requested(eRender, AUDCLNT_SHAREMODE_SHARED, TRUE));
    assert(!macgacha_system_requested(eCapture, AUDCLNT_SHAREMODE_SHARED, TRUE));
    assert(!macgacha_system_requested(eRender, AUDCLNT_SHAREMODE_EXCLUSIVE, TRUE));
    assert(!macgacha_system_requested(eRender, AUDCLNT_SHAREMODE_SHARED, FALSE));
    assert(!macgacha_surround_endpoint_prefix(eRender, 8));
    current_device = 1;
    fake_system = TRUE;
    macgacha_surround_mix_format(&fmt, 2);
    queries = creates = focus_reads = window_reads = 0;
    setenv("MACGACHA_SURROUND_LOW_LATENCY", stalled ? "01" : "1", 1);
    setenv("MACGACHA_SURROUND_LEAD_FOCUSED_MS", "1 ", 1);
    setenv("MACGACHA_SURROUND_LEAD_UNFOCUSED_MS", "+60", 1);
    assert(unix_create_stream(&init) == STATUS_SUCCESS && init.result == S_OK);
    struct coreaudio_stream *s = handle_get_stream(handle);
    assert(!queries && !creates && !s->unit);
    assert(s->system && !s->spatial_mixer && channels == 8 && unix_client_size(s) == 4800);
    unix_queue_pcm(s, 4800);
    for (int i = 0; i < 8; ++i) ((float *)s->local_buffer)[i] = i + 1;
    set_test_volume(s, .5f, unity, unity);
    assert(ca_system_tick(s) && !pushes && unix_client_padding(s) == 4800);
    struct start_params start = {(uintptr_t)s, E_FAIL};
    assert(!unix_start(&start) && start.result == S_OK);
    assert(!queries && !creates);
    assert(ca_system_tick(s) && pushes && !s->spatial_mixer && creates == 1);
    assert(first_pts == 2400 + 108 + 32 + 128 + 96);
    const float ordered[] = {.5, 1, 1.5, 2, 3.5, 4, 2.5, 3};
    assert(!memcmp(first_frame, ordered, sizeof(ordered)));
    assert(unix_client_padding(s) == 4800 && !ca_played(s));
    fake_time = first_pts + 100;
    assert(ca_system_tick(s) && ca_played(s) == 100 && unix_client_padding(s) == 4560);
    /* Producer processes the notification 30 ms after the first lost frame. */
    first_flushed = fake_time;
    fake_time += 1440;
    assert(ca_system_tick(s) && ca_played(s) == 100 && last_pts == fake_time + first_pts);
    int prior_flushes = flushes;
    speaker_latency += 480;
    fake_now += 300000000;
    hal_delay = 500;
    assert(ca_system_tick(s) && last_pts == fake_time + first_pts + 480);
    assert(flushes == prior_flushes && s->system->count == 2);
    speaker_latency = 108;
    fake_changed = 1;
    /* The first retained 240-frame packet now earned credit before the route flush. */
    assert(ca_system_tick(s) && flushes > prior_flushes && ca_played(s) == 100 && unix_client_padding(s) == 4460);
    assert(last_pts == fake_time + s->system->lead);
    int before_disconnect = pushes;
    current_device = kAudioObjectUnknown;
    for (int i = 0; i < 4; i++)
        assert(ca_system_tick(s) && pushes == before_disconnect && ca_played(s) == 100);
    current_device = 2;
    assert(ca_system_tick(s) && ca_played(s) == 100);
    /* Bluetooth has 160 ms latency at 96 kHz, client 48 kHz. */
    assert(s->system->lead == 2400 + (15360 + 32 + 1024 + 96) / 2);
    assert(unix_client_size(s) == 4800 && s->system->lead);
    assert(last_pts == fake_time + s->system->lead);
    set_muted(s, TRUE);
    ((float *)s->local_buffer)[(s->lcl_offs_frames + s->system->submitted) * 8] = 1;
    assert(ca_system_tick(s) && fake_muted && s->system->pcm[0] == .5f);
    set_muted(s, FALSE);
    for (unsigned i = 0; i < 180; ++i)
    {
        fake_time += 240;
        assert(ca_system_tick(s));
        unsigned padding = unix_client_padding(s);
        assert(padding <= 4800 && s->held_frames <= s->bufsize_frames);
        if (padding < 4800) unix_queue_pcm(s, 4800 - padding);
        assert(ca_played(s) + s->held_frames == s->written_frames);
    }
    if (!stalled)
    {
        UINT32 safe = s->system->lead;
        assert(!window_reads);
        focused = 1;
        fake_now += 50000000;
        assert(ca_system_tick(s) && s->system->lead == safe && window_reads == 1);
        assert(ca_system_tick(s) && window_reads == 1);
        fake_now += 3000000000ULL;
        fake_time += 240;
        assert(ca_system_tick(s) && s->system->lead == safe && window_reads == 2);
        unix_queue_pcm(s, 4800 - unix_client_padding(s));
        fullscreen = 1;
        fake_now += 50000000;
        assert(ca_system_tick(s) && s->system->lead == safe);
        for (int i = 1; i <= 60; i++)
        {
            UINT32 prior = s->system->lead;
            uint64_t position = ca_played(s);
            fake_now += 50000000;
            fake_time += 240;
            assert(ca_system_tick(s));
            assert(ca_played(s) >= position && ca_played(s) <= position + 240);
            assert(s->system->lead <= prior && prior - s->system->lead <= s->period_frames);
            if (i < 40) assert(s->system->lead == safe);
            unsigned padding = unix_client_padding(s);
            if (padding < 4800) unix_queue_pcm(s, 4800 - padding);
        }
        assert(s->system->lead == 7200);
        uint64_t position = ca_played(s);
        unsigned padding = unix_client_padding(s);
        fullscreen = 0;
        fake_now += 10000000;
        assert(ca_system_tick(s) && s->system->lead == safe && last_pts == fake_time + safe);
        assert(ca_played(s) == position && unix_client_padding(s) == padding);
        int reads = window_reads;
        focused = 0;
        fake_now += 10000000;
        assert(ca_system_tick(s) && window_reads == reads);
    }
    else assert(!focus_reads && !window_reads);
    assert(!fake_muted && ca_played(s) > 30000 && s->held_frames > 4800);
    assert(s->held_frames == 4800 + s->downstream && s->downstream <= s->system->lead);
    current_device = 1;
    assert(ca_system_tick(s) && last_pts == fake_time + first_pts && s->system->lead == first_pts);
    struct reset_params reset = {(uintptr_t)s, E_FAIL};
    assert(!unix_reset(&reset) && reset.result == AUDCLNT_E_NOT_STOPPED);
    uint64_t stopped = ca_played(s) + 120;
    stop_and_check(s, last_pts + 120 - fake_time, stopped);
    assert(!unix_start(&start) && start.result == S_OK && ca_system_tick(s));
    assert(ca_played(s) == stopped);
    stop_and_check(s, 0, ca_played(s));
    assert(!unix_reset(&reset) && reset.result == S_OK);
    assert(ca_system_tick(s));
    assert(!ca_played(s) && !unix_client_padding(s) && !s->downstream && !s->system->submitted);
    unix_queue_pcm(s, 4800);
    assert(!unix_start(&start) && start.result == S_OK && ca_system_tick(s));
    stopped = 0;
    if (!stalled)
    {
        current_device = 2;
        for (int i = 0; i < 20; i++) { fake_time += 240; assert(ca_system_tick(s)); }
        assert(s->downstream && !ca_played(s));
    }
    UINT32 credit = s->downstream, available = 4800 - unix_client_padding(s);
    if (stalled) fake_now += 500000001;
    else fake_failed = TRUE;
    assert(!ca_system_tick(s) && !ca_system_active(s) && s->spatial_mixer);
    assert(ca_played(s) == stopped && unix_client_padding(s) == 4800 - available);
    if (available) unix_queue_pcm(s, available);
    assert(!ca_render_buffer_fits(s, 1));
    float left[480], right[480];
    struct { UInt32 n; AudioBuffer b[2]; } out = {2, {{1, sizeof(left), left}, {1, sizeof(right), right}}};
    AudioTimeStamp time = {0};
    AudioUnitRenderActionFlags flags = 0;
    assert(!macgacha_spatial_render(s, &flags, &time, 0, 480, (AudioBufferList *)&out));
    assert(ca_played(s) == 480 && unix_client_padding(s) == 4320 + min(credit, 480));
    assert(s->downstream == credit - min(credit, 480));
    ca_system_close(s);
    fake_dispose(s->unit);
    macgacha_spatial_dispose(s);
    release_ring(s);
    free(s->fmt);
    free(s);
    assert(!live_units && !allocations);
    fake_system = FALSE;
    setenv("MACGACHA_SURROUND", "1", 1);
    assert(!macgacha_system_requested(eRender, AUDCLNT_SHAREMODE_SHARED, TRUE));
    puts("PASS: system lead, channel order, padding, route/flush, pause, mute and rev2 fallback");
}

int main(void)
{
    unsetenv("MACGACHA_SURROUND_SAFE_FOCUSED");
    unsetenv("MACGACHA_SURROUND_ADAPTIVE");
    unsetenv("MACGACHA_SURROUND_LOW_LATENCY");
    padding_before_start_and_drain();
    plain_follow();
    ordinary_capacity_and_large_handoff();
    cached_capacity();
    underestimated_quantum_preserves_capacity();
    pcm_and_companded_gains();
    spatial_follow();
    removed_shared_initialize("system", 2);
    removed_shared_initialize("1", 2);
    removed_shared_initialize("system", 6);
    removed_shared_initialize("1", 6);
    removed_virtual_endpoint();
    retry_budget_resets_on_device_change();
    mixer_render_lease();
    unix_volume_is_stream_only();
    assert(mg_game_layer(0, 25, 1000) && mg_game_layer(26, 25, 1000) && mg_game_layer(1001, 25, 1000));
    assert(mg_game_layer(27, 25, 1000) && mg_game_layer(1002, 25, 1000));
    assert(!mg_game_layer(25, 25, 1000) && !mg_game_layer(1000, 25, 1000));
    negotiation_timing();
    partial_client(48000, 480, 0);
    partial_client(48000, 512, 0);
    partial_client(44100, 512, 0);
    partial_client(48000, 240, 0);
    partial_client(48000, 128, 0);
    partial_client(48000, 480, 24); /* 219.5 ms safe, one period of padding */
    for (int slack = -480; slack <= 480; slack += 24)
    {
        partial_client(48000, 0, slack);
        partial_client(44100, 0, slack);
    }
    puts("PASS: randomized jitter and refills from -2 to +2 quanta of override slack");
    timing_changes(220, 0);
    timing_changes(220, 1);
    timing_changes(500, 0);
    small_client();
    latency_policy();
    focus_overrides();
    system_playback(FALSE);
    system_playback(TRUE);
    REFERENCE_TIME latency;
    UInt32 stream_latency;
    current_device = 2;
    assert(ca_get_max_stream_latency(current_device, kAudioDevicePropertyScopeOutput, &stream_latency) == S_OK);
    assert(current_device == 3 && stream_latency == 96);
    assert(ca_follow_latency(2, 192, stream_latency, &latency) && latency == 30000); /* 3 ms at 96 kHz, not 6 */
    assert(ca_follow_latency(3, 441, 0, &latency) && latency == 100000);
    fail_rate = 1;
    assert(!ca_follow_latency(3, 441, 0, &latency)); /* don't report a guessed client-rate value */
    puts("PASS: fake default-output stereo and virtual 7.1 handoffs, truthful Unix padding, observed quanta, stream gains and mixer leases");
    return 0;
}
