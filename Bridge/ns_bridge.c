#include "ns_bridge.h"

#include <arpa/inet.h>
#include <opus_multistream.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

void ns_set_session_key(PSTREAM_CONFIGURATION config, const uint8_t *key, int32_t key_id) {
    const uint32_t big_endian_id = htonl((uint32_t)key_id);
    memcpy(config->remoteInputAesKey, key, sizeof(config->remoteInputAesKey));
    memset(config->remoteInputAesIv, 0, sizeof(config->remoteInputAesIv));
    memcpy(config->remoteInputAesIv, &big_endian_id, sizeof(big_endian_id));
}

static void (*log_handler)(const char *);

static void format_log(const char *format, ...) {
    char message[512];
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(message, sizeof(message), format, arguments);
    va_end(arguments);
    if (log_handler) log_handler(message);
}

void ns_set_log_handler(void (*handler)(const char *)) {
    log_handler = handler;
    LiSetLoggingCallback(format_log);
}

// Stereo frames, indexed by counters that only ever grow. Must be a power of two: 16384 is a third of a second.
#define CAPACITY 16384u
#define CHANNELS 2
#define MAX_PACKET 5760  // 120 ms at 48 kHz, the most one Opus packet can hold.

static float ring[CAPACITY * CHANNELS];
static _Atomic uint32_t written, played;
static _Atomic uint32_t gap_count, skip_count;
static _Atomic bool is_open;

static OpusMSDecoder *decoder;
static int packet_frames, sample_rate;
static float packet[MAX_PACKET * CHANNELS];

// Only the speaker's thread touches these.
static bool filling = true;
static uint32_t cushion;       // Frames to collect before starting, so small delays are not heard.
static uint32_t steady_frames;

int ns_audio_open(int audio_configuration, const POPUS_MULTISTREAM_CONFIGURATION config, void *context, int flags) {
    if (config->channelCount != CHANNELS || config->samplesPerFrame > MAX_PACKET) return -1;
    int error = 0;
    decoder = opus_multistream_decoder_create(config->sampleRate, config->channelCount, config->streams,
                                              config->coupledStreams, config->mapping, &error);
    if (!decoder || error != OPUS_OK) return -1;
    packet_frames = config->samplesPerFrame;
    sample_rate = config->sampleRate;
    atomic_store(&written, 0);
    atomic_store(&played, 0);
    atomic_store(&gap_count, 0);
    atomic_store(&skip_count, 0);
    atomic_store_explicit(&is_open, true, memory_order_release);
    return 0;
}

void ns_audio_close(void) {
    atomic_store_explicit(&is_open, false, memory_order_release);
    if (decoder) opus_multistream_decoder_destroy(decoder);
    decoder = NULL;
}

void ns_audio_decode(char *data, int length) {
    if (!decoder) return;
    // No data means a packet was lost. Opus then fills the hole with a plausible sound.
    const int frames = opus_multistream_decode_float(decoder, (const unsigned char *)data, length, packet,
                                                     data ? MAX_PACKET : packet_frames, 0);
    if (frames <= 0) return;

    const uint32_t end = atomic_load_explicit(&written, memory_order_relaxed);
    const uint32_t used = end - atomic_load_explicit(&played, memory_order_acquire);
    if (used + (uint32_t)frames > CAPACITY) {
        atomic_fetch_add(&skip_count, (uint32_t)frames);
        return;
    }
    const uint32_t start = end % CAPACITY;
    const uint32_t first = (uint32_t)frames < CAPACITY - start ? (uint32_t)frames : CAPACITY - start;
    memcpy(&ring[start * CHANNELS], packet, first * CHANNELS * sizeof(float));
    memcpy(ring, &packet[first * CHANNELS], ((uint32_t)frames - first) * CHANNELS * sizeof(float));
    atomic_store_explicit(&written, end + (uint32_t)frames, memory_order_release);
}

void ns_audio_render(AudioBufferList *output, uint32_t frames) {
    for (uint32_t i = 0; i < output->mNumberBuffers; i++) {
        memset(output->mBuffers[i].mData, 0, output->mBuffers[i].mDataByteSize);
    }
    if (!atomic_load_explicit(&is_open, memory_order_acquire) || output->mNumberBuffers < CHANNELS) {
        filling = true;
        cushion = 0;
        return;
    }

    const uint32_t minimum = frames + (uint32_t)sample_rate / 100;  // One callback plus 10 ms.
    if (cushion < minimum) cushion = minimum;

    uint32_t position = atomic_load_explicit(&played, memory_order_relaxed);
    uint32_t available = atomic_load_explicit(&written, memory_order_acquire) - position;

    if (filling) {
        if (available < cushion) return;
        filling = false;
        steady_frames = 0;
    } else if (available < frames) {
        // Ran dry. Collect a little more before starting again.
        filling = true;
        atomic_fetch_add(&gap_count, 1);
        const uint32_t most = (uint32_t)sample_rate / 10;
        cushion = cushion + (uint32_t)sample_rate / 100 < most ? cushion + (uint32_t)sample_rate / 100 : most;
        return;
    }

    // Too far behind the picture: jump ahead.
    if (available > cushion + (uint32_t)sample_rate / 20) {
        const uint32_t extra = available - cushion;
        atomic_fetch_add(&skip_count, extra);
        position += extra;
    }

    float *left = output->mBuffers[0].mData, *right = output->mBuffers[1].mData;
    for (uint32_t i = 0; i < frames; i++) {
        const uint32_t slot = (position + i) % CAPACITY;
        left[i] = ring[slot * CHANNELS];
        right[i] = ring[slot * CHANNELS + 1];
    }
    atomic_store_explicit(&played, position + frames, memory_order_release);

    // After ten calm seconds, try a slightly smaller cushion.
    steady_frames += frames;
    if (steady_frames > (uint32_t)sample_rate * 10) {
        steady_frames = 0;
        cushion = cushion > minimum + (uint32_t)sample_rate / 200 ? cushion - (uint32_t)sample_rate / 200 : minimum;
    }
}

ns_audio_stats ns_audio_get_stats(void) {
    const uint32_t waiting = atomic_load(&written) - atomic_load(&played);
    ns_audio_stats stats = {
        .gaps = atomic_load(&gap_count),
        .skipped = atomic_load(&skip_count),
        .buffered_ms = sample_rate ? waiting * 1000 / (uint32_t)sample_rate : 0,
    };
    return stats;
}
