/**
 * Runs over the harness image (root_image) along the paths each law is
 * about. `quint test` runs every `run`
 * whose name ends in `Test`.
 */
module root_test {
  import root_image.* from "./root_image"
  import root(
    DRIVERS = IMAGE_DRIVERS,
    BEAM = IMAGE_BEAM,
    SLOTS = IMAGE_SLOTS,
    CHILD_IDS = IMAGE_CHILD_IDS,
    DRIVER_BUDGET = IMAGE_DRIVER_BUDGET,
    BEAM_BUDGET = IMAGE_BEAM_BUDGET,
    HARD_MAX = IMAGE_HARD_MAX,
    TOKENS = IMAGE_TOKENS,
    REFILL_TICKS = IMAGE_REFILL_TICKS,
    SLOT_FAULTS = IMAGE_SLOT_FAULTS,
    LEAK_TICKS = IMAGE_LEAK_TICKS,
    ABI = IMAGE_ABI,
    CNTFRQ = IMAGE_CNTFRQ,
    GENERATION = IMAGE_GENERATION,
    BUDGET_CHOICES = IMAGE_BUDGET_CHOICES,
    TICK_CHOICES = IMAGE_TICK_CHOICES,
  ).* from "./root"

  /// The image's premises. `assume` would not check them.
  run constantsTest = all {
    HARD_MAX >= DRIVER_BUDGET,
    HARD_MAX >= BEAM_BUDGET,
    TOKENS > 0,
    SLOT_FAULTS > 0,
    SLOTS.intersect(RESTARTABLE) == Set(),
    PRESENT.subseteq(CHILD_IDS),
    CHILD_IDS.exists(c => not(PRESENT.contains(c))),
  }

  /// Boot is safe and names the image a replay builds Root from.
  run safeAtBootTest =
    init.expect(safety and last == Boot(IMAGE) and IMAGE.slots == IMAGE_SLOTS)

  def fresh(op: int, c: int): CmdIn = freshCommand(root, op, c)

  /// A driver resumes while its lifetime is below the budget, then gives up,
  /// then is ignored.
  run driverBudgetTest =
    init
      .then(DRIVER_BUDGET.reps(_ => fault(0)))
      .expect(rec(root, 0).lifetime == DRIVER_BUDGET and rec(root, 0).state == Live)
      .then(fault(0))
      .expect(last == Fault({ child: 0, decision: GiveupBudget, record: rec(root, 0), spec: Absent, seq: root.seq }))
      .expect(rec(root, 0).state == Gone)
      .then(fault(0))
      .expect(decided(IgnoreGone) and rec(root, 0) == rec(prev, 0))

  /// The BEAM's resume is a new incarnation, which HELLO reports.
  run beamIncarnationTest =
    init
      .then(fault(BEAM))
      .expect(root.incarnation == 2)
      .then(send(fresh(OP_HELLO, BEAM)))
      .expect(answered(Ok))

  /// A fresh restart is done once, and its verbatim retry gets the stored reply.
  run fenceTest =
    init
      .then(send(fresh(OP_RESTART, 1)))
      .expect(wRestartResumed and rec(root, 1).lifetime == 1)
      .then(retry)
      .expect(answered(AlreadyDone) and rec(root, 1).lifetime == 1 and root.seq == prev.seq)

  /// A restart naming an older seq is stale and changes nothing.
  run staleTest =
    init
      .then(fault(2))
      .then(send(perturbedCommand(root, OP_RESTART, WORDS, 2, GENERATION, -2, 0)))
      .expect(answered(Stale) and root.records == prev.records)

  /// A commanded restart past the budget gives up, and its reply carries
  /// the reason as { giveup, budget_exhausted, lifetime, seq }.
  run restartGiveupReplyTest =
    init
      .then(commit(1, 0, 0))
      .then(send(fresh(OP_RESTART, 3)))
      .expect(decided(Resume))
      .then(tick(1000))
      .then(send(fresh(OP_RESTART, 3)))
      .expect(match last {
        | Command(c) => c.reply.values == List(KIND_GIVEUP, REASON_BUDGET, 1, root.seq)
        | _ => false
      })

  /// With no spec committed, commanded restarts spend the compiled budget
  /// and the next one gives up.
  run compiledRestartGiveupTest =
    init
      .then(DRIVER_BUDGET.reps(_ => send(fresh(OP_RESTART, 2))))
      .expect(rec(root, 2).lifetime == DRIVER_BUDGET and rec(root, 2).state == Live)
      .then(tick(INTERVAL))
      .then(send(fresh(OP_RESTART, 2)))
      .expect(decided(GiveupBudget) and rec(root, 2).state == Gone)

  /// Four tokens, then rate limited until the clock refills one.
  run rateLimitTest =
    init
      .then(TOKENS.reps(_ => send(fresh(OP_SYNC, 0))))
      .then(send(fresh(OP_SYNC, 0)))
      .expect(answered(RateLimited) and root.bucket.tokens == 0)
      .then(tick(INTERVAL))
      .then(send(fresh(OP_SYNC, 0)))
      .expect(answered(Ok))

  /// Three faults inside the window quarantine the slot. START is then
  /// refused, and only a fenced RECLAIM returns it to stopped.
  run quarantineReclaimTest =
    init
      .then(send(fresh(OP_START, 6)))
      .then(fault(6))
      .expect(decided(Hold) and rec(root, 6).state == Stopped)
      .then(tick(400))
      .then(send(fresh(OP_START, 6)))
      .then(fault(6))
      .then(tick(400))
      .then(send(fresh(OP_START, 6)))
      .then(fault(6))
      .expect(decided(Quarantine) and rec(root, 6).window == SLOT_FAULTS)
      .then(tick(400))
      .then(send(fresh(OP_START, 6)))
      .expect(answered(Refused))
      .then(send(fresh(OP_RECLAIM, 6)))
      .expect(wReclaimed and rec(root, 6).state == Stopped and rec(root, 6).window == 0)
      .expect(rec(root, 6).lifetime == 3 and rec(root, 6).slot_generation == 3)

  /// A RECLAIM naming another generation is stale and moves nothing.
  run reclaimAtAnotherGenerationTest =
    init
      .then(send(fresh(OP_START, 6)))
      .then(fault(6))
      .then(send(fresh(OP_START, 6)))
      .then(fault(6))
      .then(send(fresh(OP_START, 6)))
      .then(fault(6))
      .expect(decided(Quarantine))
      .then(tick(400))
      .then(send(perturbedCommand(root, OP_RECLAIM, WORDS, 6, GENERATION, 0, -1)))
      .expect(answered(Stale) and rec(root, 6).state == Quarantined)
      .then(send(perturbedCommand(root, OP_RECLAIM, WORDS, 6, GENERATION, 0, 1)))
      .expect(answered(Stale) and rec(root, 6).window == SLOT_FAULTS)

  /// The window leaks one charge per LEAK_TICKS, so spaced faults only hold.
  run leakTest =
    init
      .then(send(fresh(OP_START, 7)))
      .then(fault(7))
      .then(tick(LEAK_TICKS))
      .then(send(fresh(OP_START, 7)))
      .then(fault(7))
      .expect(decided(Hold) and rec(root, 7).window == 1)

  /// A STOP naming the running generation stops that incarnation.
  run stopTest =
    init
      .then(send(fresh(OP_START, 7)))
      .then(send(fresh(OP_STOP, 7)))
      .expect(wStopped and rec(root, 7).state == Stopped and rec(root, 7).slot_generation == 1)

  /// A HELLO naming another ABI is answered with Root's own.
  run badVersionTest =
    init
      .then(send({ op: OP_HELLO, count: WORDS, args: List(ABI + 1, 0, 0, 0) }))
      .expect(answered(BadVersion) and root.records == prev.records)

  /// A START naming the slot's own generation is stale, so one generation
  /// never names two incarnations.
  run startSameGenerationTest =
    init
      .then(send(fresh(OP_START, 6)))
      .then(fault(6))
      .then(send(perturbedCommand(root, OP_START, WORDS, 6, GENERATION, 0, -1)))
      .expect(answered(Stale) and rec(root, 6).state == Stopped and rec(root, 6).slot_generation == 1)

  /// A STOP naming an older generation must not stop the newer one.
  run lateStopTest =
    init
      .then(send(fresh(OP_START, 6)))
      .then(send(perturbedCommand(root, OP_STOP, WORDS, 6, GENERATION, 0, -1)))
      .expect(answered(Stale) and rec(root, 6).state == Live)
}
