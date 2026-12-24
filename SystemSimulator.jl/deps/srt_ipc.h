#ifndef SRT_IPC_H
#define SRT_IPC_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* The mapping and local endpoint state are private to the implementation. */
typedef struct srt_channel srt_channel;

/* Keep this ABI in sync with NativeMeta in ControlBus.jl. */
typedef struct {
    uint64_t sequence;
    uint64_t step;
    uint64_t timestamp_ns;
    double simulation_time;
    uint64_t valid;
} srt_meta;

/* The numeric values match Julia's ReadStatus. */
enum {
    SRT_OK,
    SRT_EMPTY,
    SRT_UNCHANGED,
    SRT_STALE,
    SRT_INVALID,
    SRT_BUSY,
    SRT_SESSION_CHANGED,
    SRT_DISCONNECTED
};

/* Little-endian 64-bit Linux. All participants agree on the channel contract.
 * The owner creates the file and each endpoint opens its own handle.
 * Claims last for the session. Each endpoint has one calling thread.
 */
srt_channel *srt_channel_open(const char *path, uint64_t session, uint64_t schema,
                              uint64_t group, uint64_t width, uint64_t capacity,
                              uint64_t readers, int create);
void srt_retire(srt_channel *channel);
int srt_active(const srt_channel *channel);
void srt_close(srt_channel *channel);

int srt_bind_writer(srt_channel *channel);
int srt_bind_reader(srt_channel *channel, uint64_t index); /* Zero-based index. */
int srt_bind_relay(srt_channel *channel);

uint64_t srt_now_ns(void); /* CLOCK_MONOTONIC. */

/* Every values array contains exactly the channel width in doubles. */
int srt_publish(srt_channel *channel, const double *values, uint64_t step,
                double time, uint64_t timestamp_ns, int valid);

/* Readiness hint for pending commands. Sensor reads still check freshness. */
int srt_has_update(const srt_channel *channel);

/* Values change only on SRT_OK. Pass UINT64_MAX for now_ns to sample the
 * monotonic clock after exchanging slots.
 */
int srt_read_latest(srt_channel *channel, double *values, srt_meta *meta,
                    uint64_t max_age_ns, uint64_t now_ns);

/* Keep the oldest record queued until delivery succeeds. */
int srt_peek(srt_channel *channel, double *values, srt_meta *meta);
int srt_consume(srt_channel *channel);
uint64_t srt_dropped(const srt_channel *channel);

#ifdef __cplusplus
}
#endif

#endif
