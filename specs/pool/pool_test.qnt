/// Run tests for the pool spec. Each drives one process at a time and picks
/// the transition by the effect it must have, so a test cannot pass by a
/// transition it did not name.
module pool_test {
  import basicSpells.* from "../vendor/choreo/spells/basicSpells"
  import pool.* from "./pool"

  action as_node(n: Node, effect: Effect): bool =
    step_filtered(n, t => t.effects.contains(effect))

  action as_node_to(n: Node, f: Transition => bool): bool =
    step_filtered(n, f)

  pure def published(k: Slot, g: Gen, id: Id, seq: int): Message =
    Reply({ call: { k: k, g: g, op: Publish(Work(id)) }, answer: Ok(seq) })

  /// The dispatcher takes a submit and publishes it to slot 0 in the same
  /// transition, then reads the reply.
  action submitted(id: Id, seq: int): bool = submit(id)
    .then(as_node(D, device(0, 1, Publish(Work(id)))))
    .then(as_node(D, forget(D, published(0, 1, id, seq))))

  action took(k: Slot, seq: int, id: Id): bool =
    as_node(W(k), custom(Announce({ k: k, ack: seq, kind: Work(id) })))

  action did(k: Slot, id: Id): bool =
    as_node(W(k), custom(Complete({ k: k, kind: Finished(id) })))

  action read_windows: bool =
    tick(DrainTick).then(as_node(D, custom(Consume({ node: D, ev: DrainTick }))))

  def state_of(id: Id): ReqState = dstate(env).reqs.get(id).state

  def idle(n: Node): bool = listener(context(n)).size() == 0

  /// A lost wake leaves the worker with nothing to do, and only the scan's
  /// hint brings the request to completion.
  run lostWakeScanTest =
    init
      .then(submitted(1, 1))
      .then(lose_wake(0))
      .expect(idle(W(0)) and state_of(1) == Published(1))
      .then(tick(ScanTick))
      .then(as_node(D, custom(Scan)))
      .expect(env.messages.get(W(0)).contains(Wake))
      .then(took(0, 1, 1))
      .then(did(0, 1))
      .then(read_windows)
      .expect(state_of(1) == Completed and ghost.done_after_lost)

  /// With slot 1 settled away, three requests share slot 0. Two entries the
  /// worker has not taken leave no room for a third under the reserve, until
  /// the worker takes one.
  run fullTest =
    init
      .then(fault(1))
      .then(as_node(D, forget(D, SettleCmd({ k: 1, g: 1 }))))
      .then(submitted(1, 1))
      .then(lose_wake(0))
      .then(submitted(2, 2))
      .then(lose_wake(0))
      .then(submit(3))
      .then(as_node(D, device(0, 1, Publish(Work(3)))))
      .then(as_node(D, forget(D, Reply({ call: { k: 0, g: 1, op: Publish(Work(3)) }, answer: Full(0) }))))
      .expect(view(dstate(env), 0).full and state_of(3) == Queued and dstate(env).stats.fulls == 1)
      // The scan wakes the worker, it takes an entry, and the next window
      // shows the ack move, which clears full and publishes the request.
      .then(tick(ScanTick))
      .then(as_node(D, custom(Scan)))
      .then(took(0, 1, 1))
      .then(read_windows)
      .expect(not(view(dstate(env), 0).full) and view(dstate(env), 0).out == PubOut(Work(3)))

  /// A release drains the slot: the DRAIN entry is taken and reported, the
  /// fence is acked, nothing is open, and only then is the drain reported.
  run drainTest =
    init
      .then(submitted(1, 1))
      .then(took(0, 1, 1))
      .then(did(0, 1))
      .then(release(0))
      .then(as_node(D, device(0, 1, Publish(DrainEntry))))
      .then(as_node(D, forget(D, Reply({ call: { k: 0, g: 1, op: Publish(DrainEntry) }, answer: Ok(2) }))))
      .expect(not(drain_open(dstate(env), 0)))
      .then(as_node(W(0), custom(Announce({ k: 0, ack: 2, kind: DrainEntry }))))
      .then(as_node(W(0), custom(Complete({ k: 0, kind: Drained }))))
      .then(read_windows)
      .expect(view(dstate(env), 0).drain == DrainReported and state_of(1) == Completed)
      .then(stop_drained(0))
      .expect(ghost.drained_ok == 1)

  /// After a fault the settle gives each request its class: a completion its
  /// result, a taken entry unknown, an entry never taken moved.
  run settleTest =
    init
      .then(fault(1))
      .then(as_node(D, forget(D, SettleCmd({ k: 1, g: 1 }))))
      .then(submitted(1, 1))
      .then(submitted(2, 2))
      .then(took(0, 1, 1))
      .then(did(0, 1))
      .then(took(0, 2, 2))
      .then(submit(3))
      .then(as_node(D, device(0, 1, Publish(Work(3)))))
      .then(as_node(D, forget(D, published(0, 1, 3, 3))))
      .then(fault(0))
      .then(as_node(D, forget(D, SettleCmd({ k: 0, g: 1 }))))
      .expect(and {
        state_of(1) == Completed,
        state_of(2) == Unknown,
        state_of(3) == Moved,
        safety,
      })

  /// A refused publish whose reply was lost did not land: the probe's head
  /// is the old one, so the request stays queued and is published again.
  run probeNotLandedTest =
    init
      .then(fault(1))
      .then(as_node(D, forget(D, SettleCmd({ k: 1, g: 1 }))))
      .then(submitted(1, 1))
      .then(lose_wake(0))
      .then(submitted(2, 2))
      .then(lose_wake(0))
      .then(submit(3))
      .then(as_node(D, device(0, 1, Publish(Work(3)))))
      .then(garble({ call: { k: 0, g: 1, op: Publish(Work(3)) }, answer: Full(0) }))
      .then(as_node(D, device(0, 1, Hint)))
      .then(as_node(D, forget(D, Reply({ call: { k: 0, g: 1, op: Hint }, answer: Ok(2) }))))
      .expect(and {
        state_of(3) == Queued,
        view(dstate(env), 0).head == 2,
        view(dstate(env), 0).out == PubOut(Work(3)),
      })

  /// A publish whose reply was lost is pinned by a probe's head.
  run lostPublishTest =
    init
      .then(submit(1))
      .then(as_node(D, device(0, 1, Publish(Work(1)))))
      .then(garble({ call: { k: 0, g: 1, op: Publish(Work(1)) }, answer: Ok(1) }))
      .then(as_node(D, device(0, 1, Hint)))
      .expect(view(dstate(env), 0).out == ProbeOut(Work(1)))
      .then(as_node(D, forget(D, Reply({ call: { k: 0, g: 1, op: Hint }, answer: Ok(1) }))))
      .expect(state_of(1) == Published(1) and view(dstate(env), 0).head == 1)
}
