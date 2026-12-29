#ifndef CHRYSOPOLIS_RNG_STATUS_H
#define CHRYSOPOLIS_RNG_STATUS_H 1

#include "rng_health.h"
#include "rng_state.h"

#include <chrysopolis/beam_random.h>

#include <stdint.h>

/* The RNG status record. Takes the state and not the DRBG, so no key can
 * reach it. */
void rng_status_encode(const rng_state *state, rng_health_verdict health,
                       uint64_t incarnation, chryso_rng_status *out);

#endif
