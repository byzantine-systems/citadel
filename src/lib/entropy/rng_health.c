/* Jitter packing and health tests (rng_health.h). */
#include "rng_health.h"
#include "rng_wipe.h"

#include <string.h>

static constexpr uint64_t fnv64_offset = 0xcbf29ce484222325u;
static constexpr uint64_t fnv64_prime = 0x100000001b3u;
static constexpr uint64_t golden_ratio = 0x9e3779b97f4a7c15u;

static_assert(rng_health_samples <= UINT16_MAX,
              "every count fits its 16-bit field");

void rng_health_init(rng_health_state *state, uint64_t first_counter) {
  *state = (rng_health_state){};
  for (size_t i = 0; i < rng_health_lanes; i++) {
    state->pool[i] = fnv64_offset ^ ((uint64_t)i * golden_ratio);
  }
  state->pool[0] ^= first_counter;
}

uint8_t rng_health_scratch_byte(const rng_health_state *state) {
  const size_t n = state->samples;
  return (uint8_t)(state->pool[n % rng_health_lanes] >> (n % 8));
}

void rng_health_absorb(rng_health_state *state, uint64_t delta) {
  const size_t n = state->samples;
  if (n >= rng_health_samples) {
    return;
  }
  const uint8_t symbol = (uint8_t)(delta & 0xff);

  state->counts[symbol]++;
  /* recent is a ring, so the sample k back sits at n - k. */
  for (size_t k = 1; k <= rng_health_lags && k <= n; k++) {
    if (state->recent[(n - k) % rng_health_lags] == symbol) {
      state->matches[k - 1]++;
    }
  }
  const bool repeats =
      n > 0 && state->recent[(n - 1) % rng_health_lags] == symbol;
  state->run = (uint16_t)(repeats ? state->run + 1 : 1);
  if (state->run > state->longest_run) {
    state->longest_run = state->run;
  }
  state->recent[n % rng_health_lags] = symbol;

  const size_t lane = n % rng_health_lanes;
  state->pool[lane] ^= symbol;
  state->pool[lane] *= fnv64_prime;
  state->samples = n + 1;
}

rng_health_verdict rng_health_judge(const rng_health_state *state) {
  if (state->samples != rng_health_samples) {
    return rng_health_incomplete;
  }
  if (state->longest_run >= rng_health_run_cutoff) {
    return rng_health_stuck;
  }
  for (size_t i = 0; i < rng_health_symbols; i++) {
    if (state->counts[i] >= rng_health_count_cutoff) {
      return rng_health_skewed;
    }
  }
  for (size_t k = 0; k < rng_health_lags; k++) {
    if (state->matches[k] >= rng_health_count_cutoff) {
      return rng_health_periodic;
    }
  }
  return rng_health_ok;
}

rng_health_verdict rng_health_finish(rng_health_state *state, uint8_t *buf,
                                     size_t len, size_t *out_len) {
  const rng_health_verdict verdict = rng_health_judge(state);
  size_t n = 0;
  if (verdict == rng_health_ok && len > 0) {
    n = len < sizeof(state->pool) ? len : sizeof(state->pool);
    memcpy(buf, state->pool, n);
  }
  rng_wipe(state, sizeof(*state));
  *out_len = n;
  return verdict;
}

const char *rng_health_name(rng_health_verdict verdict) {
  switch (verdict) {
  case rng_health_ok:
    return "ok";
  case rng_health_incomplete:
    return "incomplete";
  case rng_health_stuck:
    return "stuck";
  case rng_health_skewed:
    return "skewed";
  case rng_health_periodic:
    return "periodic";
  }
  return "unknown";
}
