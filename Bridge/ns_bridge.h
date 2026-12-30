// The few things Swift cannot do directly with the connection library.
#pragma once
#include <AudioToolbox/AudioToolbox.h>
#include <Limelight.h>
#include <stdbool.h>
#include <stdint.h>

// Constants the library defines with macros Swift cannot read.
static const int ns_stereo = AUDIO_CONFIGURATION_STEREO;
static const int ns_stereo_info = SURROUNDAUDIOINFO_FROM_AUDIO_CONFIGURATION(AUDIO_CONFIGURATION_STEREO);

// Sets the key that encrypts the session. `key` must be 16 bytes.
void ns_set_session_key(PSTREAM_CONFIGURATION config, const uint8_t *key, int32_t key_id);

// Receives the library's log messages, already formatted.
void ns_set_log_handler(void (*handler)(const char *message));

// Sound. The library's thread decodes into a buffer and the speaker's thread reads from it.
// Neither side ever waits for the other.
int ns_audio_open(int audio_configuration, const POPUS_MULTISTREAM_CONFIGURATION config, void *context, int flags);
void ns_audio_close(void);
void ns_audio_decode(char *data, int length);
void ns_audio_render(AudioBufferList *output, uint32_t frames);

typedef struct {
    uint32_t gaps;         // Times the speaker ran out of sound.
    uint32_t skipped;      // Frames of sound dropped to catch up.
    uint32_t buffered_ms;  // Sound waiting to be played.
} ns_audio_stats;
ns_audio_stats ns_audio_get_stats(void);
