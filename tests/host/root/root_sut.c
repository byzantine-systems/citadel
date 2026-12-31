/* Root's main.c restated over the pure units, each callback reduced to its
 * decisions and its publication. Microkit calls (restart, stop, logging) are
 * left out, since they change no state the units or the page hold. */
#include "root_sut.h"

#include <stdatomic.h>
#include <string.h>

static bool is_slot(const root_sut *s, unsigned int child) {
  return child < chryso_child_count && ((s->image.slots >> child) & 1u) != 0;
}

static bool publishing(const root_sut *s) {
  return s->image.mapped && s->status.enabled;
}

/* Every callback ends in one publication while the page is mapped. */
static void publish(root_sut *s, unsigned int child,
                    const chryso_root_event *event) {
  if (publishing(s)) {
    (void)root_status_publish(&s->status, &s->status_page, child,
                              &s->records[child], s->now, true, event, 1);
  }
}

void root_sut_init(root_sut *s, const root_image *image, root_sut_hooks hooks) {
  memset(s, 0, sizeof(*s));
  s->image = *image;
  s->hooks = hooks;
  s->now = image->boot_now;
  for (unsigned int c = 0; c < chryso_child_count; c++) {
    if (is_slot(s, c)) {
      s->records[c].state = root_child_stopped;
    }
  }
  root_spec_init(&s->spec);
  root_command_init(&s->cmd, image->tokens, image->refill_ticks, s->now, true);
  root_status_init(&s->status, image->mapped ? &s->status_page : nullptr,
                   image->present, image->slots, s->now, image->cntfrq,
                   image->compiled);
}

/* root_restart_child refreshes the spec, plans, commits the record, notes it
 * on the status state, then publishes. */
root_sut_decision root_sut_fault(root_sut *s, unsigned int child) {
  root_sut_decision d = {.child = child, .kept = s->spec.retained};
  if (s->hooks.refresh != nullptr) {
    s->hooks.refresh(s->hooks.ctx, s);
  }
  d.refreshed =
      root_spec_consume(&s->spec, s->image.mapped ? &s->spec_page : nullptr,
                        &s->spec_scratch, s->image.present);
  root_child_record *record = &s->records[child];
  d.before = *record;
  const root_restart_inputs in = {
      .child = child,
      .compiled = s->image.compiled[child],
      .hard_max = s->image.hard_max,
      .entry = s->image.entry,
      .slot = is_slot(s, child),
      .window =
          {
              .faults = s->image.slot_faults,
              .leak_ticks = s->image.leak_ticks,
          },
      .clock_available = true,
      .now_ticks = s->now,
  };
  const root_restart_plan_result plan =
      root_restart_plan(&s->spec, record, &in);
  d.action = plan.action;
  switch (plan.action) {
  case root_restart_ignore_gone:
    break;
  case root_restart_resume:
    *record = plan.next;
    root_status_note_restart(&s->status, child, s->now, true,
                             child == s->image.beam);
    break;
  case root_restart_giveup_budget_exhausted:
  case root_restart_giveup_window_exhausted:
  case root_restart_giveup_lifetime_exhausted:
  case root_restart_giveup_no_entry:
    root_record_give_up(record);
    root_status_note_gone(&s->status, child, s->now, true);
    break;
  case root_restart_hold:
  case root_restart_quarantine:
    /* A slot is charged and held, never restarted by Root. */
    *record = plan.next;
    root_status_note_stopped(&s->status, child, s->now, true);
    break;
  }
  const chryso_root_event outcome = {
      .ticks = s->now,
      .kind = chryso_root_event_kind_restart,
      .child = (uint8_t)child,
      .a = record->lifetime_count,
  };
  publish(s, child, &outcome);
  if (s->hooks.decided != nullptr) {
    s->hooks.decided(s->hooks.ctx, s, &d);
  }
  return d;
}

/* As root_command_slot, START, STOP and RECLAIM change only the slot's
 * record, publish once and reply {generation, seq, lifetime, 0}. */
static void slot_effect(root_sut *s, root_command_decision *d) {
  const unsigned int child = d->child.value;
  root_child_record *record = &s->records[child];
  chryso_root_control_kind kind = chryso_root_control_kind_unset;
  switch (d->action) {
  case root_command_start_slot:
    record->slot_generation = d->args[3];
    record->state = root_child_live;
    root_status_note_restart(&s->status, child, s->now, true, false);
    kind = chryso_root_control_kind_start_slot;
    break;
  case root_command_stop_slot:
    record->state = root_child_stopped;
    root_status_note_stopped(&s->status, child, s->now, true);
    kind = chryso_root_control_kind_stop_slot;
    break;
  case root_command_reclaim_slot:
    *record = root_slot_reclaim(record);
    kind = chryso_root_control_kind_reclaim_slot;
    break;
  case root_command_restart:
  case root_command_none:
    return;
  }
  const chryso_root_event control = {
      .ticks = s->now,
      .kind = chryso_root_event_kind_control,
      .child = (uint8_t)child,
      .detail = kind,
      .a = d->args[2],
      .b = record->slot_generation,
  };
  publish(s, child, &control);
  d->values[0] = record->slot_generation;
  d->values[1] = s->status.seq;
  d->values[2] = record->lifetime_count;
  root_command_complete(&s->cmd, d);
}

root_sut_reply
root_sut_command(root_sut *s, uint16_t opcode, uint64_t count,
                 const uint64_t args[static root_command_words]) {
  root_sut_reply r = {.opcode = opcode};
  s->calls++;
  if (s->hooks.command != nullptr) {
    s->hooks.command(s->hooks.ctx, s, opcode, count, args);
  }
  const chryso_ctl_result framed =
      root_command_frame(&s->cmd, s->image.pp, s->image.pp, opcode, count);
  if (framed != chryso_ctl_result_ok) {
    r.verdict = framed;
    r.result = framed;
  } else {
    const root_command_view view = {
        .abi_version = chryso_abi_version,
        .root_generation = s->status.root_generation,
        .beam_incarnation = s->status.beam_incarnation,
        .cntfrq = s->status.frequency,
        .seq = s->status.seq,
        .publishing = publishing(s),
        .present_mask = s->image.present,
        .driver_mask = s->image.drivers,
        .slot_mask = s->image.slots,
        .slot_entry = s->image.entry,
        .child_count = chryso_child_count,
        .records = s->records,
    };
    root_command_decision d =
        root_command_decide(&s->cmd, &view, opcode, args, s->now, true);
    r.framed = true;
    r.verdict = d.result;
    r.action = d.action;
    if (d.action == root_command_restart) {
      /* root_command_restart_child */
      r.decided = true;
      r.decision = root_sut_fault(s, d.child.value);
      const root_restart_action action = r.decision.action;
      if (action == root_restart_ignore_gone) {
        d.result = chryso_ctl_result_refused;
      } else {
        d.values[0] = action == root_restart_resume
                          ? chryso_root_event_kind_restart
                          : chryso_root_event_kind_giveup;
        d.values[1] = root_status_giveup(action);
        d.values[2] = s->records[d.child.value].lifetime_count;
        d.values[3] = s->status.seq;
        root_command_complete(&s->cmd, &d);
      }
    } else {
      slot_effect(s, &d);
    }
    r.result = d.result;
    memcpy(r.values, d.values, sizeof(r.values));
  }
  if (s->hooks.replied != nullptr) {
    s->hooks.replied(s->hooks.ctx, s, &r);
  }
  return r;
}

root_sut_commit_result
root_sut_commit(root_sut *s, const uint32_t budget[static chryso_child_count],
                unsigned int steps) {
  uint8_t desired[chryso_child_count] = {};
  for (unsigned int c = 0; c < chryso_child_count; c++) {
    if (((s->image.present >> c) & 1u) != 0) {
      desired[c] = chryso_root_desired_running;
    }
  }
  spec_writer writer = {};
  spec_writer_init(&writer);
  if (spec_writer_begin(&writer, &s->spec_page, ++s->generation, budget,
                        desired) != spec_write_ok) {
    return root_sut_commit_refused;
  }
  for (unsigned int i = 0; i < steps && i < spec_writer_step_count; i++) {
    if (spec_writer_step(&writer, (spec_writer_step_kind)i) != spec_write_ok) {
      return root_sut_commit_broken;
    }
  }
  return root_sut_commit_done;
}

void root_sut_corrupt(root_sut *s) {
  const uint8_t *bytes = (const uint8_t *)&s->spec_page;
  bool written = false;
  for (size_t i = 0; i < sizeof(chryso_spec_header); i++) {
    written |= bytes[i] != 0;
  }
  if (!written) {
    return;
  }
  const uint32_t active = atomic_load(&s->spec_page.header.active_bank);
  uint8_t *bank = (uint8_t *)&s->spec_page.banks[active];
  bank[offsetof(chryso_spec_bank, budget)] ^= 0x40;
}

void root_sut_tick(root_sut *s, uint64_t ticks) { s->now += ticks; }
