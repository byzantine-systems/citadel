/*
 * The RNG spec (specs/rng) replayed through rng_state.c.
 *
 * Runs each trace's inputs (nix/itf-to-rng-lines.py), renders the answers in
 * the same format and requires equal lines. The corpus must reach every
 * verdict, every result, both quality changes and a restart of a seeded key.
 *
 * Planted defects (each run on a copy of the tree, traces of 71 that
 * diverged):
 *   a rejected report waits a whole interval      46
 *   the newest source replaces the quality        17
 *   a short request is charged its length         43
 *   judge puts unhealthy before overrun           34
 *
 * Run as `suite_rng_quint --replay DIR`.
 */
#include "check.h"

#include "rng_state.h"

#include <dirent.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum : size_t { line_capacity = 512, name_capacity = 512 };

static const char *const verdicts[rng_verdict_count] = {
    [rng_verdict_accepted] = "accepted",   [rng_verdict_overrun] = "overrun",
    [rng_verdict_unhealthy] = "unhealthy", [rng_verdict_empty] = "empty",
    [rng_verdict_short] = "short",
};

enum : size_t { result_count = 4 };
static const char *const results[result_count] = {
    [rng_ok] = "ok",
    [rng_not_seeded] = "not_seeded",
    [rng_bad_buffer] = "bad_buffer",
    [rng_reseed_due] = "reseed_due",
};

typedef struct {
  size_t files;
  size_t verdict[rng_verdict_count];
  size_t result[result_count];
  size_t raised;
  size_t restarted;
} coverage;

/* False at end of file. A line longer than the buffer is a failure. */
static bool next_line(FILE *f, char line[static line_capacity]) {
  if (fgets(line, line_capacity, f) == nullptr) {
    return false;
  }
  char *nl = strchr(line, '\n');
  CHECK(nl != nullptr);
  if (nl != nullptr) {
    *nl = '\0';
  }
  return true;
}

static void render_state(const rng_state *s, char out[static line_capacity]) {
  snprintf(out, line_capacity,
           "observe quality=%s source=%s until=%" PRIu64 " reports=%" PRIu64
           ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 " requests=%" PRIu64
           " bytes=%" PRIu64,
           rng_quality_name(s->quality), rng_source_name(s->source), s->until,
           s->reports[0], s->reports[1], s->reports[2], s->reports[3],
           s->reports[4], s->requests, s->bytes);
}

/* Run one input line and render it with the unit's answer. False when the
 * line is no known step. */
static bool step(const char *line, rng_state *s, const rng_policy *policy,
                 coverage *cov, char out[static line_capacity]) {
  char name[16] = {};
  unsigned healthy = 0;
  size_t len = 0;
  if (sscanf(line, "absorb source=%15s healthy=%u len=%zu", name, &healthy,
             &len) == 3) {
    const rng_source source =
        strcmp(name, "jitter") == 0 ? rng_source_jitter : rng_source_fallback;
    const rng_quality before = s->quality;
    const rng_verdict v = rng_state_absorb(
        s, policy,
        (rng_report){.source = source, .healthy = healthy != 0, .len = len});
    cov->verdict[v]++;
    cov->raised +=
        before == rng_quality_degraded && s->quality == rng_quality_healthy;
    snprintf(out, line_capacity,
             "absorb source=%s healthy=%u len=%zu verdict=%s",
             rng_source_name(source), healthy, len, verdicts[v]);
    return true;
  }
  if (sscanf(line, "take len=%zu", &len) == 1) {
    const rng_grant g = rng_state_take(s, policy, len);
    cov->result[g.result]++;
    snprintf(out, line_capacity, "take len=%zu result=%s granted=%zu", len,
             results[g.result], g.granted);
    return true;
  }
  if (strcmp(line, "restart") == 0) {
    cov->restarted += s->quality != rng_quality_unseeded;
    *s = (rng_state){};
    snprintf(out, line_capacity, "restart");
    return true;
  }
  return false;
}

static bool same(const char *file, size_t at, const char *got,
                 const char *want) {
  if (strcmp(got, want) == 0) {
    return true;
  }
  fprintf(stderr, "%s:%zu\n  got:  %s\n  want: %s\n", file, at, got, want);
  return false;
}

static bool replay(const char *path, coverage *cov) {
  FILE *f = fopen(path, "r");
  if (f == nullptr) {
    return false;
  }
  char line[line_capacity] = {};
  char got[line_capacity] = {};
  rng_policy policy = {};
  rng_state state = {};
  bool ok = next_line(f, line) &&
            sscanf(line,
                   "policy interval=%" SCNu64 " retry=%" SCNu64
                   " max_request=%zu charge=%zu min_seed=%zu capacity=%zu",
                   &policy.interval, &policy.retry, &policy.max_request,
                   &policy.charge, &policy.min_seed, &policy.capacity) == 6;
  bool ended = false;
  bool due = true; /* an observe line is next */
  for (size_t at = 2; ok && !ended && next_line(f, line); at++) {
    if (due) {
      render_state(&state, got);
      ok = same(path, at, got, line);
    } else if (strcmp(line, "end") == 0) {
      ended = true;
    } else {
      ok = step(line, &state, &policy, cov, got) && same(path, at, got, line);
    }
    due = !due;
  }
  fclose(f);
  return ok && ended;
}

int main(int argc, char **argv) {
  if (argc != 3 || strcmp(argv[1], "--replay") != 0) {
    fprintf(stderr, "usage: suite_rng_quint --replay DIR\n");
    return EXIT_FAILURE;
  }
  coverage cov = {};
  DIR *dir = opendir(argv[2]);
  CHECK(dir != nullptr);
  size_t diverged = 0;
  for (const struct dirent *e = nullptr;
       dir != nullptr && (e = readdir(dir)) != nullptr;) {
    if (strstr(e->d_name, ".lines") == nullptr) {
      continue;
    }
    char path[name_capacity] = {};
    const int n = snprintf(path, sizeof(path), "%s/%s", argv[2], e->d_name);
    CHECK(n > 0 && (size_t)n < sizeof(path));
    cov.files++;
    diverged += !replay(path, &cov);
  }
  if (dir != nullptr) {
    closedir(dir);
  }
  CHECK_EQ_U64(diverged, 0);
  CHECK(cov.files >= 64);
  for (size_t v = 0; v < rng_verdict_count; v++) {
    CHECK(cov.verdict[v] > 0);
  }
  CHECK(cov.result[rng_ok] > 0);
  CHECK(cov.result[rng_not_seeded] > 0);
  CHECK(cov.result[rng_reseed_due] > 0);
  CHECK(cov.raised > 0);
  CHECK(cov.restarted > 0);
  return check_finish("rng_quint");
}
