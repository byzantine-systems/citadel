/* runtime_token_counter.h, runtime_tls_row.h and runtime_drain.h: thread
 * identity, thread-specific data teardown, the root drain decision and the
 * root starvation test.
 *
 * Planted defects, each applied to a copy of runtime_drain.h, and the law
 * that kills it.
 *   the drain ignores `starved`          test_drain_starved
 *   no starvation once the counter wraps test_root_starved (wrap rows)
 *   a zero quantum starves               test_root_starved (zero rows)
 *   starved only past the quantum        test_root_starved (exact row)
 */
#include "check.h"

#include "runtime_drain.h"
#include "runtime_tls_row.h"
#include "runtime_token_counter.h"

#include <stdint.h>

static void test_tokens_never_repeat(void) {
  runtime_token_counter counter = {.next = 32};
  uintptr_t previous = 0;
  for (size_t i = 0; i < 100; i++) {
    uintptr_t token = 0;
    CHECK(runtime_token_counter_next(&counter, &token));
    CHECK(i == 0 || token == previous + 1);
    previous = token;
  }
  CHECK_EQ_U64(previous, 131);
}

/* The last two values: UINTPTR_MAX - 1 is handed out, UINTPTR_MAX never is,
 * and exhaustion is sticky without touching the output. */
static void test_token_exhaustion(void) {
  runtime_token_counter counter = {.next = UINTPTR_MAX - 1};
  uintptr_t token = 0;
  CHECK(runtime_token_counter_next(&counter, &token));
  CHECK(token == UINTPTR_MAX - 1);
  for (size_t i = 0; i < 3; i++) {
    token = 7;
    CHECK(!runtime_token_counter_next(&counter, &token));
    CHECK_EQ_U64(token, 7);
  }
}

enum : size_t { key_count = 4 };

/* Destructor bookkeeping shared by the fakes below. */
static size_t destructor_calls;
static void *last_destroyed;
static void **reset_row;
static size_t resets_left;
static runtime_key_slot *mutable_keys;

static void count_destructor(void *value) {
  destructor_calls++;
  last_destroyed = value;
}

/* Sets key 0 again while resets_left lasts, as a pthread_setspecific call from
 * a destructor would. */
static void resetting_destructor(void *value) {
  destructor_calls++;
  if (resets_left > 0) {
    resets_left--;
    reset_row[0] = value;
  }
}

/* Deletes key 1 from inside a destructor, as pthread_key_delete would. */
static void deleting_destructor(void *value) {
  (void)value;
  destructor_calls++;
  mutable_keys[1] = (runtime_key_slot){};
}

static bool row_is_clear(void *const row[]) {
  for (size_t i = 0; i < key_count; i++) {
    if (row[i] != nullptr) {
      return false;
    }
  }
  return true;
}

static void test_destructor_rules(void) {
  int values[key_count] = {};
  const runtime_key_slot keys[key_count] = {
      {.destructor = count_destructor, .used = true},
      /* No destructor: value dropped silently. */
      {.destructor = nullptr, .used = true},
      /* Deleted key: its destructor must not run. */
      {.destructor = count_destructor, .used = false},
      {.destructor = count_destructor, .used = true},
  };
  void *row[key_count] = {&values[0], &values[1], &values[2], nullptr};

  destructor_calls = 0;
  runtime_tls_finish_row(keys, row, key_count, 4);
  CHECK_EQ_U64(destructor_calls, 1);
  CHECK(last_destroyed == &values[0]);
  CHECK(row_is_clear(row));
}

/* A destructor that keeps setting its key is bounded by the pass count, and
 * whatever it leaves behind is still cleared. */
static void test_pass_limit(void) {
  static int value = 0;
  for (size_t resets = 0; resets < 8; resets++) {
    const runtime_key_slot keys[key_count] = {
        {.destructor = resetting_destructor, .used = true},
    };
    void *row[key_count] = {&value};
    destructor_calls = 0;
    reset_row = row;
    resets_left = resets;

    runtime_tls_finish_row(keys, row, key_count, 4);
    CHECK_EQ_U64(destructor_calls, resets < 4 ? resets + 1 : 4);
    CHECK(row_is_clear(row));
  }

  const runtime_key_slot keys[key_count] = {
      {.destructor = count_destructor, .used = true},
  };
  void *row[key_count] = {&value};
  destructor_calls = 0;
  runtime_tls_finish_row(keys, row, key_count, 0);
  CHECK_EQ_U64(destructor_calls, 0);
  CHECK(row_is_clear(row));
}

static void test_key_deleted_during_teardown(void) {
  int values[2] = {};
  runtime_key_slot keys[key_count] = {
      {.destructor = deleting_destructor, .used = true},
      {.destructor = count_destructor, .used = true},
  };
  void *row[key_count] = {&values[0], &values[1]};
  mutable_keys = keys;
  destructor_calls = 0;

  runtime_tls_finish_row(keys, row, key_count, 4);
  CHECK_EQ_U64(destructor_calls, 1);
  CHECK(row_is_clear(row));
}

/* Each table row, and the loop it drives: at most `limit` yields. */
static void test_drain_table(void) {
  CHECK(runtime_drain_next(false, false, 0, 4) == runtime_drain_idle);
  CHECK(runtime_drain_next(false, false, 4, 4) == runtime_drain_idle);
  CHECK(runtime_drain_next(false, false, UINT32_MAX, 4) == runtime_drain_idle);
  CHECK(runtime_drain_next(false, true, 0, 4) == runtime_drain_run);
  CHECK(runtime_drain_next(false, true, 3, 4) == runtime_drain_run);
  CHECK(runtime_drain_next(false, true, 4, 4) == runtime_drain_rearm);
  CHECK(runtime_drain_next(false, true, 0, 0) == runtime_drain_rearm);

  for (uint32_t limit = 0; limit < 8; limit++) {
    for (uint32_t busy = 0; busy < 12; busy++) {
      /* A queue that empties after `busy` rounds. */
      uint32_t yields = 0;
      runtime_drain_step step = runtime_drain_run;
      for (uint32_t rounds = 0; step == runtime_drain_run; rounds++) {
        step = runtime_drain_next(false, rounds < busy, rounds, limit);
        yields += step == runtime_drain_run;
      }
      CHECK_EQ_U64(yields, busy < limit ? busy : limit);
      CHECK(step == (busy <= limit ? runtime_drain_idle : runtime_drain_rearm));
    }
  }
}

/* A root back from starvation goes to the event loop at once, whatever else
 * holds, and never lends the busy cothreads another round. */
static void test_drain_starved(void) {
  for (uint32_t limit = 0; limit < 8; limit++) {
    for (uint32_t rounds = 0; rounds < 12; rounds++) {
      CHECK(runtime_drain_next(true, true, rounds, limit) ==
            runtime_drain_rearm);
      CHECK(runtime_drain_next(true, false, rounds, limit) ==
            runtime_drain_rearm);
    }
  }
  CHECK(runtime_drain_next(true, true, UINT32_MAX, UINT32_MAX) ==
        runtime_drain_rearm);
}

/* Starved exactly when the counter has moved at least a quantum past the
 * root's last turn, across a wrap, and never with a zero quantum. */
static void test_root_starved(void) {
  CHECK(!runtime_root_starved(100, 100, 10));
  CHECK(!runtime_root_starved(109, 100, 10));
  CHECK(runtime_root_starved(110, 100, 10));
  CHECK(runtime_root_starved(UINT64_MAX, 0, 10));
  /* The counter wrapped between the two reads. */
  CHECK(!runtime_root_starved(3, UINT64_MAX - 5, 10));
  CHECK(runtime_root_starved(4, UINT64_MAX - 5, 10));
  CHECK(!runtime_root_starved(UINT64_MAX, 0, 0));
  CHECK(!runtime_root_starved(0, 0, 0));

  uint64_t seed = 0x9e3779b97f4a7c15U;
  for (uint32_t i = 0; i < 4096; i++) {
    seed = seed * 6364136223846793005U + 1442695040888963407U;
    const uint64_t seen = seed;
    const uint64_t gap = (seed >> 17) & 0xffffU;
    const uint64_t quantum = (seed >> 41) & 0xffffU;
    /* `seen + gap` may wrap, and the verdict depends on the gap alone. */
    CHECK(runtime_root_starved(seen + gap, seen, quantum) ==
          (quantum != 0 && gap >= quantum));
  }
}

int main(void) {
  test_drain_table();
  test_drain_starved();
  test_root_starved();
  test_tokens_never_repeat();
  test_token_exhaustion();
  test_destructor_rules();
  test_pass_limit();
  test_key_deleted_during_teardown();
  return check_finish("pthread");
}
