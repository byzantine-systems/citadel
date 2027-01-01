/* The DRBG and the state that guards it (rng_drbg.h). */
#include "rng_drbg.h"
#include "rng_wipe.h"

#include <bearssl_hash.h>

rng_verdict rng_drbg_reseed(rng_drbg *rng, const rng_provider *provider) {
  uint8_t raw[rng_seed_capacity] = {};
  const rng_sample sample = provider->collect(provider->ctx, raw, sizeof(raw));
  const bool first = rng->state.quality == rng_quality_unseeded;
  const rng_report report = {.source = provider->source,
                             .healthy = sample.health == rng_health_ok,
                             .len = sample.len};
  const rng_verdict verdict =
      rng_state_absorb(&rng->state, &rng_policy_default, report);
  rng->health = sample.health;
  if (verdict == rng_verdict_accepted) {
    if (first) {
      br_hmac_drbg_init(&rng->drbg, &br_sha256_vtable, raw, sample.len);
    } else {
      /* Keyed with the old K and V too, so weak bytes lose nothing. */
      br_hmac_drbg_update(&rng->drbg, raw, sample.len);
    }
  }
  rng_wipe(raw, sizeof(raw));
  return verdict;
}

rng_grant rng_drbg_fill(rng_drbg *rng, const rng_provider *provider,
                        uint8_t *buf, size_t len) {
  if (buf == nullptr && len != 0) {
    return (rng_grant){.result = rng_bad_buffer};
  }
  rng_grant grant = rng_state_take(&rng->state, &rng_policy_default, len);
  if (grant.result == rng_reseed_due) {
    /* A rejected report is counted and the old key keeps serving. */
    (void)rng_drbg_reseed(rng, provider);
    grant = rng_state_take(&rng->state, &rng_policy_default, len);
  }
  if (grant.granted > 0) {
    br_hmac_drbg_generate(&rng->drbg, buf, grant.granted);
  }
  return grant;
}
