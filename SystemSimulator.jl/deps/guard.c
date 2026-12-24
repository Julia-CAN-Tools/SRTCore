#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>

/* SharedMemoryBus.jl reserves eight UInt64 words for each mutex. Julia
 * passes the address of the first word and keeps the mapping alive in ccall.
 */
_Static_assert(sizeof(pthread_mutex_t) <= 64, "mutex slot too small");
_Static_assert(_Alignof(pthread_mutex_t) <= 8, "unsupported alignment");
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "need lock-free session flag");

/**
 * Initialize a mutex in suitably aligned, caller-provided shared memory.
 * The session creator calls this once per stream before publishing readiness.
 * Process sharing lets mapped peers use the same mutex. Robustness lets the
 * next locker detect that an owner died while holding it.
 *
 * Return zero on success or the pthread error code from the failed operation.
 * Destroy the temporary attributes even when mutex initialization fails.
 */
int init_guard(pthread_mutex_t *mutex) {
    pthread_mutexattr_t attributes;
    int rc = pthread_mutexattr_init(&attributes);
    if (rc) {
        return rc;
    }

    rc = pthread_mutexattr_setpshared(&attributes, PTHREAD_PROCESS_SHARED);
    if (!rc) {
        rc = pthread_mutexattr_setrobust(&attributes, PTHREAD_MUTEX_ROBUST);
    }
    if (!rc) {
        rc = pthread_mutex_init(mutex, &attributes);
    }
    pthread_mutexattr_destroy(&attributes);
    return rc;
}

/**
 * Store a session readiness value or committed stream sequence in an aligned
 * shared atomic word. Call after writing the data that the value announces.
 * An acquire load observing this release can then see those earlier writes.
 */
void set_ready(_Atomic uint64_t *flag, uint64_t value) {
    atomic_store_explicit(flag, value, memory_order_release);
}

/**
 * Return the current readiness or sequence value from a shared atomic word.
 * Acquire ordering pairs with publication by set_ready. The result is a
 * snapshot, and a sequence hint still requires guarded access to the record.
 */
uint64_t ready(_Atomic uint64_t *flag) {
    return atomic_load_explicit(flag, memory_order_acquire);
}

/**
 * Try to lock a stream mutex while its shared session flag is ready (one).
 * Return 0 with the mutex held, 1 after bounded contention, or 2 when the
 * session is retired or a lock error makes it unusable. Only a return of 0
 * grants ownership to the caller, who must finish by calling drop_guard.
 */
int take_guard(pthread_mutex_t *mutex, _Atomic uint64_t *flag) {
    /* One initial attempt plus at most 128 retries. This bounds the number
     * of lock attempts, without sleeping or promising a wall-clock deadline.
     */
    int rc = pthread_mutex_trylock(mutex);
    for (int i = 0; rc == EBUSY && i < 128; i++) {
        rc = pthread_mutex_trylock(mutex);
    }
    if (rc == EBUSY) {
        return 1;
    }
    if (rc) {
        /* A dead owner may have left a partially written record. Retire
         * the entire session before giving up the inconsistent mutex.
         * EOWNERDEAD grants ownership even though trylock reports an error.
         * Unlock without marking it consistent so it cannot be reused.
         */
        set_ready(flag, 0);
        if (rc == EOWNERDEAD) {
            pthread_mutex_unlock(mutex);
        }
        return 2;
    }

    /* The session may have retired before we acquired this stream lock. */
    if (ready(flag) != 1) {
        pthread_mutex_unlock(mutex);
        return 2;
    }
    return 0;
}

/**
 * Release a stream mutex held by the calling thread after a successful
 * take_guard and completion of all protected record access. Return zero
 * on success or the pthread error code from unlock.
 */
int drop_guard(pthread_mutex_t *mutex) {
    return pthread_mutex_unlock(mutex);
}
