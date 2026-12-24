#ifndef SRT_IPC_H
#define SRT_IPC_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct srt_channel srt_channel;
typedef struct {
    uint64_t sequence, step, timestamp_ns;
    double simulation_time;
    uint64_t valid;
} srt_meta;
enum { SRT_OK, SRT_EMPTY, SRT_UNCHANGED, SRT_STALE, SRT_INVALID, SRT_BUSY,
       SRT_SESSION_CHANGED, SRT_DISCONNECTED };

/* Linux, little endian, 64 bit. Open one handle per endpoint. The session
   owner creates files. All participants must agree on the complete contract.
   Claims last for the session. Each endpoint has exactly one calling thread. */
srt_channel *srt_channel_open(const char *path, uint64_t session, uint64_t schema,
    uint64_t group, uint64_t width, uint64_t capacity, uint64_t readers, int create);
int srt_bind_writer(srt_channel *);
int srt_bind_reader(srt_channel *, uint64_t index); /* zero based */
int srt_bind_relay(srt_channel *);
uint64_t srt_now_ns(void); /* CLOCK_MONOTONIC */
/* Arrays contain exactly width doubles. Sequence is assigned by the writer.
   Read output values change only on SRT_OK. Age is checked even on reuse. */
int srt_publish(srt_channel *, const double *, uint64_t step, double time,
                uint64_t timestamp_ns, int valid);
/* Readiness hint for commands. Always recheck freshness on sensor reads. */
int srt_has_update(const srt_channel *);
int srt_read_latest(srt_channel *, double *, srt_meta *, uint64_t max_age_ns,
                    uint64_t now_ns); /* UINT64_MAX samples the clock after exchange */
int srt_peek(srt_channel *, double *, srt_meta *);
int srt_consume(srt_channel *);
uint64_t srt_dropped(const srt_channel *);
int srt_active(const srt_channel *);
void srt_retire(srt_channel *);
void srt_close(srt_channel *);
#ifdef __cplusplus
}
#endif
#endif
