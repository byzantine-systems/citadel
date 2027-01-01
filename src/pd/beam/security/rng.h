#ifndef CHRYSOPOLIS_RUNTIME_RNG_H
#define CHRYSOPOLIS_RUNTIME_RNG_H 1

#include "rng_drbg.h"

#include <chrysopolis/beam_random.h>

#include <stddef.h>
#include <stdint.h>

/*
 * beam_server's random number generator, a BearSSL HMAC-DRBG seeded from
 * counter jitter. Nothing here yields, so callers need no lock. Seeds, state
 * and output are never logged.
 */

/* Seed the DRBG and libc's rand(), and print the RNG boot line. Call once,
 * after runtime_syscalls_register. False means no source gave a seed, and the
 * boot must stop. */
[[__nodiscard__]] bool rng_init(void);

/* Write min(len, 64 KiB) random bytes, reseeding first when due. Any result
 * but ok writes nothing. */
[[__nodiscard__]] rng_grant rng_fill(void *buf, size_t len);

/* The current status, which carries no secret. */
void rng_observe(uint64_t incarnation, chryso_rng_status *out);

/* 2026-01-01T00:00:00Z, the least CLOCK_REALTIME ever reads. */
static constexpr uint64_t rng_realtime_epoch_sec = 1767225600;

/* What CLOCK_REALTIME adds to the monotonic clock, the epoch plus an offset
 * below 15 minutes drawn each boot. Subtract it from an absolute realtime
 * deadline. */
[[__nodiscard__]] uint64_t rng_realtime_base_sec(void);

#endif
