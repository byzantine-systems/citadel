/* rng_health.h against an oracle that recounts the whole sequence. Samples are
 * synthetic.
 *
 * Planted defects (each run on a copy of the tree):
 * | Defect | Caught by |
 * |---|---|
 * | the run never resets | oracle, cutoffs, finish |
 * | the lag test looks at k + 1 back | oracle |
 * | a cutoff compared with > | oracle, cutoffs |
 * | the high bits of the delta are judged | judges_the_folded_byte |
 * | the pool is emitted when unhealthy | finish |
 * | the state is not wiped | finish |
 */
#include "check.h"
#include "prop.h"

#include "rng_health.h"

#include <stdint.h>
#include <string.h>

static constexpr size_t rounds = 4000;

typedef struct {
  uint8_t s[rng_health_samples];
} sequence;

static void feed(rng_health_state *state, const sequence *q) {
  rng_health_init(state, 12345);
  for (size_t i = 0; i < rng_health_samples; i++) {
    rng_health_absorb(state, q->s[i]);
  }
}

static rng_health_verdict recount(const sequence *q) {
  size_t longest = 0;
  for (size_t i = 0; i < rng_health_samples; i++) {
    size_t end = i;
    while (end < rng_health_samples && q->s[end] == q->s[i]) {
      end++;
    }
    longest = end - i > longest ? end - i : longest;
    i = end - 1;
  }
  if (longest >= 81) {
    return rng_health_stuck;
  }
  for (unsigned v = 0; v < 256; v++) {
    size_t n = 0;
    for (size_t i = 0; i < rng_health_samples; i++) {
      n += q->s[i] == v;
    }
    if (n >= 915) {
      return rng_health_skewed;
    }
  }
  for (size_t k = 1; k <= 8; k++) {
    size_t n = 0;
    for (size_t i = k; i < rng_health_samples; i++) {
      n += q->s[i] == q->s[i - k];
    }
    if (n >= 915) {
      return rng_health_periodic;
    }
  }
  return rng_health_ok;
}

/* A cycle of up to 12 symbols, disturbed at a drawn rate, so every verdict
 * and both sides of each cutoff are drawn. */
static void draw(prop_rng *rng, sequence *q) {
  uint8_t cycle[12] = {};
  const size_t period = 1 + prop_below(rng, 12);
  const size_t alphabet = 1 + prop_below(rng, 6);
  for (size_t i = 0; i < period; i++) {
    cycle[i] = (uint8_t)prop_below(rng, alphabet);
  }
  const unsigned noise = (unsigned)prop_below(rng, 30);
  for (size_t i = 0; i < rng_health_samples; i++) {
    q->s[i] = prop_chance(rng, noise) ? (uint8_t)(16 + prop_below(rng, 32))
                                      : cycle[i % period];
  }
}

static void test_oracle(void) {
  prop_rng rng = prop_seed(0x4ea174);
  size_t seen[5] = {};
  for (size_t n = 0; n < rounds; n++) {
    sequence q = {};
    draw(&rng, &q);
    rng_health_state state = {};
    feed(&state, &q);
    const rng_health_verdict want = recount(&q);
    CHECK(rng_health_judge(&state) == want);
    seen[want]++;
  }
  CHECK(seen[rng_health_ok] > 100);
  CHECK(seen[rng_health_stuck] > 100);
  CHECK(seen[rng_health_skewed] > 20);
  CHECK(seen[rng_health_periodic] > 100);
}

/* Noise with no run, bias or cycle. */
static void fair(sequence *q) {
  prop_rng rng = prop_seed(7);
  for (size_t i = 0; i < rng_health_samples; i++) {
    q->s[i] = (uint8_t)prop_next(&rng);
  }
}

static rng_health_verdict verdict_of(const sequence *q) {
  rng_health_state state = {};
  feed(&state, q);
  return rng_health_judge(&state);
}

static void test_cutoffs(void) {
  sequence q = {};
  fair(&q);
  CHECK(verdict_of(&q) == rng_health_ok);

  /* A run one short of the cutoff, then at it. */
  memset(q.s + 100, 3, 80);
  q.s[99] = 1;
  q.s[180] = 1;
  CHECK(verdict_of(&q) == rng_health_ok);
  q.s[180] = 3;
  CHECK(verdict_of(&q) == rng_health_stuck);

  /* One symbol's count one short of the cutoff, then at it. The others are
   * spread evenly, so no run forms, and are all distinct from it. */
  memset(q.s, 5, sizeof(q.s));
  size_t left = rng_health_samples - 914;
  for (size_t i = 0; i < rng_health_samples && left > 0; i += 9, left--) {
    q.s[i] = 9;
  }
  CHECK(left == 0);
  CHECK(verdict_of(&q) != rng_health_skewed);
  q.s[0] = 5;
  CHECK(verdict_of(&q) == rng_health_skewed);
}

/* Any exact cycle of length 1 to 8 fails, whatever its symbols. The
 * alternating counter passed the test this unit replaced. */
static void test_short_cycles(void) {
  for (size_t period = 1; period <= rng_health_lags; period++) {
    sequence q = {};
    for (size_t i = 0; i < rng_health_samples; i++) {
      q.s[i] = (uint8_t)(1 + i % period);
    }
    CHECK(verdict_of(&q) ==
          (period == 1 ? rng_health_stuck : rng_health_periodic));
  }
}

/* Deltas that differ only above the folded byte are one symbol. */
static void test_judges_the_folded_byte(void) {
  rng_health_state state = {};
  rng_health_init(&state, 0);
  for (size_t i = 0; i < rng_health_samples; i++) {
    rng_health_absorb(&state, ((uint64_t)i << 8) | 0x10);
  }
  CHECK(rng_health_judge(&state) == rng_health_stuck);
}

static bool is_wiped(const rng_health_state *state) {
  const rng_health_state zero = {};
  return memcmp(state, &zero, sizeof(zero)) == 0;
}

static void test_finish(void) {
  sequence q = {};
  fair(&q);
  rng_health_state state = {};
  uint8_t big[rng_health_pool_bytes + 8] = {};
  memset(big, 0xee, sizeof(big));
  size_t n = 99;
  feed(&state, &q);
  CHECK(rng_health_finish(&state, big, sizeof(big), &n) == rng_health_ok);
  CHECK_EQ_U64(n, rng_health_pool_bytes);
  CHECK(is_wiped(&state));
  for (size_t i = rng_health_pool_bytes; i < sizeof(big); i++) {
    CHECK(big[i] == 0xee);
  }

  uint8_t small[16] = {};
  feed(&state, &q);
  CHECK(rng_health_finish(&state, small, sizeof(small), &n) == rng_health_ok);
  CHECK_EQ_U64(n, sizeof(small));
  CHECK(memcmp(small, big, sizeof(small)) == 0);

  /* One changed sample changes the pool. */
  uint8_t other[rng_health_pool_bytes] = {};
  q.s[500] ^= 1;
  feed(&state, &q);
  CHECK(rng_health_finish(&state, other, sizeof(other), &n) == rng_health_ok);
  CHECK(memcmp(other, big, sizeof(other)) != 0);

  /* Unhealthy or incomplete emits nothing and still wipes. */
  memset(big, 0xee, sizeof(big));
  memset(q.s, 0, sizeof(q.s));
  feed(&state, &q);
  CHECK(rng_health_finish(&state, big, sizeof(big), &n) == rng_health_stuck);
  CHECK_EQ_U64(n, 0);
  CHECK(is_wiped(&state));
  rng_health_init(&state, 1);
  rng_health_absorb(&state, 1);
  CHECK(rng_health_finish(&state, big, sizeof(big), &n) ==
        rng_health_incomplete);
  CHECK_EQ_U64(n, 0);
  for (size_t i = 0; i < sizeof(big); i++) {
    CHECK(big[i] == 0xee);
  }
}

/* The scratch byte only reads, and samples past the last are ignored. */
static void test_extra_samples(void) {
  sequence q = {};
  fair(&q);
  rng_health_state state = {};
  feed(&state, &q);
  /* Copied as bytes, since the comparison covers the padding too. */
  rng_health_state before = {};
  memcpy(&before, &state, sizeof(before));
  (void)rng_health_scratch_byte(&state);
  rng_health_absorb(&state, 77);
  CHECK(memcmp(&state, &before, sizeof(state)) == 0);
}

int main(void) {
  test_oracle();
  test_cutoffs();
  test_short_cycles();
  test_judges_the_folded_byte();
  test_finish();
  test_extra_samples();
  return check_finish("rng_health");
}
