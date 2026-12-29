#ifndef CHRYSOPOLIS_RNG_HEALTH_H
#define CHRYSOPOLIS_RNG_HEALTH_H 1

#include <stddef.h>
#include <stdint.h>

/*
 * Packs jitter samples into a seed pool and judges whether it may seed the
 * DRBG. Pure. A sample is the low byte of a counter delta.
 *
 * The claim is a quarter bit per sample. Each cutoff is the smallest count a
 * source at that bound reaches with probability at most 2^-20, as in SP
 * 800-90B section 4.4. Passing is not an entropy estimate.
 */

enum : size_t {
  rng_health_lanes = 8,
  rng_health_lags = 8,
  rng_health_symbols = 256,
  rng_health_samples = 1024,
  rng_health_pool_bytes = rng_health_lanes * sizeof(uint64_t),
};

static constexpr uint16_t rng_health_run_cutoff = 81;
static constexpr uint16_t rng_health_count_cutoff = 915;

typedef enum : uint8_t {
  rng_health_ok,
  /* Too few samples. */
  rng_health_incomplete,
  /* One symbol repeats in a run. */
  rng_health_stuck,
  /* One symbol dominates. */
  rng_health_skewed,
  /* Samples match those 1 to 8 back, a short cycle. */
  rng_health_periodic,
} rng_health_verdict;

typedef struct {
  uint64_t pool[rng_health_lanes];
  size_t samples;
  uint16_t counts[rng_health_symbols];
  uint16_t matches[rng_health_lags];
  uint8_t recent[rng_health_lags];
  uint16_t run;
  uint16_t longest_run;
} rng_health_state;

void rng_health_init(rng_health_state *state, uint64_t first_counter);

/* A byte for the collection loop to store, so each delta spans real work. */
[[__nodiscard__]] uint8_t
rng_health_scratch_byte(const rng_health_state *state);

/* Samples past rng_health_samples are ignored. */
void rng_health_absorb(rng_health_state *state, uint64_t delta);

/* The first failing test in enum order, or ok. */
[[__nodiscard__]] rng_health_verdict
rng_health_judge(const rng_health_state *state);

/* Judge, copy up to len pool bytes into buf when healthy, and wipe the state.
 * *out_len is the count, 0 when unhealthy. */
[[__nodiscard__]] rng_health_verdict rng_health_finish(rng_health_state *state,
                                                       uint8_t *buf, size_t len,
                                                       size_t *out_len);

[[__nodiscard__]] const char *rng_health_name(rng_health_verdict verdict);

#endif
