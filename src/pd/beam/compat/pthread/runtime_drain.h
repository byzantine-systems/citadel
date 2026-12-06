#ifndef CHRYSOPOLIS_RUNTIME_DRAIN_H
#define CHRYSOPOLIS_RUNTIME_DRAIN_H 1

#include <stdbool.h>
#include <stdint.h>

/*
 * Root-thread drain decision. Pure.
 *
 * A yielding cothread queues behind the root; if the root went back to the
 * event loop, it would sit unrun until an unrelated notification. The root
 * yields while anything is ready, at most `limit` rounds, then arms an
 * immediate timeout so other notifications still get served.
 *
 * libmicrokitco runs the root only when it comes up in the FIFO queue, and
 * notifications arrive only while the root waits in seL4_Recv. A cothread
 * that keeps running without blocking holds the root, and with it every
 * channel wait, off the CPU. Such a cothread yields at a preemption point
 * once the root has gone unseen for a quantum (runtime_root_starved), and
 * the root, back from starvation, returns to the event loop at once rather
 * than lending the busy cothreads `limit` more rounds.
 *
 *   starved  runnable  rounds < limit  step
 *   true     any       any             rearm  arm an immediate timeout, return
 *   false    false     any             idle   return to the event loop
 *   false    true      true            run    yield one round
 *   false    true      false           rearm  arm an immediate timeout, return
 */

typedef enum : uint8_t {
  runtime_drain_idle,
  runtime_drain_run,
  runtime_drain_rearm,
} runtime_drain_step;

[[__nodiscard__]] static inline runtime_drain_step
runtime_drain_next(bool starved, bool runnable, uint32_t rounds,
                   uint32_t limit) {
  if (starved) {
    return runtime_drain_rearm;
  }
  if (!runnable) {
    return runtime_drain_idle;
  }
  return rounds < limit ? runtime_drain_run : runtime_drain_rearm;
}

/*
 * Whether the root has gone unseen for at least `quantum` counter ticks.
 * `now` and `seen` are reads of one free-running counter, and their unsigned
 * difference stays correct across one wrap. A zero quantum never starves,
 * so an unknown counter frequency turns the preemption point off.
 */
[[__nodiscard__]] static inline bool
runtime_root_starved(uint64_t now, uint64_t seen, uint64_t quantum) {
  return quantum != 0 && now - seen >= quantum;
}

#endif
