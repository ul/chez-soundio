#ifdef WIN32
#define EXPORT extern __declspec (dllexport)
#else
#define EXPORT extern
#endif

#include <sys/select.h>
#include <soundio/soundio.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

#include "scheme.h"

// <bridge_state>
struct bridge_state {
  struct SoundIoRingBuffer *ring_buffer;
  atomic_int error;      // first unrecoverable stream error, 0 if none
  atomic_int underflows; // times the device got less than it asked for
};

static void record_error(struct bridge_state *state, int err) {
  int none = 0;
  atomic_compare_exchange_strong(&state->error, &none, err);
}
// </bridge_state>

// <write_callback>
static void write_callback(struct SoundIoOutStream *outstream, int frame_count_min, int frame_count_max) {
  struct bridge_state *state = outstream->userdata;
  struct SoundIoRingBuffer *ring_buffer = state->ring_buffer;
  int bytes_per_frame = outstream->bytes_per_frame;
  int bytes_per_sample = outstream->bytes_per_sample;
  int channel_count = outstream->layout.channel_count;

  char *read_ptr = soundio_ring_buffer_read_ptr(ring_buffer);
  int fill_count = soundio_ring_buffer_fill_count(ring_buffer) / bytes_per_frame;
  int read_count = frame_count_max < fill_count ? frame_count_max : fill_count;
  int frames_left = read_count < frame_count_min ? frame_count_min : read_count;
  int frames_read = 0;

  if (read_count < frame_count_min)
    atomic_fetch_add(&state->underflows, 1);

  while (frames_left > 0) {
    struct SoundIoChannelArea *areas;
    int frame_count = frames_left;
    int err;

    if ((err = soundio_outstream_begin_write(outstream, &areas, &frame_count))) {
      record_error(state, err);
      break;
    }
    if (frame_count <= 0)
      break;

    for (int frame = 0; frame < frame_count; frame += 1) {
      if (frames_read < read_count) {
        for (int ch = 0; ch < channel_count; ch += 1) {
          memcpy(areas[ch].ptr, read_ptr, bytes_per_sample);
          areas[ch].ptr += areas[ch].step;
          read_ptr += bytes_per_sample;
        }
        frames_read += 1;
      } else {
        for (int ch = 0; ch < channel_count; ch += 1) {
          memset(areas[ch].ptr, 0, bytes_per_sample);
          areas[ch].ptr += areas[ch].step;
        }
      }
    }

    if ((err = soundio_outstream_end_write(outstream))) {
      if (err == SoundIoErrorUnderflow) {
        atomic_fetch_add(&state->underflows, 1);
      } else {
        record_error(state, err);
        break;
      }
    }

    frames_left -= frame_count;
  }

  soundio_ring_buffer_advance_read_ptr(ring_buffer, frames_read * bytes_per_frame);
}
// </write_callback>

// <bridge-callbacks>
static void error_callback(struct SoundIoOutStream *outstream, int err) {
  record_error(outstream->userdata, err);
}

static void underflow_callback(struct SoundIoOutStream *outstream) {
  struct bridge_state *state = outstream->userdata;
  atomic_fetch_add(&state->underflows, 1);
}

static void on_backend_disconnect(struct SoundIo *soundio, int err) {
  soundio->userdata = (void *)(intptr_t)err;
}
// </bridge-callbacks>

// <bridge-api>
EXPORT void bridge_soundio_attach(struct SoundIo *soundio) {
  soundio->userdata = NULL;
  soundio->on_backend_disconnect = on_backend_disconnect;
}

EXPORT int bridge_soundio_error(struct SoundIo *soundio) {
  return (int)(intptr_t)soundio->userdata;
}

EXPORT int bridge_outstream_attach(struct SoundIoOutStream *outstream) {
  struct bridge_state *state = calloc(1, sizeof(struct bridge_state));
  if (!state)
    return SoundIoErrorNoMem;
  atomic_init(&state->error, 0);
  atomic_init(&state->underflows, 0);
  outstream->format = SoundIoFormatFloat32NE;
  outstream->userdata = state;
  outstream->write_callback = write_callback;
  outstream->error_callback = error_callback;
  outstream->underflow_callback = underflow_callback;
  return 0;
}

EXPORT void bridge_outstream_set_ring_buffer
(struct SoundIoOutStream *outstream, struct SoundIoRingBuffer *buffer) {
  struct bridge_state *state = outstream->userdata;
  state->ring_buffer = buffer;
}

EXPORT void bridge_outstream_destroy(struct SoundIoOutStream *outstream) {
  struct bridge_state *state = outstream->userdata;
  soundio_outstream_destroy(outstream);
  free(state);
}

EXPORT int bridge_outstream_error(struct SoundIoOutStream *outstream) {
  struct bridge_state *state = outstream->userdata;
  return atomic_load(&state->error);
}

EXPORT int bridge_outstream_underflows(struct SoundIoOutStream *outstream) {
  struct bridge_state *state = outstream->userdata;
  return atomic_load(&state->underflows);
}

EXPORT void bridge_outstream_simulate_error(struct SoundIoOutStream *outstream, int err) {
  outstream->error_callback(outstream, err);
}
// </bridge-api>

// <usleep>
EXPORT void usleep (long seconds, long microseconds) {
  struct timeval timeout;
  timeout.tv_sec = seconds;
  timeout.tv_usec = microseconds;
  Sdeactivate_thread();
  select(0, NULL, NULL, NULL, &timeout);
  Sactivate_thread();
}
// </usleep>

