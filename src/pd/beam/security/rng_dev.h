#ifndef CHRYSOPOLIS_RNG_DEV_H
#define CHRYSOPOLIS_RNG_DEV_H 1

#include <stddef.h>

/*
 * The RNG's virtual files.
 *   /dev/urandom, /dev/random  DRBG output, at most 64 KiB a read, never EOF
 *   /dev/chrysorng             one chryso_rng_status per open, then EOF,
 *                              read-only, a short buffer is -EMSGSIZE
 */

[[__nodiscard__]] bool rng_dev_handles_path(const char *path);

/* A descriptor, or a negated errno. path must satisfy rng_dev_handles_path. */
[[__nodiscard__]] int rng_dev_open(const char *path, int flags);

/* rng_fill as a syscall result, the bytes written or a negated errno. */
[[__nodiscard__]] long rng_dev_fill(void *buf, size_t len);

#endif
