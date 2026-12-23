#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>

_Static_assert(sizeof(pthread_mutex_t) <= 64, "mutex slot too small");
_Static_assert(_Alignof(pthread_mutex_t) <= 8, "unsupported alignment");
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "need lock-free session flag");

int init_guard(pthread_mutex_t *m) {
    pthread_mutexattr_t a;
    int rc = pthread_mutexattr_init(&a);
    if (rc) return rc;
    rc = pthread_mutexattr_setpshared(&a, PTHREAD_PROCESS_SHARED);
    if (!rc) rc = pthread_mutexattr_setrobust(&a, PTHREAD_MUTEX_ROBUST);
    if (!rc) rc = pthread_mutex_init(m, &a);
    pthread_mutexattr_destroy(&a);
    return rc;
}

void set_ready(_Atomic uint64_t *flag, uint64_t value) {
    atomic_store_explicit(flag, value, memory_order_release);
}
uint64_t ready(_Atomic uint64_t *flag) {
    return atomic_load_explicit(flag, memory_order_acquire);
}

int take_guard(pthread_mutex_t *m, _Atomic uint64_t *flag) {
    int rc = pthread_mutex_trylock(m);
    for (int i = 0; rc == EBUSY && i < 128; i++) rc = pthread_mutex_trylock(m);
    if (rc == EBUSY) return 1;
    if (rc) {
        set_ready(flag, 0);
        // Never recover a partially written session.
        if (rc == EOWNERDEAD) pthread_mutex_unlock(m);
        return 2;
    }
    if (ready(flag) != 1) {
        pthread_mutex_unlock(m);
        return 2;
    }
    return 0;
}
int drop_guard(pthread_mutex_t *m) { return pthread_mutex_unlock(m); }
