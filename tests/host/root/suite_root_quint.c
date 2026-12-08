/*
 * The Quint spec of Root (specs/root) replayed through Root's C units.
 *
 * Each `.lines` file (nix/itf-to-root-lines.py over .#quint-traces) starts
 * with the image Root boots on, then gives every step's input and the
 * decide, reply and observe lines the spec answered with. root_sut.c runs
 * the input through restart_plan.c, command.c, spec.c and status.c, and this
 * suite renders Root's answer in the same format. The two lines must be
 * equal. Root's callbacks never interleave in a single-threaded PD, so
 * replaying one step at a time is faithful.
 *
 * Across the corpus every slot command row (start, stop and reclaim
 * answered ok), every decision and every reply result the image allows must
 * be reached, each one a witness the spec gate also requires. Agreement on
 * every step of the corpus is evidence, not a proof.
 *
 * Planted defects, each killed on a copy of the tree (traces of 77 that
 * diverged, recorded here)
 *
 *   plan_slot quarantines one charge early        7
 *   decide_start accepts an equal generation      1
 *   tally counts already_done as rejected        34
 *   root_sut leaves reply word 1 at 0            13
 *   root_sut START keeps the old generation      55
 *
 * The equal generation survived the 76 walk and test traces, so
 * startSameGenerationTest now puts that START in every corpus. A number
 * that is not one, a file with no end line and a line longer than the
 * buffer each fail naming the file and line.
 *
 * Run as `suite_root_quint --replay DIR`.
 */
#include "check.h"
#include "root_sut.h"

#include <dirent.h>
#include <errno.h>
#include <inttypes.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static constexpr size_t line_capacity = 4096;
static constexpr size_t max_files = 512;
static constexpr size_t name_capacity = 256;
static constexpr size_t max_list = 64;
/* The harness's restart entry and PPC channel, which the spec leaves
 * abstract. */
static constexpr uint64_t harness_entry = 0x200000;
static constexpr unsigned int harness_pp = 11;

/* --- reading ------------------------------------------------------------ */

typedef enum : uint8_t {
  read_line_ok,
  read_line_eof,
  read_line_too_long,
  read_line_error,
} read_line_status;

[[nodiscard]] static read_line_status read_line(FILE *stream, char *buffer,
                                                size_t capacity) {
  if (fgets(buffer, (int)capacity, stream) == nullptr) {
    return ferror(stream) ? read_line_error : read_line_eof;
  }
  const size_t len = strlen(buffer);
  if (len != 0 && buffer[len - 1] == '\n') {
    buffer[len - 1] = '\0';
    return read_line_ok;
  }
  if (feof(stream)) {
    return read_line_ok;
  }
  int ch = 0;
  do {
    ch = fgetc(stream);
  } while (ch != '\n' && ch != EOF);
  return ferror(stream) ? read_line_error : read_line_too_long;
}

typedef struct {
  const char *data;
  size_t length;
} text_view;

static text_view view_of(const char *text) {
  return (text_view){.data = text, .length = strlen(text)};
}

static bool view_is(text_view v, const char *literal) {
  const size_t n = strlen(literal);
  return v.length == n && memcmp(v.data, literal, n) == 0;
}

/* The token after the first space-separated `key=` in line, or false. */
[[nodiscard]] static bool field(text_view line, const char *key,
                                text_view *out) {
  const size_t key_len = strlen(key);
  size_t at = 0;
  while (at < line.length) {
    size_t end = at;
    while (end < line.length && line.data[end] != ' ') {
      end++;
    }
    if (end - at > key_len && memcmp(line.data + at, key, key_len) == 0 &&
        line.data[at + key_len] == '=') {
      *out = (text_view){.data = line.data + at + key_len + 1,
                         .length = end - at - key_len - 1};
      return true;
    }
    at = end + 1;
  }
  return false;
}

typedef enum : uint8_t {
  parse_ok,
  parse_empty,
  parse_malformed,
  parse_range,
} parse_status;

/* Decimal only, no sign and no spaces: the corpus writes nothing else. */
[[nodiscard]] static parse_status parse_u64(text_view text, uint64_t *out) {
  char digits[24] = {};
  if (text.length == 0) {
    return parse_empty;
  }
  if (text.length >= sizeof digits) {
    return parse_range;
  }
  for (size_t i = 0; i < text.length; i++) {
    if (text.data[i] < '0' || text.data[i] > '9') {
      return parse_malformed;
    }
  }
  memcpy(digits, text.data, text.length);
  errno = 0;
  char *end = nullptr;
  const uintmax_t value = strtoumax(digits, &end, 10);
  if (end != digits + text.length) {
    return parse_malformed;
  }
  if (errno == ERANGE || value > UINT64_MAX) {
    return parse_range;
  }
  *out = (uint64_t)value; /* bounded above */
  return parse_ok;
}

[[nodiscard]] static bool number(text_view line, const char *key,
                                 uint64_t *out) {
  text_view token = {};
  return field(line, key, &token) && parse_u64(token, out) == parse_ok;
}

/* A comma-separated list of at most capacity numbers. */
[[nodiscard]] static bool numbers(text_view line, const char *key,
                                  uint64_t out[], size_t capacity,
                                  size_t *count) {
  text_view token = {};
  if (!field(line, key, &token)) {
    return false;
  }
  size_t n = 0;
  size_t at = 0;
  while (at <= token.length) {
    size_t end = at;
    while (end < token.length && token.data[end] != ',') {
      end++;
    }
    if (n == capacity ||
        parse_u64((text_view){.data = token.data + at, .length = end - at},
                  &out[n]) != parse_ok) {
      return false;
    }
    n++;
    at = end + 1;
  }
  *count = n;
  return true;
}

/* --- rendering ---------------------------------------------------------- */

typedef struct {
  char data[line_capacity];
  size_t length;
  bool overflow;
} line_builder;

[[gnu::format(printf, 2, 3)]] static void append(line_builder *b,
                                                 const char *format, ...) {
  if (b->overflow) {
    return;
  }
  va_list args;
  va_start(args, format);
  const int written =
      vsnprintf(b->data + b->length, sizeof b->data - b->length, format, args);
  va_end(args);
  if (written < 0 || (size_t)written >= sizeof b->data - b->length) {
    b->overflow = true;
    return;
  }
  b->length += (size_t)written;
}

static const char *const action_names[] = {
    [root_restart_resume] = "resume",
    [root_restart_giveup_budget_exhausted] = "giveup_budget",
    [root_restart_giveup_window_exhausted] = "giveup_window",
    [root_restart_giveup_lifetime_exhausted] = "giveup_lifetime",
    [root_restart_giveup_no_entry] = "giveup_no_entry",
    [root_restart_ignore_gone] = "ignore_gone",
    [root_restart_hold] = "hold",
    [root_restart_quarantine] = "quarantine",
};

static const char *const state_names[] = {
    [root_child_live] = "live",
    [root_child_gone] = "gone",
    [root_child_stopped] = "stopped",
    [root_child_quarantined] = "quarantined",
};

static const char *const outcome_names[] = {
    [root_spec_absent] = "absent",
    [root_spec_applied] = "applied",
    [root_spec_unchanged] = "unchanged",
    [root_spec_kept] = "kept",
};

static const char *const result_names[] = {
    [chryso_ctl_result_unset] = "unset",
    [chryso_ctl_result_ok] = "ok",
    [chryso_ctl_result_refused] = "refused",
    [chryso_ctl_result_ignored] = "ignored",
    [chryso_ctl_result_rate_limited] = "rate_limited",
    [chryso_ctl_result_bad_arg] = "bad_arg",
    [chryso_ctl_result_bad_version] = "bad_version",
    [chryso_ctl_result_internal_error] = "internal_error",
    [chryso_ctl_result_already_done] = "already_done",
    [chryso_ctl_result_stale] = "stale",
};

static const char *name_of(const char *const table[], size_t count,
                           size_t index) {
  return index < count && table[index] != nullptr ? table[index] : "unknown";
}

#define NAME(table, index)                                                     \
  name_of((table), sizeof(table) / sizeof((table)[0]), (size_t)(index))

static void append_record(line_builder *b, const root_child_record *r) {
  append(b, "%s:%u:%u:%u:%" PRIu64 ":%" PRIu64, NAME(state_names, r->state),
         r->lifetime_count, r->window_count, (unsigned)r->last_charge_valid,
         r->last_charge_ticks, r->slot_generation);
}

/* Child ids 0 to the highest present one, as the corpus lists budgets. */
static unsigned int child_span(const root_sut *s) {
  unsigned int span = 0;
  for (unsigned int c = 0; c < chryso_child_count; c++) {
    if (((s->image.present >> c) & 1u) != 0) {
      span = c + 1;
    }
  }
  return span;
}

static void render_decide(line_builder *b, const root_sut *s,
                          const root_sut_decision *d) {
  append(b, "decide child=%u action=%s record=", d->child,
         NAME(action_names, d->action));
  append_record(b, &s->records[d->child]);
  append(b, " spec=%s seq=%" PRIu64, NAME(outcome_names, d->refreshed.outcome),
         s->status.seq);
}

static void render_reply(line_builder *b, const root_sut *s,
                         const root_sut_reply *r) {
  append(b,
         "reply result=%s values=%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64,
         NAME(result_names, r->result), r->values[0], r->values[1],
         r->values[2], r->values[3]);
  if (r->framed) {
    append(b, " tokens=%" PRIu32, s->cmd.tokens);
  } else {
    append(b, " tokens=none");
  }
}

static void render_observe(line_builder *b, const root_sut *s) {
  append(b,
         "observe seq=%" PRIu64 " incarnation=%" PRIu64 " tallies=%" PRIu64
         ",%" PRIu64 ",%" PRIu64 " tokens=%" PRIu32 " retained=%" PRIu64
         " budgets=",
         s->status.seq, s->status.beam_incarnation, s->cmd.accepted,
         s->cmd.rate_limited, s->cmd.rejected, s->cmd.tokens,
         s->spec.retained.generation);
  const unsigned int span = child_span(s);
  for (unsigned int c = 0; c < span; c++) {
    append(b, "%s%" PRIu32, c != 0 ? "," : "", s->spec.retained.budget[c]);
  }
  append(b, " records=");
  bool first = true;
  for (unsigned int c = 0; c < span; c++) {
    if (((s->image.present >> c) & 1u) == 0) {
      continue;
    }
    append(b, "%s%u:", first ? "" : ",", c);
    append_record(b, &s->records[c]);
    first = false;
  }
}

/* --- replaying one file --------------------------------------------------- */

/* What the corpus must reach, by name. */
typedef struct {
  bool row_start;
  bool row_stop;
  bool row_reclaim;
  bool decided[sizeof(action_names) / sizeof(action_names[0])];
  bool answered[sizeof(result_names) / sizeof(result_names[0])];
} coverage;

typedef enum : uint8_t {
  replay_ok,
  replay_diverged,
  replay_malformed,
  replay_unreadable,
} replay_status;

/* The outputs one input owes, compared in this order. */
typedef struct {
  bool decide;
  root_sut_decision decision;
  bool reply;
  root_sut_reply answer;
  bool observe;
} owed;

typedef struct {
  const char *name;
  size_t line;
} where;

static replay_status malformed(where at, const char *why) {
  fprintf(stderr, "root_quint: %s:%zu: malformed, %s\n", at.name, at.line, why);
  return replay_malformed;
}

[[nodiscard]] static replay_status image(root_sut *s, text_view line,
                                         where at) {
  uint64_t drivers[max_list] = {};
  uint64_t slots[max_list] = {};
  size_t n_drivers = 0;
  size_t n_slots = 0;
  uint64_t beam = 0, driver_budget = 0, beam_budget = 0, hard_max = 0;
  uint64_t tokens = 0, refill = 0, slot_faults = 0, leak = 0, abi = 0;
  uint64_t cntfrq = 0, generation = 0, now = 0, seq = 0;
  const bool ok = numbers(line, "drivers", drivers, max_list, &n_drivers) &&
                  numbers(line, "slots", slots, max_list, &n_slots) &&
                  number(line, "beam", &beam) &&
                  number(line, "driver_budget", &driver_budget) &&
                  number(line, "beam_budget", &beam_budget) &&
                  number(line, "hard_max", &hard_max) &&
                  number(line, "tokens", &tokens) &&
                  number(line, "refill", &refill) &&
                  number(line, "slot_faults", &slot_faults) &&
                  number(line, "leak", &leak) && number(line, "abi", &abi) &&
                  number(line, "cntfrq", &cntfrq) &&
                  number(line, "generation", &generation) &&
                  number(line, "now", &now) && number(line, "seq", &seq);
  if (!ok || beam >= chryso_child_count || hard_max > UINT32_MAX ||
      tokens > UINT32_MAX || slot_faults > UINT32_MAX ||
      driver_budget > UINT32_MAX || beam_budget > UINT32_MAX) {
    return malformed(at, "image line");
  }
  root_image img = {
      .beam = (unsigned int)beam,
      .hard_max = (unsigned int)hard_max,
      .entry = harness_entry,
      .pp = harness_pp,
      .tokens = (uint32_t)tokens,
      .refill_ticks = refill,
      .slot_faults = (unsigned int)slot_faults,
      .leak_ticks = leak,
      .cntfrq = cntfrq,
      .boot_now = now,
      .mapped = true,
  };
  img.present |= UINT64_C(1) << beam;
  img.compiled[beam] = (uint32_t)beam_budget;
  for (size_t i = 0; i < n_drivers + n_slots; i++) {
    const uint64_t c = i < n_drivers ? drivers[i] : slots[i - n_drivers];
    if (c >= chryso_child_count) {
      return malformed(at, "child id");
    }
    img.present |= UINT64_C(1) << c;
    if (i < n_drivers) {
      img.drivers |= UINT64_C(1) << c;
    } else {
      img.slots |= UINT64_C(1) << c;
    }
    img.compiled[c] = (uint32_t)driver_budget;
  }
  root_sut_init(s, &img, (root_sut_hooks){});
  if (abi != chryso_abi_version || generation != s->status.root_generation ||
      seq != s->status.seq) {
    fprintf(stderr,
            "root_quint: %s:%zu: image disagrees with Root's own constants\n",
            at.name, at.line);
    return replay_diverged;
  }
  return replay_ok;
}

[[nodiscard]] static replay_status step(root_sut *s, text_view line,
                                        text_view kind, where at, owed *due,
                                        coverage *cover) {
  *due = (owed){.observe = true};
  uint64_t value = 0;
  if (view_is(kind, "tick")) {
    if (!number(line, "d", &value)) {
      return malformed(at, "tick");
    }
    root_sut_tick(s, value);
  } else if (view_is(kind, "commit")) {
    uint64_t budgets[max_list] = {};
    size_t n = 0;
    if (!number(line, "gen", &value) ||
        !numbers(line, "budgets", budgets, max_list, &n) ||
        n > chryso_child_count || value != s->generation + 1) {
      return malformed(at, "commit");
    }
    uint32_t budget[chryso_child_count] = {};
    for (size_t c = 0; c < n; c++) {
      if (budgets[c] > UINT32_MAX) {
        return malformed(at, "budget");
      }
      budget[c] = (uint32_t)budgets[c];
    }
    if (root_sut_commit(s, budget, spec_writer_step_count) !=
        root_sut_commit_done) {
      fprintf(stderr, "root_quint: %s:%zu: spec_writer refused the commit\n",
              at.name, at.line);
      return replay_diverged;
    }
  } else if (view_is(kind, "fault")) {
    if (!number(line, "child", &value) || value >= chryso_child_count) {
      return malformed(at, "fault");
    }
    due->decide = true;
    due->decision = root_sut_fault(s, (unsigned int)value);
    cover->decided[due->decision.action] = true;
  } else if (view_is(kind, "cmd")) {
    uint64_t op = 0, count = 0;
    uint64_t args[max_list] = {};
    size_t n = 0;
    if (!number(line, "op", &op) || !number(line, "count", &count) ||
        !numbers(line, "args", args, max_list, &n) || n != root_command_words ||
        op > UINT16_MAX) {
      return malformed(at, "cmd");
    }
    due->reply = true;
    due->answer = root_sut_command(s, (uint16_t)op, count, args);
    if (due->answer.decided) {
      due->decide = true;
      due->decision = due->answer.decision;
      cover->decided[due->decision.action] = true;
    }
    cover->answered[due->answer.result] = true;
    const bool ok = due->answer.result == chryso_ctl_result_ok;
    cover->row_start |= ok && op == chryso_pp_opcode_start_slot;
    cover->row_stop |= ok && op == chryso_pp_opcode_stop_child;
    cover->row_reclaim |= ok && op == chryso_pp_opcode_reclaim_slot;
  } else {
    return malformed(at, "unknown line");
  }
  return replay_ok;
}

/* Renders the next owed output of this kind and compares it with line. */
[[nodiscard]] static replay_status compare(const root_sut *s, const char *line,
                                           text_view kind, where at,
                                           owed *due) {
  line_builder got = {};
  if (due->decide) {
    if (!view_is(kind, "decide")) {
      return malformed(at, "expected a decide line");
    }
    render_decide(&got, s, &due->decision);
    due->decide = false;
  } else if (due->reply) {
    if (!view_is(kind, "reply")) {
      return malformed(at, "expected a reply line");
    }
    render_reply(&got, s, &due->answer);
    due->reply = false;
  } else if (due->observe) {
    if (!view_is(kind, "observe")) {
      return malformed(at, "expected an observe line");
    }
    render_observe(&got, s);
    due->observe = false;
  } else {
    return malformed(at, "an output no input owes");
  }
  if (got.overflow) {
    return malformed(at, "a rendered line overflows its buffer");
  }
  if (strcmp(got.data, line) != 0) {
    fprintf(stderr, "root_quint: %s:%zu: diverged\n  spec: %s\n  C:    %s\n",
            at.name, at.line, line, got.data);
    return replay_diverged;
  }
  return replay_ok;
}

[[nodiscard]] static replay_status replay_lines(FILE *file, root_sut *s,
                                                where at, coverage *cover) {
  char line[line_capacity] = {};
  owed due = {};
  bool booted = false;
  for (;;) {
    at.line++;
    switch (read_line(file, line, sizeof line)) {
    case read_line_ok:
      break;
    case read_line_eof:
      return malformed(at, "no end line");
    case read_line_too_long:
      return malformed(at, "a line longer than the buffer");
    case read_line_error:
      return replay_unreadable;
    }
    const text_view view = view_of(line);
    size_t space = 0;
    while (space < view.length && view.data[space] != ' ') {
      space++;
    }
    const text_view kind = {.data = view.data, .length = space};
    replay_status status = replay_ok;
    if (view_is(kind, "end")) {
      return due.decide || due.reply || due.observe || !booted
                 ? malformed(at, "end before every output")
                 : replay_ok;
    } else if (view_is(kind, "image")) {
      if (booted) {
        return malformed(at, "a second image line");
      }
      status = image(s, view, at);
      booted = true;
      due = (owed){.observe = true};
    } else if (!booted) {
      return malformed(at, "no image line first");
    } else if (view_is(kind, "decide") || view_is(kind, "reply") ||
               view_is(kind, "observe")) {
      status = compare(s, line, kind, at, &due);
    } else if (due.decide || due.reply || due.observe) {
      return malformed(at, "an input before every output");
    } else {
      status = step(s, view, kind, at, &due, cover);
    }
    if (status != replay_ok) {
      return status;
    }
  }
}

[[nodiscard]] static replay_status
replay_file(const char *dir, const char *name, root_sut *s, coverage *cover) {
  char path[line_capacity] = {};
  const int needed = snprintf(path, sizeof path, "%s/%s", dir, name);
  if (needed < 0 || (size_t)needed >= sizeof path) {
    return replay_unreadable;
  }
  FILE *file = fopen(path, "r");
  if (file == nullptr) {
    return replay_unreadable;
  }
  replay_status status = replay_lines(file, s, (where){.name = name}, cover);
  if (fclose(file) == EOF && status == replay_ok) {
    status = replay_unreadable;
  }
  return status;
}

/* --- the corpus ------------------------------------------------------------
 */

static int by_name(const void *a, const void *b) {
  return strcmp((const char *)a, (const char *)b);
}

/* The manifest's count, or 0 when it is missing or malformed. */
static uint64_t manifest_count(const char *dir) {
  char path[line_capacity] = {};
  const int needed = snprintf(path, sizeof path, "%s/manifest.txt", dir);
  if (needed < 0 || (size_t)needed >= sizeof path) {
    return 0;
  }
  FILE *file = fopen(path, "r");
  if (file == nullptr) {
    return 0;
  }
  char first[64] = {};
  char second[64] = {};
  uint64_t count = 0;
  const bool ok = read_line(file, first, sizeof first) == read_line_ok &&
                  read_line(file, second, sizeof second) == read_line_ok &&
                  strcmp(first, "quint-root-lines 1") == 0 &&
                  strncmp(second, "count ", 6) == 0 &&
                  parse_u64(view_of(second + 6), &count) == parse_ok;
  if (fclose(file) == EOF || !ok) {
    return 0;
  }
  return count;
}

int main(int argc, char **argv) {
  if (argc != 3 || strcmp(argv[1], "--replay") != 0) {
    fprintf(stderr, "usage: suite_root_quint --replay DIR\n");
    return EXIT_FAILURE;
  }
  const char *dir = argv[2];
  char names[max_files][name_capacity] = {};
  size_t n = 0;
  DIR *listing = opendir(dir);
  CHECK(listing != nullptr);
  if (listing == nullptr) {
    return check_finish("root_quint");
  }
  for (struct dirent *e = readdir(listing); e != nullptr;
       e = readdir(listing)) {
    const size_t len = strlen(e->d_name);
    if (len > 6 && strcmp(e->d_name + len - 6, ".lines") == 0) {
      CHECK(len < name_capacity && n < max_files);
      if (len < name_capacity && n < max_files) {
        memcpy(names[n++], e->d_name, len + 1);
      }
    }
  }
  CHECK(closedir(listing) == 0);
  qsort(names, n, name_capacity, by_name);
  CHECK(n != 0);
  CHECK_EQ_U64(n, manifest_count(dir));

  static root_sut sut;
  coverage cover = {};
  size_t diverged = 0;
  for (size_t i = 0; i < n; i++) {
    const replay_status status = replay_file(dir, names[i], &sut, &cover);
    if (status == replay_unreadable) {
      fprintf(stderr, "root_quint: %s: unreadable\n", names[i]);
    }
    diverged += status != replay_ok;
  }
  CHECK_EQ_U64(diverged, 0);

  CHECK(cover.row_start);
  CHECK(cover.row_stop);
  CHECK(cover.row_reclaim);
  CHECK(cover.decided[root_restart_resume]);
  CHECK(cover.decided[root_restart_giveup_budget_exhausted]);
  CHECK(cover.decided[root_restart_ignore_gone]);
  CHECK(cover.decided[root_restart_hold]);
  CHECK(cover.decided[root_restart_quarantine]);
  CHECK(cover.answered[chryso_ctl_result_ok]);
  CHECK(cover.answered[chryso_ctl_result_refused]);
  CHECK(cover.answered[chryso_ctl_result_rate_limited]);
  CHECK(cover.answered[chryso_ctl_result_bad_arg]);
  CHECK(cover.answered[chryso_ctl_result_bad_version]);
  CHECK(cover.answered[chryso_ctl_result_already_done]);
  CHECK(cover.answered[chryso_ctl_result_stale]);
  printf("root_quint: replayed %zu traces, %zu diverged\n", n, diverged);
  return check_finish("root_quint");
}
