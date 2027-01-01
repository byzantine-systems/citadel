/* rng_drbg.h over the real BearSSL, with injected providers and synthetic
 * seeds, against a reference that calls BearSSL directly. The known answers are
 * RFC 6979 A.2.5's P-256 nonces, derived with this same DRBG.
 *
 * Planted defects (each run on a copy of the tree):
 * | Defect | Caught by |
 * |---|---|
 * | a reseed instantiates again | reference |
 * | a rejected report still updates the key | reference |
 * | the reseed is skipped when due | reference, bounded |
 * | bytes are generated before the seed check | reference, known_answer |
 * | an unseeded request is granted | a crash in refusals |
 * | a null buffer is not refused | a crash in refusals |
 * | two report counters swapped in the record | status_record |
 * | the reserved bytes are left as they were | status_record |
 */
#include "check.h"
#include "prop.h"

#include "rng_drbg.h"
#include "rng_status.h"

#include <bearssl_hash.h>
#include <chrysopolis/orchestrator_abi.h>

#include <stdint.h>
#include <string.h>

enum : size_t { out_capacity = ((size_t)1 << 16) + 64 };

/* A provider that reports what the test tells it to. */
typedef struct {
  rng_sample next;
  uint8_t fill;
  size_t calls;
  /* What the last call wrote. */
  uint8_t wrote[rng_seed_capacity];
} script;

static rng_sample play(void *ctx, uint8_t *buf, size_t capacity) {
  script *s = ctx;
  s->calls++;
  CHECK(capacity == rng_seed_capacity);
  for (size_t i = 0; i < capacity; i++) {
    buf[i] = (uint8_t)(s->fill + i);
    s->wrote[i] = buf[i];
  }
  s->fill = (uint8_t)(s->fill + 31);
  return s->next;
}

static uint8_t got[out_capacity];
static uint8_t want[out_capacity];

static bool untouched(const uint8_t *buf, size_t len) {
  for (size_t i = 0; i < len; i++) {
    if (buf[i] != 0xee) {
      return false;
    }
  }
  return true;
}

static void test_refusals(void) {
  rng_drbg rng = {};
  script s = {.next = {.len = 64}};
  const rng_provider p = {
      .source = rng_source_jitter, .collect = play, .ctx = &s};
  memset(got, 0xee, sizeof(got));
  CHECK(rng_drbg_fill(&rng, &p, got, 32).result == rng_not_seeded);
  CHECK(untouched(got, 64));
  /* An unseeded fill never seeds on its own. Boot decides that. */
  CHECK_EQ_U64(s.calls, 0);
  CHECK(rng_drbg_reseed(&rng, &p) == rng_verdict_accepted);
  CHECK(rng_drbg_fill(&rng, &p, nullptr, 1).result == rng_bad_buffer);
  CHECK(rng_drbg_fill(&rng, &p, nullptr, 0).result == rng_ok);
  CHECK_EQ_U64(rng.state.requests, 0);
}

/* Random fills and scripted reports against BearSSL driven by hand. */
static void test_reference(void) {
  prop_rng draw = prop_seed(0xd4b6);
  size_t reseeds = 0;
  size_t rejected = 0;
  for (size_t round = 0; round < 40; round++) {
    rng_drbg rng = {};
    br_hmac_drbg_context ref = {};
    script s = {.next = {.len = 64}, .fill = (uint8_t)round};
    const rng_provider p = {.source = prop_chance(&draw, 50)
                                          ? rng_source_jitter
                                          : rng_source_fallback,
                            .collect = play,
                            .ctx = &s};
    CHECK(rng_drbg_reseed(&rng, &p) == rng_verdict_accepted);
    br_hmac_drbg_init(&ref, &br_sha256_vtable, s.wrote, 64);
    for (size_t i = 0; i < 40; i++) {
      s.next = (rng_sample){
          .len = prop_below(&draw, 80),
          .health = prop_chance(&draw, 80) ? rng_health_ok : rng_health_stuck};
      const size_t calls = s.calls;
      const size_t len = prop_chance(&draw, 50) ? prop_below(&draw, 200)
                                                : prop_below(&draw, 1u << 17);
      const size_t n = len < out_capacity ? len : out_capacity;
      memset(got, 0xee, sizeof(got));
      const rng_grant g = rng_drbg_fill(&rng, &p, got, n);
      CHECK(g.result == rng_ok);
      CHECK_EQ_U64(g.granted, n < 65536 ? n : 65536);
      if (s.calls != calls) {
        const bool good = s.next.health == rng_health_ok && s.next.len >= 32 &&
                          s.next.len <= 64;
        reseeds += good;
        rejected += !good;
        if (good) {
          br_hmac_drbg_update(&ref, s.wrote, s.next.len);
        }
      }
      if (g.granted > 0) {
        br_hmac_drbg_generate(&ref, want, g.granted);
      }
      CHECK(memcmp(got, want, g.granted) == 0);
      CHECK(untouched(got + g.granted, sizeof(got) - g.granted));
    }
  }
  CHECK(reseeds > 20);
  CHECK(rejected > 20);
}

/* The provider runs at least once per interval, and one-byte reads count for
 * a whole charge. */
static void test_bounded(void) {
  rng_drbg rng = {};
  script s = {.next = {.len = 64}};
  const rng_provider p = {
      .source = rng_source_jitter, .collect = play, .ctx = &s};
  CHECK(rng_drbg_reseed(&rng, &p) == rng_verdict_accepted);
  for (size_t i = 0; i < 257; i++) {
    CHECK_EQ_U64(s.calls, 1);
    CHECK(rng_drbg_fill(&rng, &p, got, 1).result == rng_ok);
  }
  CHECK_EQ_U64(s.calls, 2);
  CHECK_EQ_U64(rng.state.reports[rng_verdict_accepted], 2);
}

static uint8_t nibble(char c) {
  return (uint8_t)(c <= '9' ? c - '0' : c - 'A' + 10);
}

static void from_hex(const char *hex, uint8_t *out, size_t len) {
  for (size_t i = 0; i < len; i++) {
    out[i] = (uint8_t)(nibble(hex[2 * i]) << 4 | nibble(hex[2 * i + 1]));
  }
}

typedef struct {
  uint8_t seed[64];
} fixed_seed;

static rng_sample give_seed(void *ctx, uint8_t *buf, size_t capacity) {
  const fixed_seed *f = ctx;
  memcpy(buf, f->seed, capacity);
  return (rng_sample){.len = capacity};
}

/* RFC 6979 A.2.5, SHA-256 with message "sample": the seed is the private key
 * then the message hash (already below the group order), and the first output
 * is the nonce k. */
static void test_known_answer(void) {
  fixed_seed f = {};
  from_hex("C9AFA9D845BA75166B5C215767B1D6934E50C3DB36E89B127B8A622B120F6721",
           f.seed, 32);
  br_sha256_context h = {};
  br_sha256_init(&h);
  br_sha256_update(&h, "sample", 6);
  br_sha256_out(&h, f.seed + 32);
  uint8_t k[32] = {};
  from_hex("A6E3C57DD01ABE90086538398355DD4C3B17AA873382B0F24D6129493D8AAD60",
           k, sizeof(k));
  rng_drbg rng = {};
  const rng_provider p = {
      .source = rng_source_jitter, .collect = give_seed, .ctx = &f};
  CHECK(rng_drbg_reseed(&rng, &p) == rng_verdict_accepted);
  CHECK(rng_drbg_fill(&rng, &p, got, 32).granted == 32);
  CHECK(memcmp(got, k, sizeof(k)) == 0);
}

/* The record passes its generated checker, repeats the state field by field
 * and is a function of the state alone, so two keys with equal states give
 * equal records. */
static void test_status_record(void) {
  chryso_rng_status records[2] = {};
  for (size_t i = 0; i < 2; i++) {
    rng_drbg rng = {};
    script s = {.next = {.len = 64}, .fill = (uint8_t)(1 + 100 * i)};
    const rng_provider p = {
        .source = rng_source_jitter, .collect = play, .ctx = &s};
    CHECK(rng_drbg_reseed(&rng, &p) == rng_verdict_accepted);
    static const rng_sample rejected[] = {
        {.len = 65},
        {.len = 64, .health = rng_health_skewed},
        {.len = 0},
        {.len = 31},
    };
    /* Verdict v is reported v + 1 times, so no two counters are equal. */
    for (size_t v = 0; v < sizeof(rejected) / sizeof(rejected[0]); v++) {
      s.next = rejected[v];
      for (size_t n = 0; n < v + 2; n++) {
        CHECK(rng_drbg_reseed(&rng, &p) == (rng_verdict)(v + 1));
      }
    }
    CHECK(rng_drbg_fill(&rng, &p, got, 5000).granted == 5000);

    chryso_rng_status *r = &records[i];
    memset(r, 0xee, sizeof(*r));
    rng_status_encode(&rng.state, rng_health_periodic, 7, r);
    uint8_t bytes[sizeof(*r)] = {};
    memcpy(bytes, r, sizeof(bytes));
    CHECK(chryso_check_rng_status(bytes, sizeof(bytes)) ==
          chryso_abi_reject_ok);
    CHECK_EQ_U64(r->quality, chryso_rng_quality_healthy);
    CHECK_EQ_U64(r->source, chryso_rng_source_jitter);
    CHECK_EQ_U64(r->health, chryso_rng_health_periodic);
    CHECK_EQ_U64(r->incarnation, 7);
    for (size_t v = 0; v < rng_verdict_count; v++) {
      CHECK_EQ_U64(r->reports[v], v + 1);
    }
    CHECK_EQ_U64(r->requests, 1);
    CHECK_EQ_U64(r->bytes, 5000);
    CHECK_EQ_U64(r->until_reseed, rng_reseed_retry - 5000);
  }
  CHECK(memcmp(&records[0], &records[1], sizeof(records[0])) == 0);
}

int main(void) {
  test_refusals();
  test_reference();
  test_bounded();
  test_known_answer();
  test_status_record();
  return check_finish("rng_drbg");
}
