#define _GNU_SOURCE
#include "srt_ipc.h"

#include <fcntl.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

_Static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__ && sizeof(void *) == 8,
               "requires little endian 64 bit");
_Static_assert(__atomic_always_lock_free(8, 0), "requires lock-free shared words");
/* Each file contains a header, one lane descriptor per reader, three
 * frame slots per lane, then the relay ring. All processes derive the
 * offsets from the same dimensions. Only coordination words are atomic.
 * Readers and writers access ordinary frame bytes under slot ownership.
 */
typedef _Atomic uint64_t word;
typedef struct {
    word active;
    uint64_t magic, session, schema, group, width, capacity, readers;
    word writer, relay, dropped;
    /* Separate the producer and relay indices into aligned regions. */
    _Alignas(64) word head;
    _Alignas(64) word tail;
} header;
/* Each lane has three slots. The writer owns back, the reader owns front,
 * and an atomic exchange swaps either owned slot with middle. DIRTY means
 * middle holds a published frame that the reader has yet to take.
 */
typedef struct {
    _Alignas(64) word claimed, middle;
    uint64_t back;
} lane;
enum { WRITER = 1, READER = 2, RELAY = 3 };
enum { SLOT_MASK = 3, DIRTY = 4 };
/* The handle is local to one calling thread. Its pointers refer to shared
 * memory. cursor is the last sequence published by a writer or successfully
 * returned by a reader. The relay uses the shared tail instead.
 */
struct srt_channel {
    header *h;
    lane *lanes;
    char *frames, *ring;
    size_t bytes, stride, width, slots, readers, index;
    int role, creator;
    uint64_t front, cursor, last_step, stamp;
};

/**
 * Return the current CLOCK_MONOTONIC time in nanoseconds. This clock is
 * appropriate for age comparisons within a running system, not wall-clock
 * dates. The implementation assumes clock_gettime succeeds.
 */
uint64_t srt_now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

/**
 * Create or attach a shared-memory channel backed by a regular file.
 * session, schema, group, width, capacity and readers identify the complete
 * contract and must match for every participant. create exclusively creates
 * the owner file; otherwise it must already exist and be active. Returns a
 * process-local handle, or NULL on invalid dimensions, mismatch or OS error.
 * Each handle belongs to one endpoint and one calling thread. The creator
 * publishes initialization before attachers may use the mapping.
 */
srt_channel *srt_channel_open(const char *path, uint64_t session, uint64_t schema,
    uint64_t group, uint64_t width, uint64_t capacity, uint64_t readers, int create) {
    if (!session || !width || width > (1u << 20) ||
        !capacity || capacity > (1u << 24) || !readers || readers > 256) {
        return NULL;
    }
    const uint64_t magic = UINT64_C(0x5352544950430001);
    size_t stride = sizeof(srt_meta) + width * sizeof(double);
    /* One spare slot distinguishes full from empty. A second is reserved
       for an invalidation when ordinary telemetry is backlogged. */
    size_t bytes = sizeof(header) + readers * sizeof(lane) +
                   (3 * readers + capacity + 2) * stride;
    srt_channel *c = calloc(1, sizeof *c);
    if (!c) {
        return NULL;
    }
    /* Exclusive creation protects a live session from accidental replacement.
     * All endpoints map read/write since readers also exchange ownership.
     */
    int flags = O_RDWR | O_NOFOLLOW | O_CLOEXEC;
    int fd = open(path, flags | (create ? O_CREAT | O_EXCL : 0), 0600);
    if (fd < 0) {
        free(c);
        return NULL;
    }
    struct stat st;
    if ((create && ftruncate(fd, bytes)) || fstat(fd, &st) ||
        !S_ISREG(st.st_mode) || st.st_size != (off_t)bytes) {
        goto fail;
    }
    header *h = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (h == MAP_FAILED) {
        goto fail;
    }

    /* These addresses stay valid after closing the file descriptor. */
    c->h = h;
    c->bytes = bytes;
    c->creator = create;
    c->width = width;
    c->readers = readers;
    c->stride = stride;
    c->slots = capacity + 2;
    c->lanes = (lane *)(h + 1);
    c->frames = (char *)(c->lanes + readers);
    c->ring = c->frames + 3 * readers * stride;
    if (create) {
        /* A newly extended file is zero-filled. Slot zero is each reader's
         * initial front, and sequence zero means it contains no frame yet.
         * Publish active only after initializing the contract and ownership.
         */
        h->magic = magic;
        h->session = session;
        h->schema = schema;
        h->group = group;
        h->width = width;
        h->capacity = capacity;
        h->readers = readers;
        for (size_t i = 0; i < readers; i++) {
            c->lanes[i].middle = 1;
            c->lanes[i].back = 2;
        }
        atomic_store_explicit(&h->active, 1, memory_order_release);
    } else {
        /* Load active before reading contract fields so their initialization
         * is visible. An attach that races setup can fail while inactive.
         */
        if (!h->active || h->magic != magic || h->session != session ||
            h->schema != schema || h->group != group || h->width != width ||
            h->capacity != capacity || h->readers != readers) {
            munmap(h, bytes);
            goto fail;
        }
    }
    close(fd);
    return c;
fail:
    close(fd);
    if (create) {
        unlink(path);
    }
    free(c);
    return NULL;
}

/**
 * Return whether the shared session remains active. The handle must be open;
 * this is a snapshot, so a later operation must check again.
 */
int srt_active(const srt_channel *c) {
    return c->h->active == 1;
}
/**
 * Mark the session inactive if this handle created it. Other handles cannot
 * retire the session. Existing mappings remain mapped until their own close.
 */
void srt_retire(srt_channel *c) {
    if (c->creator) {
        c->h->active = 0;
    }
}
/**
 * Retire a creator's session, unmap its memory and free the local handle.
 * NULL is accepted. Closing does not unlink the backing file or release claims
 * for reuse during the session.
 */
void srt_close(srt_channel *c) {
    if (c) {
        srt_retire(c);
        munmap(c->h, c->bytes);
        free(c);
    }
}
/**
 * Return the number of frames omitted from the relay ring because it was
 * full or its invalidation reserve was needed. Latest-value lanes are separate.
 */
uint64_t srt_dropped(const srt_channel *c) {
    return c->h->dropped;
}

/**
 * Atomically claim one session-long endpoint role. A handle can own only one
 * role, and each shared flag can be claimed once. Returns SRT_DISCONNECTED,
 * SRT_BUSY or SRT_OK; successful claims are not released on close.
 */
static int claim(srt_channel *c, word *flag, int role) {
    if (!srt_active(c)) {
        return SRT_DISCONNECTED;
    }
    /* The exchange arbitrates simultaneous claims by separate handles.
     * A load followed by a store could let two callers claim the same role.
     */
    if (c->role || atomic_exchange(flag, 1)) {
        return SRT_BUSY;
    }
    c->role = role;
    return SRT_OK;
}
/**
 * Claim the single writer role. An optional Linux mapping hint faults pages
 * in at setup when supported; it neither pins memory nor affects correctness.
 * Returns a claim status; no other thread may use this handle.
 */
int srt_bind_writer(srt_channel *c) {
    if (c->role || c->h->writer) {
        return SRT_BUSY;
    }
#ifdef MADV_POPULATE_WRITE
    /* Resolve first-write faults on the producer mapping during setup.
       Older kernels can reject this optional hint. This does not pin pages. */
    (void)madvise(c->h, c->bytes, MADV_POPULATE_WRITE);
#endif
    return claim(c, &c->h->writer, WRITER);
}
/**
 * Claim the single ordered-ring consumer role for this session. Returns a
 * claim status; relay delivery uses peek followed by consume.
 */
int srt_bind_relay(srt_channel *c) {
    return claim(c, &c->h->relay, RELAY);
}
/**
 * Claim zero-based reader lane i. Returns SRT_INVALID for an out-of-range
 * index, otherwise a claim status. Each reader needs its own handle and lane.
 */
int srt_bind_reader(srt_channel *c, uint64_t i) {
    if (i >= c->readers) {
        return SRT_INVALID;
    }
    int rc = claim(c, &c->lanes[i].claimed, READER);
    if (!rc) {
        c->index = i;
    }
    return rc;
}

/**
 * Copy metadata followed by exactly width doubles into an owned frame slot.
 * The caller must hold exclusive access to that slot before publishing it.
 */
static void store_frame(char *dst, const srt_meta *m, const double *x, size_t width) {
    memcpy(dst, m, sizeof *m);
    memcpy(dst + sizeof *m, x, width * sizeof(double));
}

/**
 * Publish width doubles and their step, simulation time, monotonic timestamp
 * and validity from the writer. Sequence numbers start at one. Steps and
 * timestamps must not decrease, simulation time must be finite, and sequence
 * must not overflow. Nonfinite values force validity false but are still copied.
 * Each reader gets a latest-value frame; the relay ring may drop the frame
 * without changing the SRT_OK result. Invalidations have one reserved slot.
 * Returns SRT_DISCONNECTED for an inactive session or SRT_INVALID for bad
 * arguments, the wrong role, or an out-of-range shared slot index. A corrupt
 * index can be found after earlier lanes have already received the frame.
 */
int srt_publish(srt_channel *c, const double *x, uint64_t step, double time,
                uint64_t stamp, int valid) {
    if (!srt_active(c)) {
        return SRT_DISCONNECTED;
    }
    if (c->role != WRITER || step < c->last_step || stamp < c->stamp ||
        !isfinite(time) || c->cursor == UINT64_MAX) {
        return SRT_INVALID;
    }
    /* Keep a sequence for invalid samples too, so readers see an explicit
     * invalidation instead of continuing to use the previous valid frame.
     */
    for (size_t j = 0; j < c->width; j++) {
        if (!isfinite(x[j])) {
            valid = 0;
        }
    }
    srt_meta m = {++c->cursor, step, stamp, time, !!valid};
    c->last_step = step;
    c->stamp = stamp;
    for (size_t i = 0; i < c->readers; i++) {
        lane *reader_lane = &c->lanes[i];
        if (reader_lane->back > 2) {
            return SRT_INVALID;
        }
        size_t slot = 3 * i + reader_lane->back;
        store_frame(c->frames + slot * c->stride, &m, x, c->width);
        /* Release the completed slot and acquire the returned spare.
         * Only this producer can mark the middle slot dirty.
         */
        uint64_t middle = atomic_exchange_explicit(&reader_lane->middle,
                                                   reader_lane->back | DIRTY,
                                                   memory_order_acq_rel);
        reader_lane->back = middle & SLOT_MASK;
    }
    /* head is the next write position and tail is the oldest unread frame.
     * The tail load acquires slots released by the relay. Advancing head
     * publishes the copied bytes. Reserve one position for invalidation by
     * testing one index farther ahead for valid frames.
     */
    size_t head = c->h->head;
    size_t tail = c->h->tail;
    if (head >= c->slots || tail >= c->slots) {
        return SRT_INVALID;
    }
    size_t next = (head + 1) % c->slots;
    if (next == tail || (valid && (next + 1) % c->slots == tail)) {
        c->h->dropped++;
    } else {
        store_frame(c->ring + head * c->stride, &m, x, c->width);
        atomic_store_explicit(&c->h->head, next, memory_order_release);
    }
    return SRT_OK;
}

/**
 * Return a readiness hint for a reader whose middle slot is dirty. This does
 * not validate age or guarantee that a subsequent read will return SRT_OK.
 */
int srt_has_update(const srt_channel *c) {
    return c->role == READER && (c->lanes[c->index].middle & DIRTY) != 0;
}

/**
 * Exchange a reader's dirty slot, then examine its latest frame. age is the
 * maximum age in nanoseconds; now is a monotonic timestamp, or UINT64_MAX to
 * sample the clock after the exchange. Returns EMPTY, INVALID, STALE, UNCHANGED,
 * DISCONNECTED or OK. Metadata is copied before validation; out changes only
 * on OK. Freshness is checked even when the sequence was already observed.
 */
int srt_read_latest(srt_channel *c, double *out, srt_meta *m, uint64_t age, uint64_t now) {
    if (!srt_active(c)) {
        return SRT_DISCONNECTED;
    }
    if (c->role != READER) {
        return SRT_INVALID;
    }
    lane *reader_lane = &c->lanes[c->index];
    /* Return the old front and acquire the latest published middle in one
     * exchange. A racing writer may replace the dirty middle with an even
     * newer frame. With a clean middle, keep ownership of the current front.
     */
    if (reader_lane->middle & DIRTY) {
        uint64_t middle = atomic_exchange_explicit(&reader_lane->middle, c->front,
                                                   memory_order_acq_rel);
        c->front = middle & SLOT_MASK;
    }
    if (c->front > 2) {
        return SRT_INVALID;
    }
    size_t slot = 3 * c->index + c->front;
    const char *src = c->frames + slot * c->stride;
    memcpy(m, src, sizeof *m);
    if (!m->sequence) {
        return SRT_EMPTY;
    }
    if (now == UINT64_MAX) {
        now = srt_now_ns();
    }
    /* Check a future timestamp before subtraction to avoid unsigned underflow. */
    if (!m->valid || m->timestamp_ns > now) {
        return SRT_INVALID;
    }
    if (now - m->timestamp_ns > age) {
        return SRT_STALE;
    }
    if (c->cursor == m->sequence) {
        return SRT_UNCHANGED;
    }
    memcpy(out, src + sizeof *m, c->width * sizeof(double));
    c->cursor = m->sequence;
    return SRT_OK;
}

/**
 * Copy the oldest relay frame and metadata without advancing the ring. Returns
 * EMPTY when no frame exists, INVALID for a wrong role or corrupt tail, and
 * DISCONNECTED for an inactive session. On SRT_OK, write metadata and width
 * doubles to the caller's buffers, even for an invalidation frame. Leave the
 * tail in place if delivery is busy so the relay can retry in order.
 */
int srt_peek(srt_channel *c, double *out, srt_meta *m) {
    if (!srt_active(c)) {
        return SRT_DISCONNECTED;
    }
    if (c->role != RELAY) {
        return SRT_INVALID;
    }
    size_t tail = c->h->tail;
    if (tail >= c->slots) {
        return SRT_INVALID;
    }
    /* Acquiring head makes the producer's frame writes visible. Until
     * consume releases tail, the producer cannot reuse this slot.
     */
    if (tail == c->h->head) {
        return SRT_EMPTY;
    }
    const char *src = c->ring + tail * c->stride;
    memcpy(m, src, sizeof *m);
    memcpy(out, src + sizeof *m, c->width * sizeof(double));
    return SRT_OK;
}
/**
 * Advance the relay tail after successful delivery of a peeked frame. Returns
 * INVALID for a wrong role or empty ring, otherwise OK. This function does not
 * check session activity; callers must coordinate retirement and handle life.
 */
int srt_consume(srt_channel *c) {
    if (c->role != RELAY || c->h->tail == c->h->head) {
        return SRT_INVALID;
    }
    size_t next = (c->h->tail + 1) % c->slots;
    atomic_store_explicit(&c->h->tail, next, memory_order_release);
    return SRT_OK;
}
