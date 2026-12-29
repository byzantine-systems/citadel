#ifndef CHRYSOPOLIS_RNG_STATE_H
#define CHRYSOPOLIS_RNG_STATE_H 1

#include "rng_provider.h"

#include <stddef.h>
#include <stdint.h>

/*
 * When the DRBG key may answer and when it must reseed. Pure. The laws are in
 * specs/rng/rng.qnt. A zeroed state is unseeded, quality never falls, and
 * counters saturate.
 */

typedef enum : uint8_t {
  rng_quality_unseeded,
  rng_quality_degraded,
  rng_quality_healthy,
} rng_quality;

/* Only an accepted report reaches the DRBG. */
typedef enum : uint8_t {
  rng_verdict_accepted,
  /* Longer than the buffer, so its contents are void. */
  rng_verdict_overrun,
  rng_verdict_unhealthy,
  rng_verdict_empty,
  rng_verdict_short,
  rng_verdict_count,
} rng_verdict;

typedef enum : uint8_t {
  rng_ok,
  rng_not_seeded,
  rng_bad_buffer,
  /* Internal to the fill loop. */
  rng_reseed_due,
} rng_result;

/* In bytes. Requires 0 < charge <= max_request <= retry <= interval and
 * 0 < min_seed <= capacity. */
typedef struct {
  /* Charge between reseed attempts on a healthy key. */
  uint64_t interval;
  /* The same after a degraded or rejected report. */
  uint64_t retry;
  size_t max_request;
  /* The least a request costs, so short reads reseed too. */
  size_t charge;
  size_t min_seed;
  size_t capacity;
} rng_policy;

typedef struct {
  rng_source source;
  bool healthy;
  size_t len;
} rng_report;

typedef struct {
  rng_quality quality;
  /* The strongest accepted source, the newest among equals. */
  rng_source source;
  /* Charge left before a reseed attempt. */
  uint64_t until;
  uint64_t reports[rng_verdict_count];
  uint64_t requests;
  uint64_t bytes;
} rng_state;

typedef struct {
  rng_result result;
  size_t granted;
} rng_grant;

[[__nodiscard__]] rng_verdict rng_judge(const rng_policy *policy,
                                        rng_report report);

/* Record a report. The caller updates the DRBG exactly when it is accepted. */
[[__nodiscard__]] rng_verdict
rng_state_absorb(rng_state *state, const rng_policy *policy, rng_report report);

/* Ask for len bytes. ok grants min(len, max_request), anything else changes
 * nothing. After reseed_due one absorb, whatever its verdict, is enough. */
[[__nodiscard__]] rng_grant
rng_state_take(rng_state *state, const rng_policy *policy, size_t len);

[[__nodiscard__]] const char *rng_quality_name(rng_quality quality);
[[__nodiscard__]] const char *rng_source_name(rng_source source);

#endif
