#ifndef CHRYSOPOLIS_ROOT_SUT_H
#define CHRYSOPOLIS_ROOT_SUT_H 1

/* Root's pure units composed the way Root's main.c composes them, over an
 * image a test chooses. The C trace emitter (suite_root_fallback.c) and the
 * Quint spec's replay (suite_root_quint.c) drive this one composition, so
 * the code that writes the C traces is itself held to the spec. Hooks let a
 * suite print or check around each step without owning the composition. */
#include "command.h"
#include "restart_plan.h"
#include "root_policy.h"
#include "spec.h"
#include "spec_writer.h"
#include "status.h"

#include <stddef.h>
#include <stdint.h>

/* The image Root boots on. Root's generation is not here, since the status
 * unit fixes it. */
typedef struct {
  uint64_t present;
  uint64_t drivers;
  uint64_t slots;
  unsigned int beam;
  uint32_t compiled[chryso_child_count];
  unsigned int hard_max;
  uint64_t entry;
  unsigned int pp;
  uint32_t tokens;
  uint64_t refill_ticks;
  unsigned int slot_faults;
  uint64_t leak_ticks;
  uint64_t cntfrq;
  uint64_t boot_now;
  bool mapped;
} root_image;

typedef struct root_sut root_sut;

/* One decision, from a fault or an accepted restart. */
typedef struct {
  unsigned int child;
  root_restart_action action;
  root_child_record before;
  root_spec_result refreshed;
  root_spec_policy kept;
} root_sut_decision;

/* One command's reply. decided says a restart decision ran. verdict is the
 * result before the action, as root_command_decide gave it. */
typedef struct {
  uint16_t opcode;
  bool framed;
  chryso_ctl_result verdict;
  chryso_ctl_result result;
  uint64_t values[root_command_words];
  root_command_action action;
  bool decided;
  root_sut_decision decision;
} root_sut_reply;

/* Every callback may be null. */
typedef struct {
  void *ctx;
  void (*refresh)(void *ctx, const root_sut *s);
  void (*decided)(void *ctx, const root_sut *s, const root_sut_decision *d);
  void (*command)(void *ctx, const root_sut *s, uint16_t opcode, uint64_t count,
                  const uint64_t args[static root_command_words]);
  void (*replied)(void *ctx, const root_sut *s, const root_sut_reply *r);
} root_sut_hooks;

/* About 24 KiB of pages, so a suite keeps one static instance. */
struct root_sut {
  root_image image;
  root_sut_hooks hooks;
  root_child_record records[chryso_child_count];
  root_spec_state spec;
  root_command_state cmd;
  root_status_state status;
  /* The newest spec generation written to spec_page. */
  uint64_t generation;
  uint64_t now;
  uint64_t calls;
  chryso_spec_page spec_page;
  chryso_spec_page spec_scratch;
  chryso_root_status_page status_page;
};

typedef enum : uint8_t {
  root_sut_commit_done,
  /* spec_writer refused to begin. The page is unchanged. */
  root_sut_commit_refused,
  /* A step the writer had begun failed. */
  root_sut_commit_broken,
} root_sut_commit_result;

/* Boots Root on image, with every present child live and every slot
 * stopped, a full bucket, a zeroed spec page and a published status page. */
void root_sut_init(root_sut *s, const root_image *image, root_sut_hooks hooks);

/* A child faults or a debug restart asks for one. Root refreshes, plans,
 * commits and publishes, as root_restart_child and its callback do. */
root_sut_decision root_sut_fault(root_sut *s, unsigned int child);

/* One PPC, as protected() frames, decides and performs it. */
root_sut_reply root_sut_command(root_sut *s, uint16_t opcode, uint64_t count,
                                const uint64_t args[static root_command_words]);

/* Writes generation + 1 with these budgets through spec_writer, stopping
 * after steps of its steps. A whole commit is spec_writer_step_count. */
root_sut_commit_result
root_sut_commit(root_sut *s, const uint32_t budget[static chryso_child_count],
                unsigned int steps);

/* Flips one budget byte of the active bank without resealing it. Nothing
 * happens before the header is first written. */
void root_sut_corrupt(root_sut *s);

void root_sut_tick(root_sut *s, uint64_t ticks);

#endif
