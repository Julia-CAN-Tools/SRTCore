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

_Static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__ && sizeof(void*) == 8,
               "requires little endian 64 bit");
_Static_assert(__atomic_always_lock_free(8, 0), "requires lock-free shared words");
typedef _Atomic uint64_t word;
typedef struct {
    word active;
    uint64_t magic, session, schema, group, width, capacity, readers;
    word writer, relay, dropped;
    _Alignas(64) word head;
    _Alignas(64) word tail;
} header;
typedef struct {
    _Alignas(64) word claimed, middle;
    uint64_t back;
} lane;
enum { WRITER=1, READER=2, RELAY=3, DIRTY=4 };
struct srt_channel {
    header *h;
    lane *lanes;
    char *frames, *ring;
    size_t bytes, stride, width, slots, readers, index;
    int role, creator;
    uint64_t front, cursor, last_step, stamp;
};

uint64_t srt_now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

srt_channel *srt_channel_open(const char *path, uint64_t session, uint64_t schema,
    uint64_t group, uint64_t width, uint64_t capacity, uint64_t readers, int create) {
    if (!session || !width || width > (1u<<20) || !capacity || capacity > (1u<<24)
        || !readers || readers > 256) return NULL;
    const uint64_t magic = UINT64_C(0x5352544950430001);
    size_t stride = sizeof(srt_meta) + width*sizeof(double);
    /* One spare slot distinguishes full from empty. A second is reserved
       for an invalidation when ordinary telemetry is backlogged. */
    size_t bytes = sizeof(header)+readers*sizeof(lane)+(3*readers+capacity+2)*stride;
    srt_channel *c = calloc(1,sizeof *c);
    if (!c) return NULL;
    int fd = open(path,O_RDWR|O_NOFOLLOW|O_CLOEXEC|(create ? O_CREAT|O_EXCL : 0),0600);
    if (fd < 0) { free(c); return NULL; }
    struct stat st;
    if ((create && ftruncate(fd,bytes)) || fstat(fd,&st) || !S_ISREG(st.st_mode)
        || st.st_size != (off_t)bytes) goto fail;
    header *h = mmap(NULL,bytes,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);
    if (h == MAP_FAILED) goto fail;
    c->h=h; c->bytes=bytes; c->creator=create; c->width=width;
    c->readers=readers; c->stride=stride; c->slots=capacity+2;
    c->lanes=(lane *)(h+1);
    c->frames=(char *)(c->lanes+readers);
    c->ring=c->frames+3*readers*stride;
    if (create) {
        h->magic=magic; h->session=session; h->schema=schema; h->group=group;
        h->width=width; h->capacity=capacity; h->readers=readers;
        for (size_t i=0;i<readers;i++) {
            c->lanes[i].middle=1;
            c->lanes[i].back=2;
        }
        atomic_store_explicit(&h->active,1,memory_order_release);
    } else if (!h->active || h->magic!=magic || h->session!=session || h->schema!=schema
               || h->group!=group || h->width!=width || h->capacity!=capacity
               || h->readers!=readers) {
        munmap(h,bytes);
        goto fail;
    }
    close(fd);
    return c;
fail:
    close(fd);
    if (create) unlink(path);
    free(c);
    return NULL;
}

int srt_active(const srt_channel *c) { return c->h->active == 1; }
void srt_retire(srt_channel *c) { if (c->creator) c->h->active=0; }
void srt_close(srt_channel *c) {
    if (c) { srt_retire(c); munmap(c->h,c->bytes); free(c); }
}
uint64_t srt_dropped(const srt_channel *c) { return c->h->dropped; }

static int claim(srt_channel *c, word *flag, int role) {
    if (!srt_active(c)) return SRT_DISCONNECTED;
    if (c->role || atomic_exchange(flag,1)) return SRT_BUSY;
    c->role=role;
    return SRT_OK;
}
int srt_bind_writer(srt_channel *c) {
    if (c->role || c->h->writer) return SRT_BUSY;
#ifdef MADV_POPULATE_WRITE
    /* Resolve first-write faults on the producer mapping during setup.
       Older kernels can reject this optional hint. This does not pin pages. */
    (void)madvise(c->h,c->bytes,MADV_POPULATE_WRITE);
#endif
    return claim(c,&c->h->writer,WRITER);
}
int srt_bind_relay(srt_channel *c) { return claim(c,&c->h->relay,RELAY); }
int srt_bind_reader(srt_channel *c,uint64_t i) {
    if (i>=c->readers) return SRT_INVALID;
    int rc=claim(c,&c->lanes[i].claimed,READER);
    if (!rc) c->index=i;
    return rc;
}

static void store_frame(char *dst,const srt_meta *m,const double *x,size_t width) {
    memcpy(dst,m,sizeof *m);
    memcpy(dst+sizeof *m,x,width*sizeof(double));
}

int srt_publish(srt_channel *c,const double *x,uint64_t step,double time,
                uint64_t stamp,int valid) {
    if (!srt_active(c)) return SRT_DISCONNECTED;
    if (c->role!=WRITER || step<c->last_step || stamp<c->stamp ||
        !isfinite(time) || c->cursor==UINT64_MAX) return SRT_INVALID;
    for (size_t j=0;j<c->width;j++) if (!isfinite(x[j])) valid=0;
    srt_meta m={++c->cursor,step,stamp,time,!!valid};
    c->last_step=step; c->stamp=stamp;
    for (size_t i=0;i<c->readers;i++) {
        lane *l=&c->lanes[i];
        if (l->back>2) return SRT_INVALID;
        store_frame(c->frames+(3*i+l->back)*c->stride,&m,x,c->width);
        /* Release the completed slot and acquire the returned spare.
           Only this producer can mark the middle slot dirty. */
        l->back=atomic_exchange_explicit(&l->middle,l->back|DIRTY,memory_order_acq_rel)&3;
    }
    size_t head=c->h->head, tail=c->h->tail;
    if (head>=c->slots || tail>=c->slots) return SRT_INVALID;
    size_t next=(head+1)%c->slots;
    if (next==tail || (valid && (next+1)%c->slots==tail)) {
        c->h->dropped++;
    } else {
        store_frame(c->ring+head*c->stride,&m,x,c->width);
        atomic_store_explicit(&c->h->head,next,memory_order_release);
    }
    return SRT_OK;
}

int srt_has_update(const srt_channel *c) {
    return c->role==READER && (c->lanes[c->index].middle & DIRTY) != 0;
}

int srt_read_latest(srt_channel *c,double *out,srt_meta *m,uint64_t age,uint64_t now) {
    if (!srt_active(c)) return SRT_DISCONNECTED;
    if (c->role!=READER) return SRT_INVALID;
    lane *l=&c->lanes[c->index];
    if (l->middle & DIRTY)
        c->front=atomic_exchange_explicit(&l->middle,c->front,memory_order_acq_rel)&3;
    if (c->front>2) return SRT_INVALID;
    char *src=c->frames+(3*c->index+c->front)*c->stride;
    memcpy(m,src,sizeof *m);
    if (!m->sequence) return SRT_EMPTY;
    if (now==UINT64_MAX) now=srt_now_ns();
    if (!m->valid || m->timestamp_ns>now) return SRT_INVALID;
    if (now-m->timestamp_ns>age) return SRT_STALE;
    if (c->cursor==m->sequence) return SRT_UNCHANGED;
    memcpy(out,src+sizeof *m,c->width*sizeof(double));
    c->cursor=m->sequence;
    return SRT_OK;
}

/* Retain the tail on BUSY so the relay can retry without reordering. */
int srt_peek(srt_channel *c,double *out,srt_meta *m) {
    if (!srt_active(c)) return SRT_DISCONNECTED;
    if (c->role!=RELAY) return SRT_INVALID;
    size_t tail=c->h->tail;
    if (tail>=c->slots) return SRT_INVALID;
    if (tail==c->h->head) return SRT_EMPTY;
    char *src=c->ring+tail*c->stride;
    memcpy(m,src,sizeof *m);
    memcpy(out,src+sizeof *m,c->width*sizeof(double));
    return SRT_OK;
}
int srt_consume(srt_channel *c) {
    if (c->role!=RELAY || c->h->tail==c->h->head) return SRT_INVALID;
    atomic_store_explicit(&c->h->tail,(c->h->tail+1)%c->slots,memory_order_release);
    return SRT_OK;
}
