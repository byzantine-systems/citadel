/**
 * Root's restart policy, command fence and pool slots, with beam_server as
 * Root's one client over a synchronous PPC. `last` holds each step's input
 * and Root's answer, so its ITF traces are what the C, Erlang and Python
 * models replay.
 *
 * | Spec           | C                                     | Erlang                          |
 * |----------------|---------------------------------------|---------------------------------|
 * | decideRestart  | root_restart_decide                   | chryso_root_policy:step/3       |
 * | specBudget     | root_spec_budget                      | chryso_root_spec:budget/4       |
 * | planSlot       | plan_slot, slot_leaked                | chryso_root_policy:slot_step/4  |
 * | reclaimed      | root_slot_reclaim                     | chryso_root_policy:reclaim/1    |
 * | refill         | refill_step                           | chryso_root_bucket:take/3       |
 * | decideCommand  | root_command_decide                   | chryso_root_command:decide/6    |
 * | applyCommand   | protected() in Root's main.c          | chryso_root:command/6           |
 * | decideChild    | root_restart_child in Root's main.c   | chryso_root:fault/4             |
 *
 * tests/host/root/root_sut.c restates applyCommand and decideChild over the C
 * units, and suite_root_quint replays the traces through it. The testbed's
 * faults.RootModel replays the driver steps under the compiled budget
 * (tools/testbed/tests/test_quint_replay.py).
 *
 * Spec banks arrive whole as `commit`, so tearing and bank conflicts stay
 * with the C and Erlang laws, as do the page bytes, the seqlock, the timed
 * test budget, a failing clock and an unmapped page.
 *
 * Each law is named here once. The Erlang column is the property that
 * holds the same law on `chryso_core`, and the C suites replay the traces.
 *
 * | Law                       | Planted defect that it kills               | Erlang law                                     |
 * |---------------------------|--------------------------------------------|------------------------------------------------|
 * | budgetRespected           | `>` for `>=` in decideRestart              | prop_root_policy exactly_budget_restarts       |
 * | lifetimeCapped            | specBudget without the HARD_MAX cap        | prop_root lifetime_within_hard_max             |
 * | goneAbsorbing             | ignoring a gone child makes it live        | prop_root_policy absorption                    |
 * | driversNeverHeld          | every child planned as a slot              | prop_root_quint (replay)                       |
 * | refusalHasNoEffect        | a stale restart still restarts             | prop_root_command stale_has_no_effect          |
 * | alreadyDoneHasNoEffect    | a fence repeat restarts again              | prop_root_command fenced_idempotence           |
 * | startStrictlyNewer        | START accepts an equal generation          | prop_root_command one_generation_one_start     |
 * | slotGenerationMonotone    | STOP resets the slot generation            | prop_root_quint (replay)                       |
 * | quarantineIffWindowFull   | quarantine one fault early                 | prop_root_slot_window                          |
 * | talliesCountCommands      | a frame rejection is not tallied           | prop_root_command tallies_add_up               |
 * | tokensBounded             | refill does not cap at capacity            | prop_root_bucket bounded                       |
 * | seqEvenAndMonotone        | a slot command publishes one below its seq | prop_root_quint (replay)                       |
 * | slotFaultHolds            | a slot planned as a driver                 | prop_root_slot_window                          |
 * | holdChargesLifetime       | a hold that charges nothing                | prop_root_slot_window                          |
 * | stopNamesTheGeneration    | STOP at any generation                     | prop_root_command stop_names_the_incarnation   |
 * | reclaimNamesTheQuarantine | RECLAIM at any generation                  | prop_root_command reclaim_names_the_quarantine |
 */
module root {
  // ---------------------------------------------------------------------
  // The image Root runs in.

  /// Children RESTART_CHILD may address.
  const DRIVERS: Set[int]
  /// beam_server's child id.
  const BEAM: int
  /// Pool slots, which Root holds and never restarts.
  const SLOTS: Set[int]
  /// Every id a command may name, present or not.
  const CHILD_IDS: Set[int]
  const DRIVER_BUDGET: int
  const BEAM_BUDGET: int
  const HARD_MAX: int
  /// The command bucket's capacity and the ticks a full refill takes.
  const TOKENS: int
  const REFILL_TICKS: int
  /// Faults that quarantine a slot, and the ticks per leaked charge.
  const SLOT_FAULTS: int
  const LEAK_TICKS: int
  const ABI: int
  const CNTFRQ: int
  const GENERATION: int
  /// Budgets a committed spec may name. 0 means compiled, above HARD_MAX is capped.
  const BUDGET_CHOICES: Set[int]
  /// Clock advances a tick may take.
  const TICK_CHOICES: Set[int]

  pure val PRESENT: Set[int] = DRIVERS.union(Set(BEAM)).union(SLOTS)
  pure val RESTARTABLE: Set[int] = DRIVERS.union(Set(BEAM))
  /// Rounded up, so tokens never arrive faster than the configured rate.
  pure val INTERVAL: int = (REFILL_TICKS + TOKENS - 1) / TOKENS
  pure val BOOT_NOW: int = 1000
  pure val BOOT_SEQ: int = 2

  // Opcodes (PpOpcode in interfaces/orchestrator_abi.zig).
  pure val OP_HELLO: int = 1
  pure val OP_RESTART: int = 2
  pure val OP_START: int = 3
  pure val OP_STOP: int = 4
  pure val OP_RESUME: int = 5
  pure val OP_RECLAIM: int = 6
  pure val OP_SYNC: int = 7
  pure val OPCODES: Set[int] = 1.to(7)
  pure val WORDS: int = 4

  // RootEventKind and RootGiveupReason, as a restart reply carries them.
  pure val KIND_RESTART: int = 3
  pure val KIND_GIVEUP: int = 5
  pure val REASON_BUDGET: int = 1
  pure val REASON_NO_ENTRY: int = 4

  // ---------------------------------------------------------------------
  // Types.

  type ChildState = Live | Gone | Stopped | Quarantined

  /// root_child_record. `since` and `charged` are last_charge_ticks and
  /// last_charge_valid, and `slot_generation` only ever grows.
  type ChildRecord = {
    state: ChildState,
    lifetime: int,
    window: int,
    since: int,
    charged: bool,
    slot_generation: int,
  }

  type Decision =
    | Resume
    | GiveupBudget
    | GiveupNoEntry
    | IgnoreGone
    | Hold
    | Quarantine

  type Result =
    | Ok
    | Refused
    | RateLimited
    | BadArg
    | BadVersion
    | AlreadyDone
    | Stale

  type SpecOutcome = Absent | Applied | Unchanged

  /// An applied policy. Generation 0 is the compiled-in one.
  type Policy = { generation: int, budgets: int -> int }

  type Bucket = { tokens: int, last: int }

  type Fence = { completed: bool, op: int, args: List[int], values: List[int] }

  type Tallies = { accepted: int, rate_limited: int, rejected: int }

  type RootState = {
    records: int -> ChildRecord,
    retained: Policy,
    page: Policy,
    bucket: Bucket,
    fence: Fence,
    tallies: Tallies,
    seq: int,
    incarnation: int,
    now: int,
  }

  type CmdIn = { op: int, count: int, args: List[int] }

  type Decided = { child: int, decision: Decision, record: ChildRecord, spec: SpecOutcome, seq: int }

  /// `framed` is false for a frame rejection, which carries no token count.
  type Reply = { result: Result, values: List[int], tokens: int, framed: bool }

  type CmdAction =
    | NoAct
    | RestartAct(int)
    | StartAct(int)
    | StopAct(int)
    | ReclaimAct(int)

  type Verdict = {
    result: Result,
    values: List[int],
    effect: CmdAction,
    bucket: Bucket,
    tallies: Tallies,
  }

  /// The constants a replay builds Root from, since ITF carries no `const`.
  type Image = {
    drivers: Set[int],
    beam: int,
    slots: Set[int],
    driver_budget: int,
    beam_budget: int,
    hard_max: int,
    tokens: int,
    refill_ticks: int,
    slot_faults: int,
    leak_ticks: int,
    abi: int,
    cntfrq: int,
    generation: int,
    boot_now: int,
    boot_seq: int,
  }

  /// One step, what went in and what Root answered.
  type Event =
    | Boot(Image)
    | Tick(int)
    | Commit(Policy)
    | Fault(Decided)
    | Command({ cmd: CmdIn, reply: Reply, decided: List[Decided] })

  // ---------------------------------------------------------------------
  // Restart policy.

  pure def isSlot(c: int): bool = SLOTS.contains(c)

  pure def compiled(c: int): int = if (c == BEAM) BEAM_BUDGET else DRIVER_BUDGET

  pure def minInt(a: int, b: int): int = if (a < b) a else b

  /// The lifetime ceiling is compiled for no spec or a spec entry of 0, else
  /// the spec's capped at HARD_MAX. A spec may raise a budget.
  pure def specBudget(p: Policy, c: int): int =
    if (p.generation == 0) compiled(c)
    else if (p.budgets.get(c) == 0) compiled(c)
    else minInt(p.budgets.get(c), HARD_MAX)

  /// Gone, then the budget, then the entry.
  pure def decideRestart(r: ChildRecord, budget: int, entry: bool): Decision =
    if (r.state == Gone) IgnoreGone
    else if (r.lifetime >= budget) GiveupBudget
    else if (not(entry)) GiveupNoEntry
    else Resume

  /// A resume charges a driver or the BEAM, and a give-up stops it for good.
  pure def planDriver(r: ChildRecord, budget: int): (Decision, ChildRecord) =
    val a = decideRestart(r, budget, true)
    if (a == Resume) (a, { ...r, lifetime: r.lifetime + 1 })
    else if (a == IgnoreGone) (a, r)
    else (a, { ...r, state: Gone })

  /// The slot window after leaking what the clock allows. A record the
  /// window could not have produced reads as full.
  pure def leaked(r: ChildRecord, now: int): ChildRecord =
    if (r.window > SLOT_FAULTS or r.charged != (r.window != 0))
      { ...r, window: SLOT_FAULTS, charged: true, since: now }
    else if (not(r.charged) or LEAK_TICKS == 0 or now < r.since) r
    else
      val n = (now - r.since) / LEAK_TICKS
      if (n >= r.window) { ...r, window: 0, charged: false, since: 0 }
      else if (n != 0) { ...r, window: r.window - n, since: r.since + n * LEAK_TICKS }
      else r

  /// The state a slot's give-up or charge leaves it in.
  pure def slotNext(s: ChildState, a: Decision): ChildState =
    if (s == Gone) Gone
    else if (a == GiveupBudget or a == GiveupNoEntry) Gone
    else if (a == Hold) (if (s == Quarantined) Quarantined else Stopped)
    else if (a == Quarantine) Quarantined
    else s

  /// A slot's fault decides as a driver's, then charges and holds the slot
  /// stopped, or quarantines it when the window fills.
  pure def planSlot(r: ChildRecord, ceiling: int, now: int): (Decision, ChildRecord) =
    val a = decideRestart(r, ceiling, true)
    if (a != Resume) (a, { ...r, state: slotNext(r.state, a) })
    else
      val l = leaked(r, now)
      val c = { ...l, lifetime: l.lifetime + 1 }
      val stamped = if (c.window == 0) { ...c, since: now, charged: true } else c
      val counted =
        if (stamped.window < SLOT_FAULTS) { ...stamped, window: stamped.window + 1 } else stamped
      val held = if (counted.window >= SLOT_FAULTS) Quarantine else Hold
      (held, { ...counted, state: slotNext(r.state, held) })

  /// RECLAIM_SLOT returns a quarantined slot to stopped with an empty window.
  pure def reclaimed(r: ChildRecord): ChildRecord =
    if (r.state != Quarantined) r
    else { ...r, state: Stopped, window: 0, charged: false, since: 0 }

  /// The refresh before every decision. An applied policy arrives whole.
  pure def refresh(page: Policy, retained: Policy): (SpecOutcome, Policy) =
    if (page.generation == 0) (Absent, retained)
    else if (page.generation > retained.generation) (Applied, page)
    else (Unchanged, retained)

  /// One decision as Root's main.c makes it, refresh, plan, commit and publish.
  pure def decideChild(s: RootState, c: int): (Decided, RootState) =
    val fresh = refresh(s.page, s.retained)
    val budget = specBudget(fresh._2, c)
    val r = s.records.get(c)
    val plan = if (isSlot(c)) planSlot(r, budget, s.now) else planDriver(r, budget)
    val seq = s.seq + 2
    val inc = if (c == BEAM and plan._1 == Resume) s.incarnation + 1 else s.incarnation
    (
      { child: c, decision: plan._1, record: plan._2, spec: fresh._1, seq: seq },
      { ...s, records: s.records.set(c, plan._2), retained: fresh._2, seq: seq, incarnation: inc },
    )

  // ---------------------------------------------------------------------
  // Commands.

  pure val ZEROS: List[int] = List(0, 0, 0, 0)

  pure def word(l: List[int], i: int): int = l[i]

  /// Words a well-formed request leaves zero, one bit per word.
  pure def unusedMask(op: int): int =
    if (op == OP_HELLO) 14 else if (op == OP_SYNC) 15 else 0

  pure def malformed(op: int, args: List[int]): bool =
    0.to(WORDS - 1).exists(i => (unusedMask(op) / pow2(i)) % 2 == 1 and word(args, i) != 0)

  pure def pow2(i: int): int = if (i == 0) 1 else if (i == 1) 2 else if (i == 2) 4 else 8

  pure def refill(b: Bucket, now: int): Bucket =
    if (now < b.last) b
    else
      val due = (now - b.last) / INTERVAL
      val room = TOKENS - b.tokens
      if (due == 0) b
      else if (due >= room) { tokens: TOKENS, last: now }
      else { tokens: b.tokens + due, last: b.last + due * INTERVAL }

  pure def tally(t: Tallies, r: Result): Tallies =
    if (r == Ok or r == AlreadyDone) { ...t, accepted: t.accepted + 1 }
    else if (r == RateLimited) { ...t, rate_limited: t.rate_limited + 1 }
    else { ...t, rejected: t.rejected + 1 }

  pure def repeats(f: Fence, op: int, args: List[int]): bool =
    f.completed and f.op == op and f.args == args

  pure def verdict(r: Result, values: List[int], a: CmdAction): (Result, List[int], CmdAction) =
    (r, values, a)

  /// RESTART_CHILD checks the retry, the child and liveness, then the fence.
  pure def decideRestartCmd(s: RootState, args: List[int]): (Result, List[int], CmdAction) =
    val c = word(args, 0)
    if (repeats(s.fence, OP_RESTART, args)) verdict(AlreadyDone, s.fence.values, NoAct)
    else if (not(PRESENT.contains(c))) verdict(BadArg, ZEROS, NoAct)
    else if (not(DRIVERS.contains(c)) or s.records.get(c).state == Gone) verdict(Refused, ZEROS, NoAct)
    else if (word(args, 1) != GENERATION or word(args, 2) != s.seq or word(args, 3) != s.records.get(c).lifetime)
      verdict(Stale, List(GENERATION, s.seq, s.records.get(c).lifetime, 0), NoAct)
    else verdict(Ok, ZEROS, RestartAct(c))

  /// The checks START, STOP and RECLAIM share, then each one's own.
  pure def decideSlotCmd(s: RootState, op: int, args: List[int]): (Result, List[int], CmdAction) =
    val c = word(args, 0)
    if (repeats(s.fence, op, args)) verdict(AlreadyDone, s.fence.values, NoAct)
    else if (not(SLOTS.contains(c))) verdict(BadArg, ZEROS, NoAct)
    else
      val r = s.records.get(c)
      val stale = verdict(Stale, List(GENERATION, s.seq, r.slot_generation, 0), NoAct)
      if (r.state == Gone) verdict(Refused, ZEROS, NoAct)
      else if (word(args, 1) != GENERATION or word(args, 2) != s.seq) stale
      else if (op == OP_START)
        if (r.state != Stopped) verdict(Refused, ZEROS, NoAct)
        else if (word(args, 3) <= r.slot_generation) stale
        else verdict(Ok, ZEROS, StartAct(c))
      else if (op == OP_STOP)
        if (r.state != Live) verdict(Refused, ZEROS, NoAct)
        else if (word(args, 3) != r.slot_generation) stale
        else verdict(Ok, ZEROS, StopAct(c))
      else
        if (r.state != Quarantined) verdict(Refused, ZEROS, NoAct)
        else if (word(args, 3) != r.slot_generation) stale
        else verdict(Ok, ZEROS, ReclaimAct(c))

  /// A framed command checks its unused words, takes a token, then
  /// dispatches on its opcode's class.
  pure def decideCommand(s: RootState, op: int, args: List[int]): Verdict =
    if (malformed(op, args))
      { result: BadArg, values: ZEROS, effect: NoAct, bucket: s.bucket, tallies: tally(s.tallies, BadArg) }
    else
      val b = refill(s.bucket, s.now)
      if (b.tokens == 0)
        { result: RateLimited, values: ZEROS, effect: NoAct, bucket: b, tallies: tally(s.tallies, RateLimited) }
      else
        val spent = { ...b, tokens: b.tokens - 1 }
        if (op == OP_SYNC)
          // Counted first so the reply includes this SYNC.
          val t = tally(s.tallies, Ok)
          { result: Ok, values: List(s.seq, t.accepted, t.rate_limited, t.rejected), effect: NoAct, bucket: spent, tallies: t }
        else
          val v =
            if (op == OP_HELLO)
              verdict(if (word(args, 0) == ABI) Ok else BadVersion, List(ABI, GENERATION, s.incarnation, CNTFRQ), NoAct)
            else if (op == OP_RESTART) decideRestartCmd(s, args)
            else if (op == OP_START or op == OP_STOP or op == OP_RECLAIM) decideSlotCmd(s, op, args)
            else verdict(Refused, ZEROS, NoAct)
          { result: v._1, values: v._2, effect: v._3, bucket: spent, tallies: tally(s.tallies, v._1) }

  pure def restartKind(a: Decision): int = if (a == Resume) KIND_RESTART else KIND_GIVEUP

  pure def giveupReason(a: Decision): int =
    if (a == GiveupBudget) REASON_BUDGET else if (a == GiveupNoEntry) REASON_NO_ENTRY else 0

  pure def complete(s: RootState, op: int, args: List[int], values: List[int]): RootState =
    { ...s, fence: { completed: true, op: op, args: args, values: values } }

  /// A slot command publishes once and replies { generation, seq, lifetime, 0 }.
  pure def slotEffect(s: RootState, c: int, r: ChildRecord, op: int, args: List[int]): (Reply, RootState) =
    val seq = s.seq + 2
    val values = List(r.slot_generation, seq, r.lifetime, 0)
    val s1 = { ...s, records: s.records.set(c, r), seq: seq }
    ({ result: Ok, values: values, tokens: s.bucket.tokens, framed: true }, complete(s1, op, args, values))

  /// Root's protected() frames and decides, then performs an accepted command.
  pure def applyCommand(s: RootState, cmd: CmdIn): (Reply, List[Decided], RootState) =
    if (cmd.count != WORDS or not(OPCODES.contains(cmd.op)))
      val t = { ...s.tallies, rejected: s.tallies.rejected + 1 }
      ({ result: BadArg, values: ZEROS, tokens: 0, framed: false }, List(), { ...s, tallies: t })
    else
      val v = decideCommand(s, cmd.op, cmd.args)
      val s1 = { ...s, bucket: v.bucket, tallies: v.tallies }
      val plain = { result: v.result, values: v.values, tokens: v.bucket.tokens, framed: true }
      match v.effect {
        | NoAct => (plain, List(), s1)
        | RestartAct(c) =>
          val d = decideChild(s1, c)
          val values = List(restartKind(d._1.decision), giveupReason(d._1.decision), d._1.record.lifetime, d._1.seq)
          ({ ...plain, values: values }, List(d._1), complete(d._2, cmd.op, cmd.args, values))
        | StartAct(c) =>
          val r = { ...s1.records.get(c), state: Live, slot_generation: word(cmd.args, 3) }
          val e = slotEffect(s1, c, r, cmd.op, cmd.args)
          (e._1, List(), e._2)
        | StopAct(c) =>
          val e = slotEffect(s1, c, { ...s1.records.get(c), state: Stopped }, cmd.op, cmd.args)
          (e._1, List(), e._2)
        | ReclaimAct(c) =>
          val e = slotEffect(s1, c, reclaimed(s1.records.get(c)), cmd.op, cmd.args)
          (e._1, List(), e._2)
      }

  // ---------------------------------------------------------------------
  // State machine.

  pure def initRecord(c: int): ChildRecord =
    { state: if (isSlot(c)) Stopped else Live, lifetime: 0, window: 0, since: 0, charged: false, slot_generation: 0 }

  pure val NO_POLICY: Policy = { generation: 0, budgets: PRESENT.mapBy(_ => 0) }

  pure val BOOT: RootState = {
    records: PRESENT.mapBy(c => initRecord(c)),
    retained: NO_POLICY,
    page: NO_POLICY,
    bucket: { tokens: TOKENS, last: BOOT_NOW },
    fence: { completed: false, op: 0, args: ZEROS, values: ZEROS },
    tallies: { accepted: 0, rate_limited: 0, rejected: 0 },
    seq: BOOT_SEQ,
    incarnation: 1,
    now: BOOT_NOW,
  }

  pure val IMAGE: Image = {
    drivers: DRIVERS,
    beam: BEAM,
    slots: SLOTS,
    driver_budget: DRIVER_BUDGET,
    beam_budget: BEAM_BUDGET,
    hard_max: HARD_MAX,
    tokens: TOKENS,
    refill_ticks: REFILL_TICKS,
    slot_faults: SLOT_FAULTS,
    leak_ticks: LEAK_TICKS,
    abi: ABI,
    cntfrq: CNTFRQ,
    generation: GENERATION,
    boot_now: BOOT_NOW,
    boot_seq: BOOT_SEQ,
  }

  // ---------------------------------------------------------------------
  // The client, whose commands come from what it last read.

  /// The fourth word of a fresh command is the lifetime it saw, or the
  /// generation a slot command means.
  pure def freshWord(s: RootState, op: int, c: int): int =
    val r = s.records.get(c)
    if (op == OP_RESTART) r.lifetime
    else if (op == OP_START) r.slot_generation + 1
    else r.slot_generation

  /// A command with the words a fresh read gives.
  pure def freshCommand(s: RootState, op: int, c: int): CmdIn =
    val args =
      if (op == OP_HELLO) List(ABI, 0, 0, 0)
      else if (op == OP_SYNC) ZEROS
      else List(c, GENERATION, s.seq, freshWord(s, op, c))
    { op: op, count: WORDS, args: args }

  /// A command off by a little, with a stale seq, a foreign generation,
  /// a fourth word off by one or a short frame.
  pure def perturbedCommand(s: RootState, op: int, count: int, c: int, g: int, ds: int, dw: int): CmdIn =
    val base = if (PRESENT.contains(c)) freshWord(s, op, c) else 0
    val w3 = if (base + dw < 0) 0 else base + dw
    val seq = if (s.seq + ds < 0) 0 else s.seq + ds
    { op: op, count: count, args: List(c, g, seq, w3) }

  /// The next generation of the BEAM's spec, one budget per class.
  pure def policyFor(s: RootState, driver: int, beam: int, slot: int): Policy = {
    generation: s.page.generation + 1,
    budgets: PRESENT.mapBy(c => if (c == BEAM) beam else if (isSlot(c)) slot else driver),
  }

  /// A stopped or quarantined slot is suspended and cannot fault.
  pure def canFault(s: RootState, c: int): bool = not(isSlot(c)) or s.records.get(c).state == Live

  pure val FRESH_OPS: Set[int] = Set(OP_HELLO, OP_RESTART, OP_SYNC)
  pure val SLOT_OPS: Set[int] = Set(OP_START, OP_STOP, OP_RECLAIM)

  // ---------------------------------------------------------------------
  // State.

  var root: RootState
  /// Ghost copy of `root` before the last step, for the one-step laws.
  var prev: RootState
  /// The last step's input and Root's output.
  var last: Event
  /// The client's last command, which a verbatim retry repeats.
  var sent: CmdIn

  // ---------------------------------------------------------------------
  // Laws.

  pure def rec(s: RootState, c: int): ChildRecord = s.records.get(c)

  /// Every resume, from a fault or a command, was within the budget the
  /// refreshed policy gave.
  val budgetRespected: bool =
    val ds = match last {
      | Fault(d) => List(d)
      | Command(c) => c.decided
      | _ => List()
    }
    ds.foldl(true, (ok, d) =>
      ok and (d.decision != Resume or rec(prev, d.child).lifetime < specBudget(root.retained, d.child)))

  /// No child is ever charged past the spec's hard maximum.
  val lifetimeCapped: bool = PRESENT.forall(c => rec(root, c).lifetime <= HARD_MAX)

  /// A gone child stays gone, with its record unchanged.
  val goneAbsorbing: bool =
    PRESENT.forall(c => rec(prev, c).state == Gone implies rec(root, c) == rec(prev, c))

  /// Drivers and the BEAM are live or gone, never held or quarantined.
  val driversNeverHeld: bool =
    RESTARTABLE.forall(c => rec(root, c).state == Live or rec(root, c).state == Gone)

  /// A command not answered `ok` moves no record, publishes nothing and
  /// leaves the fence alone.
  val refusalHasNoEffect: bool = match last {
    | Command(c) =>
      c.reply.result != Ok implies all {
        root.records == prev.records,
        root.seq == prev.seq,
        root.fence == prev.fence,
        root.incarnation == prev.incarnation,
      }
    | _ => true
  }

  /// A verbatim retry of the last completed command gets its stored reply
  /// and performs nothing again.
  val alreadyDoneHasNoEffect: bool = match last {
    | Command(c) =>
      c.reply.result == AlreadyDone implies (c.reply.values == prev.fence.values and root.records == prev.records)
    | _ => true
  }

  /// An accepted START runs the slot at a generation newer than its own.
  val startStrictlyNewer: bool = match last {
    | Command(c) =>
      (c.cmd.op == OP_START and c.reply.result == Ok) implies
        rec(root, word(c.cmd.args, 0)).slot_generation > rec(prev, word(c.cmd.args, 0)).slot_generation
    | _ => true
  }

  val slotGenerationMonotone: bool =
    SLOTS.forall(c => rec(root, c).slot_generation >= rec(prev, c).slot_generation)

  /// A slot is quarantined exactly when its window is full.
  val quarantineIffWindowFull: bool =
    SLOTS.forall(c => rec(root, c).state != Gone implies
      ((rec(root, c).state == Quarantined) iff (rec(root, c).window >= SLOT_FAULTS)))

  /// Every command is tallied once, in exactly one class.
  val talliesCountCommands: bool =
    val t = root.tallies
    val p = prev.tallies
    val moved = (t.accepted + t.rate_limited + t.rejected) - (p.accepted + p.rate_limited + p.rejected)
    match last {
      | Command(_) => moved == 1
      | _ => moved == 0
    }

  val tokensBounded: bool = root.bucket.tokens >= 0 and root.bucket.tokens <= TOKENS

  val seqEvenAndMonotone: bool = root.seq % 2 == 0 and root.seq >= prev.seq

  /// A slot's fault is never resumed, and leaves it stopped, quarantined
  /// or gone. Only a START runs a slot.
  val slotFaultHolds: bool = match last {
    | Fault(d) => isSlot(d.child) implies (d.decision != Resume and rec(root, d.child).state != Live)
    | _ => true
  }

  /// A hold or a quarantine charges the slot's lifetime once.
  val holdChargesLifetime: bool = match last {
    | Fault(d) =>
      (d.decision == Hold or d.decision == Quarantine) implies
        rec(root, d.child).lifetime == rec(prev, d.child).lifetime + 1
    | _ => true
  }

  /// An accepted STOP names the slot's own generation.
  val stopNamesTheGeneration: bool = match last {
    | Command(c) =>
      (c.cmd.op == OP_STOP and c.reply.result == Ok) implies
        word(c.cmd.args, 3) == rec(prev, word(c.cmd.args, 0)).slot_generation
    | _ => true
  }

  /// An accepted RECLAIM names a quarantined slot's generation and leaves
  /// it stopped, its window empty and its lifetime kept.
  val reclaimNamesTheQuarantine: bool = match last {
    | Command(c) =>
      (c.cmd.op == OP_RECLAIM and c.reply.result == Ok) implies and {
        word(c.cmd.args, 3) == rec(prev, word(c.cmd.args, 0)).slot_generation,
        rec(prev, word(c.cmd.args, 0)).state == Quarantined,
        rec(root, word(c.cmd.args, 0)).state == Stopped,
        rec(root, word(c.cmd.args, 0)).window == 0,
        rec(root, word(c.cmd.args, 0)).lifetime == rec(prev, word(c.cmd.args, 0)).lifetime,
      }
    | _ => true
  }

  val safety: bool = and {
    budgetRespected,
    lifetimeCapped,
    goneAbsorbing,
    driversNeverHeld,
    refusalHasNoEffect,
    alreadyDoneHasNoEffect,
    startStrictlyNewer,
    slotGenerationMonotone,
    quarantineIffWindowFull,
    talliesCountCommands,
    tokensBounded,
    seqEvenAndMonotone,
    slotFaultHolds,
    holdChargesLifetime,
    stopNamesTheGeneration,
    reclaimNamesTheQuarantine,
  }

  // ---------------------------------------------------------------------
  // Witnesses. `quint run --witnesses` must count each in some trace.

  def replied(op: int, r: Result): bool = match last {
    | Command(c) => c.cmd.op == op and c.reply.result == r
    | _ => false
  }

  def answered(r: Result): bool = match last {
    | Command(c) => c.reply.result == r
    | _ => false
  }

  def decided(a: Decision): bool = match last {
    | Fault(d) => d.decision == a
    | Command(c) => c.decided.foldl(false, (seen, d) => seen or d.decision == a)
    | _ => false
  }

  val wFaultResumed: bool = match last {
    | Fault(d) => d.decision == Resume
    | _ => false
  }
  val wGiveup: bool = decided(GiveupBudget)
  val wIgnoreGone: bool = decided(IgnoreGone)
  val wHold: bool = decided(Hold)
  val wQuarantine: bool = decided(Quarantine)
  val wRestartResumed: bool = replied(OP_RESTART, Ok) and decided(Resume)
  /// A commanded restart that gives up, whose reply carries the reason.
  val wRestartGaveUp: bool = replied(OP_RESTART, Ok) and decided(GiveupBudget)
  val wStarted: bool = replied(OP_START, Ok)
  val wStopped: bool = replied(OP_STOP, Ok)
  val wReclaimed: bool = replied(OP_RECLAIM, Ok)
  val wAlreadyDone: bool = answered(AlreadyDone)
  val wStale: bool = answered(Stale)
  val wSlotStale: bool = replied(OP_START, Stale) or replied(OP_STOP, Stale) or replied(OP_RECLAIM, Stale)
  val wRateLimited: bool = answered(RateLimited)
  val wBadArg: bool = answered(BadArg)
  val wBadVersion: bool = answered(BadVersion)
  val wRefused: bool = answered(Refused)
  val wSync: bool = replied(OP_SYNC, Ok)
  val wBeamRestarted: bool = root.incarnation > 1
  val wSpecApplied: bool = match last {
    | Fault(d) => d.spec == Applied
    | _ => false
  }
  /// A slot fault after the window leaked a charge.
  val wLeaked: bool = match last {
    | Fault(d) => isSlot(d.child) and rec(prev, d.child).window > 0 and d.record.window <= rec(prev, d.child).window
    | _ => false
  }
  val wRefilled: bool = root.bucket.tokens > prev.bucket.tokens

  // ---------------------------------------------------------------------
  // Actions, each a guard and a next state from the pure functions.

  /// A child faults, or a debug restart asks for one.
  action fault(c: int): bool = all {
    canFault(root, c),
    val d = decideChild(root, c)
    all {
      root' = d._2,
      prev' = root,
      last' = Fault(d._1),
      sent' = sent,
    },
  }

  /// One PPC, which Root frames, decides, performs and answers.
  action send(cmd: CmdIn): bool =
    val out = applyCommand(root, cmd)
    all {
      root' = out._3,
      prev' = root,
      last' = Command({ cmd: cmd, reply: out._1, decided: out._2 }),
      sent' = cmd,
    }

  /// The client resends its last command verbatim, as after a lost reply.
  action retry: bool = send(sent)

  action tick(d: int): bool = all {
    root' = { ...root, now: root.now + d },
    prev' = root,
    last' = Tick(d),
    sent' = sent,
  }

  /// The BEAM commits a whole policy. Root applies it at its next decision.
  action commit(driver: int, beam: int, slot: int): bool =
    val p = policyFor(root, driver, beam, slot)
    all {
      root' = { ...root, page: p },
      prev' = root,
      last' = Commit(p),
      sent' = sent,
    }

  action init: bool = all {
    root' = BOOT,
    prev' = BOOT,
    last' = Boot(IMAGE),
    sent' = freshCommand(BOOT, OP_HELLO, BEAM),
  }

  /// Each branch is one kind of event. Slot faults and slot commands have
  /// their own branches so a walk reaches a slot's third fault.
  action step: bool = any {
    nondet c = RESTARTABLE.oneOf()
    fault(c),
    nondet k = SLOTS.oneOf()
    fault(k),
    nondet op = FRESH_OPS.oneOf()
    nondet d = DRIVERS.oneOf()
    send(freshCommand(root, op, d)),
    nondet op = SLOT_OPS.oneOf()
    nondet k = SLOTS.oneOf()
    send(freshCommand(root, op, k)),
    // A slot command fresh but for its generation, one off either way.
    nondet op = SLOT_OPS.oneOf()
    nondet k = SLOTS.oneOf()
    nondet dw = Set(-1, 1).oneOf()
    send(perturbedCommand(root, op, WORDS, k, GENERATION, 0, dw)),
    nondet op = 1.to(8).oneOf()
    nondet count = Set(3, 4).oneOf()
    nondet c = CHILD_IDS.oneOf()
    // Zero too, so a HELLO with its unused words zero reaches the version
    // check whatever Root's generation is.
    nondet g = Set(0, GENERATION, GENERATION + 1).oneOf()
    nondet ds = Set(-2, 0, 2).oneOf()
    nondet dw = Set(-1, 0, 1, 2).oneOf()
    send(perturbedCommand(root, op, count, c, g, ds, dw)),
    retry,
    nondet d = TICK_CHOICES.oneOf()
    tick(d),
    nondet bd = BUDGET_CHOICES.oneOf()
    nondet bb = BUDGET_CHOICES.oneOf()
    nondet bs = BUDGET_CHOICES.oneOf()
    commit(bd, bb, bs),
  }
}
