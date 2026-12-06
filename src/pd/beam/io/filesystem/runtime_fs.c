/*
 * LionsOS filesystem client setup and warm-start reconciliation.
 * Client bookkeeping is restored with beam_server, but the shared queues
 * survive and must be drained before request identifiers are reused.
 *
 * Commands never overlap, since a second command issued mid-command once
 * loaded a BEAM file with another command's data. A cothread holds the command
 * lock across its whole command and parks on the server's channel while it
 * waits, so the rest of the BEAM keeps running. A wait that spun instead
 * stalled every scheduler for as long as the server took, about 2 s across a
 * blk restart, long enough for OTP's own deadlines to fire. The root never
 * waits on a semaphore and uses the filesystem only during init, before ERTS
 * runs, so it takes no lock and drains completions in place.
 */
#include "runtime_fs.h"
#include "runtime_config.h"
#include "runtime_cothread_state.h"

#include <libmicrokitco.h>
#include <lions/fs/helpers.h>
#include <lions/fs/protocol.h>

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

fs_queue_t *fs_command_queue;
fs_queue_t *fs_completion_queue;
char *fs_share;

/* Free when set. Taken by the cothread whose command is in flight. */
static microkit_cothread_sem_t fs_turn;

static bool fs_on_cothread(void) {
  const microkit_cothread_ref_t self = runtime_co_current();
  return runtime_co_ready() && runtime_co_handle_valid(self) && self != 0;
}

static void fs_turn_acquire(void) {
  if (fs_on_cothread()) {
    microkit_cothread_semaphore_wait(&fs_turn);
  }
}

static void fs_turn_release(void) {
  if (fs_on_cothread()) {
    microkit_cothread_semaphore_signal(&fs_turn);
  }
}

/* Called only while the command is incomplete. Parking first and draining
 * after means a completion the drain consumes can never be waited for again.
 * A notification that came before the park leaves the channel set, so the
 * park returns at once. */
static void fs_blocking_wait(microkit_channel ch) {
  if (fs_on_cothread()) {
    microkit_cothread_wait_on_channel(ch);
  }
  fs_process_completions(NULL);
}

void runtime_fs_bind(void) {
  fs_command_queue = fs_config.server.command_queue.vaddr;
  fs_completion_queue = fs_config.server.completion_queue.vaddr;
  fs_share = fs_config.server.share.vaddr;
  microkit_cothread_semaphore_init(&fs_turn);
  microkit_cothread_semaphore_signal(&fs_turn);
  fs_set_blocking_wait(fs_blocking_wait);
  fs_set_command_lock(fs_turn_acquire, fs_turn_release);
}

static void fs_discard_stale(void) {
  /* fatfs may still be executing a command from the dead instance. Wait for
   * the command queue to empty before discarding completions, otherwise a late
   * stale completion could reuse the new mount's request id. */
  while (__atomic_load_n(&fs_command_queue->head, __ATOMIC_ACQUIRE) !=
         fs_command_queue->tail) {
    microkit_cothread_yield();
  }

  const uint64_t stale = fs_queue_length_consumer(fs_completion_queue);
  fs_queue_publish_consumption(fs_completion_queue, stale);
  printf("BEAM|restart|fs-discarded=%llu\n", (unsigned long long)stale);
}

runtime_status_t runtime_fs_start(bool warm_start) {
  if (warm_start) {
    fs_discard_stale();
  }

  fs_cmpl_t completion = {};
  const int error =
      fs_command_blocking(&completion, (fs_cmd_t){.type = FS_CMD_INITIALISE});
  if (error != 0) {
    return RUNTIME_STATUS_FS_COMMAND;
  }
  if (completion.status != FS_STATUS_SUCCESS) {
    return RUNTIME_STATUS_FS_MOUNT;
  }

  printf("FAT filesystem mounted via fs_server.\n");
  return RUNTIME_STATUS_OK;
}
