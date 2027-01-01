/* The DRBG key's life (rng_state.h, specs/rng/rng.qnt). */
#include "rng_state.h"

#include <stdckdint.h>

static void add_saturating(uint64_t *counter, uint64_t n) {
  if (ckd_add(counter, *counter, n)) {
    *counter = UINT64_MAX;
  }
}

/* The best quality a source can give. */
static rng_quality strength(rng_source source) {
  switch (source) {
  case rng_source_jitter:
    return rng_quality_healthy;
  case rng_source_fallback:
    return rng_quality_degraded;
  case rng_source_none:
    break;
  }
  return rng_quality_unseeded;
}

rng_verdict rng_judge(const rng_policy *policy, rng_report report) {
  /* First, since the provider wrote past its buffer whatever else it says. */
  if (report.len > policy->capacity) {
    return rng_verdict_overrun;
  }
  if (!report.healthy) {
    return rng_verdict_unhealthy;
  }
  if (report.len == 0) {
    return rng_verdict_empty;
  }
  return report.len < policy->min_seed ? rng_verdict_short
                                       : rng_verdict_accepted;
}

rng_verdict rng_state_absorb(rng_state *state, const rng_policy *policy,
                             rng_report report) {
  const rng_verdict verdict = rng_judge(policy, report);
  add_saturating(&state->reports[verdict], 1);
  if (verdict == rng_verdict_accepted) {
    const rng_quality given = strength(report.source);
    if (given >= state->quality) {
      state->quality = given;
      state->source = report.source;
    }
    state->until =
        given == rng_quality_healthy ? policy->interval : policy->retry;
  } else if (state->quality != rng_quality_unseeded) {
    state->until = policy->retry;
  }
  return verdict;
}

rng_grant rng_state_take(rng_state *state, const rng_policy *policy,
                         size_t len) {
  if (state->quality == rng_quality_unseeded) {
    return (rng_grant){.result = rng_not_seeded};
  }
  if (len == 0) {
    return (rng_grant){.result = rng_ok};
  }
  const size_t n = len < policy->max_request ? len : policy->max_request;
  const size_t charge = n > policy->charge ? n : policy->charge;
  if (state->until < charge) {
    return (rng_grant){.result = rng_reseed_due};
  }
  state->until -= charge;
  add_saturating(&state->requests, 1);
  add_saturating(&state->bytes, n);
  return (rng_grant){.result = rng_ok, .granted = n};
}

const char *rng_quality_name(rng_quality quality) {
  switch (quality) {
  case rng_quality_unseeded:
    return "unseeded";
  case rng_quality_degraded:
    return "degraded";
  case rng_quality_healthy:
    return "healthy";
  }
  return "unknown";
}

const char *rng_source_name(rng_source source) {
  switch (source) {
  case rng_source_none:
    return "none";
  case rng_source_jitter:
    return "jitter";
  case rng_source_fallback:
    return "fallback";
  }
  return "unknown";
}
