#ifndef CHRYSOPOLIS_RNG_DRBG_H
#define CHRYSOPOLIS_RNG_DRBG_H 1

#include "rng_provider.h"
#include "rng_state.h"

#include <bearssl_rand.h>

#include <stddef.h>
#include <stdint.h>

/*
 * BearSSL's HMAC-DRBG behind the decisions of rng_state.h. BearSSL checks
 * neither seeding nor request length, so nothing else may call it. A zeroed
 * rng_drbg is unseeded. Never copy or print one.
 */

/* The most seed material one report carries. */
enum : size_t { rng_seed_capacity = 64 };

/* Far inside SP 800-90A table 2's limits. A leaked key predicts at most 1 MiB
 * of output. */
static constexpr uint64_t rng_reseed_interval = UINT64_C(1) << 20;
static constexpr uint64_t rng_reseed_retry = UINT64_C(1) << 16;
static constexpr size_t rng_max_request = (size_t)1 << 16;
static constexpr size_t rng_min_charge = (size_t)1 << 12;
static constexpr size_t rng_min_seed = 32;

static_assert(rng_min_charge > 0 && rng_min_charge <= rng_max_request &&
                  rng_max_request <= rng_reseed_retry &&
                  rng_reseed_retry <= rng_reseed_interval,
              "one reseed attempt always lets the request through");
static_assert(rng_min_seed > 0 && rng_min_seed <= rng_seed_capacity,
              "a full report can seed");

static constexpr rng_policy rng_policy_default = {
    .interval = rng_reseed_interval,
    .retry = rng_reseed_retry,
    .max_request = rng_max_request,
    .charge = rng_min_charge,
    .min_seed = rng_min_seed,
    .capacity = rng_seed_capacity,
};

typedef struct {
  br_hmac_drbg_context drbg;
  rng_state state;
  /* The last report's verdict. */
  rng_health_verdict health;
} rng_drbg;

/* Run provider once and fold an accepted report into the key. */
[[__nodiscard__]] rng_verdict rng_drbg_reseed(rng_drbg *rng,
                                              const rng_provider *provider);

/* Reseed if due, then write min(len, max_request) bytes. Any result but ok
 * writes nothing. */
[[__nodiscard__]] rng_grant rng_drbg_fill(rng_drbg *rng,
                                          const rng_provider *provider,
                                          uint8_t *buf, size_t len);

#endif
