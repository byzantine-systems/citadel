/**
 * The orchestrator's pool request path as a Choreo machine.
 *
 * Processes are the dispatcher (the BEAM's chryso_dispatch and its pool port)
 * and one worker per slot. The pool device is shared pages, a Choreo
 * extension, and each device call is a custom effect decided in the order of
 * runtime_pool_device.c. Wake-ups and port replies are messages the
 * environment may lose. The fleet and Root are environment actions only, a
 * fault, a restart at a new generation, a release and a stop after a drain.
 * The dispatcher's incarnation may end once (crash_d): its ledger is lost,
 * the pages are not, and the fleet routes the next one.
 *
 * | Spec              | C                                  | Erlang                                    |
 * |-------------------|------------------------------------|-------------------------------------------|
 * | decide            | runtime_pool_publish, _ack, _hint  | chryso_fake_pool                          |
 * | worker            | exec_pump                          | none                                      |
 * | as_d, plan_slot   | none                               | chryso_dispatch_core:step/2 (absorb, plan)|
 * | read_window       | none                               | chryso_dispatch_core window, complete     |
 * | settle            | none                               | finish_settle, chryso_request:withdraw/2  |
 * | fence             | none                               | chryso_dispatch_core move, fence_slot     |
 * | drain_open        | none                               | chryso_drain:gate/1                       |
 * | route, oldest     | none                               | chryso_route:pick/4, chryso_request:next/1|
 *
 * The dispatcher plans after every input, as step/2 does, so no input lands
 * between a decision and its device call. prop_pool_quint replays every
 * trace through chryso_dispatch_core, reading each transition from the
 * ghost log.
 *
 * Left out on purpose, deadlines and cancels, the admission rate, classes,
 * the dormant and corrupt-journal refusals (no reachable state has them),
 * work published after a DRAIN, and a lost ack reply. Journals never wrap,
 * and the capacity (3, reserve 1) is smaller than the ABI's (15, reserve 2)
 * so that `full` is reachable. At these bounds a worker whose credit ignored
 * the entries it had taken would never be caught, since no walk puts enough
 * entries on one slot. The C replay holds exec_pump to that rule instead.
 *
 * Each law is named here once, with the property that holds it in the code.
 *
 * | Law                | Erlang or C law                                     |
 * |--------------------|-----------------------------------------------------|
 * | one_answer         | prop_dispatch_core D3                               |
 * | no_fabrication     | prop_dispatch_core D3                               |
 * | settle_classes     | prop_dispatch_core F2                               |
 * | credit             | prop_pool_port, suite_pool_device                   |
 * | announce_first     | suite_exec acceptance                               |
 * | routed_work        | prop_dispatch_core D2                               |
 * | drain_gate         | prop_drain gate_is_the_meet, prop_dispatch_core G1  |
 * | one_out            | prop_pool_quint (replay)                            |
 * | one_request_per_id | prop_pool_restart I1                                |
 * | head_known         | prop_dispatch_core a_route_carries_its_journal_head |
 *
 * A walk faults at most twice, so most walks also reach completions and
 * drains. Each law kills its planted defect in plants.json. The spec is
 * checked by sampling only, since Apalache (quint verify) cannot inline
 * Choreo's generic step functions.
 */
module pool {
  import basicSpells.* from "../vendor/choreo/spells/basicSpells"
  import choreo(processes = NODES) as choreo from "../vendor/choreo/choreo"

  // ---- the image ------------------------------------------------------------

  pure val SLOTS: Set[int] = Set(0, 1)
  pure val IDS: Set[int] = Set(1, 2, 3, 4, 5)
  pure val CAPACITY: int = 3
  pure val RESERVE: int = 1
  pure val MAX_GEN: int = 3
  pure val MAX_FAULTS: int = 2
  pure val MAX_CRASHES: int = 1

  // ---- types ----------------------------------------------------------------

  type Slot = int
  type Id = int
  type Gen = int
  type Node = D | W(Slot)

  type EntryKind = Work(Id) | DrainEntry
  type Entry = { seq: int, kind: EntryKind }
  type CompKind = Finished(Id) | Drained
  type Completion = { seq: int, kind: CompKind }

  type Op = Publish(EntryKind) | Ack(int) | Hint
  type Answer = Ok(int) | Full(int) | Idle(int) | Stale | Corrupt | Lost
  type Call = { k: Slot, g: Gen, op: Op }

  type Message =
    | Wake
    | Reply({ call: Call, answer: Answer })
    | Submit(Id)
    | DrainCmd({ k: Slot, g: Gen })
    | SettleCmd({ k: Slot, g: Gen })
    | Route({ k: Slot, g: Gen })

  type Event = DrainTick | ScanTick

  type Custom =
    | Device(Call)
    | Scan
    | Forget({ node: Node, msg: Message })
    | Consume({ node: Node, ev: Event })
    | Announce({ k: Slot, ack: int, kind: EntryKind })
    | Complete({ k: Slot, kind: CompKind })

  type ReqState =
    | Queued
    | Published(int)
    | Active(int)
    | Completed
    | Unknown
    | Moved
    | Rejected

  type Req = { slot: Slot, gen: Gen, state: ReqState, order: int }

  type Out = NoOut | PubOut(EntryKind) | ProbeOut(EntryKind) | RetryOut(EntryKind)
  type DrainSt = NoDrain | DrainPending | DrainAt({ seq: int, drained: bool }) | DrainReported

  type SlotView = {
    gen: Gen,
    routed: bool,
    head: int,
    out: Out,
    seen: int,
    cack: int,
    acking: bool,
    full: bool,
    known_ack: int,
    drain: DrainSt,
  }

  type Stats = { fulls: int, probes: int }

  type DState = {
    reqs: Id -> Req,
    slots: Slot -> SlotView,
    answers: List[{ id: Id, state: ReqState }],
    stats: Stats,
    fenced: Set[Id],
  }

  type WState = { gen: Gen, taken: List[Entry] }

  type Role = Disp(DState) | Wk(WState)
  type StateFields = { role: Role }

  type RootRow = Live(Gen) | Stopped(Gen)

  type Page = {
    identity: Gen,
    req: List[Entry],
    req_head: int,
    req_ack: int,
    comp: List[Completion],
    comp_head: int,
    comp_ack: int,
    root: RootRow,
  }

  type Ghost = {
    submitted: Set[Id],
    taken: Set[Id],
    completed: Set[Id],
    lost_wakes: int,
    done_after_lost: bool,
    coalesced: int,
    drained_ok: int,
    drain_fenced: int,
    faults: int,
    drained: Set[(Slot, Gen)],
    crashes: int,
    orphans: Set[Id],
    log: List[{ node: Node, effect: Custom }],
  }

  type Image = { slots: Set[int], ids: Set[int], capacity: int, reserve: int, max_gen: int }
  type Extensions = { pages: Slot -> Page, ghost: Ghost, image: Image }

  type LocalState = choreo::LocalState[Node, StateFields]
  type LocalContext = choreo::LocalContext[Node, StateFields, Message, Event, Extensions]
  type Transition = choreo::Transition[Node, StateFields, Message, Event, Custom]
  type GlobalContext = choreo::GlobalContext[Node, StateFields, Message, Event, Extensions]
  type Effect = choreo::Effect[Node, Message, Event, Custom]

  pure val NODES: Set[Node] = SLOTS.map(k => W(k)).union(Set(D))

  // ---- fresh values ---------------------------------------------------------

  pure def fresh_page(g: Gen): Page =
    { identity: g, req: List(), req_head: 0, req_ack: 0,
      comp: List(), comp_head: 0, comp_ack: 0, root: Live(g) }

  pure def fresh_view(g: Gen): SlotView =
    { gen: g, routed: true, head: 0, out: NoOut, seen: 0, cack: 0,
      acking: false, full: false, known_ack: 0, drain: NoDrain }

  pure val EMPTY_D: DState =
    { reqs: Map(), slots: SLOTS.mapBy(_ => fresh_view(1)), answers: List(),
      stats: { fulls: 0, probes: 0 }, fenced: Set() }

  /// A new incarnation's ledger, routed to nothing until the fleet says.
  pure val REBORN_D: DState =
    { ...EMPTY_D, slots: SLOTS.mapBy(_ => { ...fresh_view(0), routed: false }) }

  pure val EMPTY_GHOST: Ghost =
    { submitted: Set(), taken: Set(), completed: Set(), lost_wakes: 0,
      done_after_lost: false, coalesced: 0, drained_ok: 0, drain_fenced: 0, faults: 0, drained: Set(), crashes: 0, orphans: Set(), log: List() }

  pure val IMAGE: Image =
    { slots: SLOTS, ids: IDS, capacity: CAPACITY, reserve: RESERVE, max_gen: MAX_GEN }

  // ---- the device, in the C decision order ----------------------------------

  pure def reserve_of(kind: EntryKind): int = match kind {
    | Work(_) => RESERVE
    | DrainEntry => 0
  }

  /// One device call against copies of the pages, `depth` the worker's queue.
  pure def decide(p: Page, c: Call, depth: int): Answer =
    if (c.g != p.identity) Stale
    else match c.op {
      | Publish(kind) =>
        if (p.req_head - p.req_ack + reserve_of(kind) >= CAPACITY) Full(p.req_ack)
        else Ok(p.req_head + 1)
      | Ack(a) => if (a <= p.comp_ack or a > p.comp_head) Corrupt else Ok(a)
      | Hint => if (p.req_head <= p.req_ack and depth == 0) Idle(p.req_head) else Ok(p.req_head)
    }

  /// What the adapter stores, only what the decision says.
  pure def store(p: Page, c: Call, a: Answer): Page = match a {
    | Ok(v) => match c.op {
      | Publish(kind) => { ...p, req: p.req.append({ seq: v, kind: kind }), req_head: v }
      | Ack(x) => { ...p, comp_ack: x }
      | Hint => p
    }
    | _ => p
  }

  pure def notifies(a: Answer): bool = match a {
    | Ok(_) => true
    | _ => false
  }

  pure def depth(env: GlobalContext, k: Slot): int = match env.system.get(W(k)).role {
    | Wk(w) => w.taken.length()
    | Disp(_) => 0
  }

  pure def with_ghost(env: GlobalContext, g: Ghost): GlobalContext =
    { ...env, extensions: { ...env.extensions, ghost: g } }

  pure def with_page(env: GlobalContext, k: Slot, p: Page): GlobalContext =
    { ...env, extensions: { ...env.extensions, pages: env.extensions.pages.set(k, p) } }

  /// A notification. A second one while the first is pending coalesces.
  pure def wake(env: GlobalContext, k: Slot): GlobalContext = {
    val inbox = env.messages.get(W(k))
    val g = env.extensions.ghost
    val woken = { ...env, messages: env.messages.set(W(k), inbox.setAdd(Wake)) }
    if (inbox.contains(Wake)) with_ghost(woken, { ...g, coalesced: g.coalesced + 1 })
    else woken
  }

  pure def call(env: GlobalContext, c: Call): { env: GlobalContext, answer: Answer } = {
    val p = env.extensions.pages.get(c.k)
    val a = decide(p, c, depth(env, c.k))
    val stored = with_page(env, c.k, store(p, c, a))
    { env: if (notifies(a)) wake(stored, c.k) else stored, answer: a }
  }

  /// The process whose transition an effect belongs to.
  pure def actor(ce: Custom): Node = match ce {
    | Device(_) => D
    | Scan => D
    | Forget(f) => f.node
    | Consume(c) => c.node
    | Announce(a) => W(a.k)
    | Complete(c) => W(c.k)
  }

  /// Every effect is logged with its process, so a trace says what each
  /// process did, a run test's trace included. The log is observation only.
  pure def apply_custom(env: GlobalContext, ce: Custom): GlobalContext = {
    val g = env.extensions.ghost
    effect(with_ghost(env, { ...g, log: g.log.append({ node: actor(ce), effect: ce }) }), ce)
  }

  pure def effect(env: GlobalContext, ce: Custom): GlobalContext = match ce {
    | Device(c) => {
      val r = call(env, c)
      { ...r.env, messages: r.env.messages.setBy(D, b => b.setAdd(Reply({ call: c, answer: r.answer }))) }
    }
    | Scan => SLOTS.fold(env, (e, k) => match e.extensions.pages.get(k).root {
      | Live(g) => call(e, { k: k, g: g, op: Hint }).env
      | Stopped(_) => e
    })
    | Forget(f) => { ...env, messages: env.messages.setBy(f.node, b => b.exclude(Set(f.msg))) }
    | Consume(c) => { ...env, events: env.events.setBy(c.node, b => b.exclude(Set(c.ev))) }
    | Announce(a) => {
      val p = env.extensions.pages.get(a.k)
      val g = env.extensions.ghost
      val e1 = with_page(env, a.k, { ...p, req_ack: a.ack })
      match a.kind {
        | Work(id) => with_ghost(e1, { ...g, taken: g.taken.setAdd(id) })
        | DrainEntry => e1
      }
    }
    | Complete(c) => {
      val p = env.extensions.pages.get(c.k)
      val g = env.extensions.ghost
      val seq = p.comp_head + 1
      val e1 = with_page(env, c.k, { ...p, comp: p.comp.append({ seq: seq, kind: c.kind }), comp_head: seq })
      match c.kind {
        | Finished(id) => with_ghost(e1, { ...g,
            completed: g.completed.setAdd(id),
            done_after_lost: g.done_after_lost or g.lost_wakes > 0 })
        | Drained => with_ghost(e1, { ...g, drained: g.drained.setAdd((c.k, p.identity)) })
      }
    }
  }

  // ---- the dispatcher's ledger ----------------------------------------------

  pure def terminal(s: ReqState): bool = match s {
    | Completed => true
    | Unknown => true
    | Moved => true
    | Rejected => true
    | _ => false
  }

  pure def view(d: DState, k: Slot): SlotView = d.slots.get(k)

  pure def with_view(d: DState, k: Slot, v: SlotView): DState = { ...d, slots: d.slots.set(k, v) }

  pure def of_slot(d: DState, k: Slot): Set[Id] =
    d.reqs.keys().filter(id => d.reqs.get(id).slot == k and d.reqs.get(id).gen == view(d, k).gen)

  pure def open_of(d: DState, k: Slot): Set[Id] = of_slot(d, k).filter(id => not(terminal(d.reqs.get(id).state)))

  pure def queued(d: DState, k: Slot): Set[Id] = of_slot(d, k).filter(id => d.reqs.get(id).state == Queued)

  /// The request whose publish is out, if any. Until its reply is read the
  /// ledger still calls it queued, though it may already be in the journal.
  pure def out_id(v: SlotView): int = match v.out {
    | PubOut(kind) => match kind { | Work(id) => id | DrainEntry => -1 }
    | ProbeOut(kind) => match kind { | Work(id) => id | DrainEntry => -1 }
    | RetryOut(kind) => match kind { | Work(id) => id | DrainEntry => -1 }
    | NoOut => -1
  }

  /// A terminal state absorbs every later move.
  pure def restate(d: DState, id: Id, st: ReqState): DState =
    if (terminal(d.reqs.get(id).state)) d
    else { ...d, reqs: d.reqs.setBy(id, r => { ...r, state: st }) }

  /// A terminal state, answered once.
  pure def finish(d: DState, id: Id, st: ReqState): DState =
    if (terminal(d.reqs.get(id).state)) d
    else { ...d, reqs: d.reqs.setBy(id, r => { ...r, state: st }), answers: d.answers.append({ id: id, state: st }) }

  /// The request that arrived first, as the shell numbers them.
  pure def oldest(d: DState, ids: Set[Id]): Id =
    ids.fold(-1, (a, x) => if (a == -1 or d.reqs.get(x).order < d.reqs.get(a).order) x else a)

  /// A completion window at the view's generation. A page at any other
  /// generation changes nothing.
  pure def read_window(d: DState, k: Slot, p: Page): DState = {
    val v = view(d, k)
    if (p.identity != v.gen) d
    else {
      val fresh = p.comp.select(c => c.seq > v.seen)
      val d1 = fresh.foldl(d, (acc, c) => match c.kind {
        | Finished(id) =>
          if (acc.reqs.has(id) and acc.reqs.get(id).slot == k and acc.reqs.get(id).gen == v.gen)
            finish(acc, id, Completed)
          else acc
        | Drained => {
          val w = view(acc, k)
          match w.drain {
            | DrainAt(r) => with_view(acc, k, { ...w, drain: DrainAt({ ...r, drained: true }) })
            | _ => acc
          }
        }
      })
      val d2 = of_slot(d1, k).fold(d1, (acc, id) => match acc.reqs.get(id).state {
        | Published(s) => if (s <= p.req_ack) restate(acc, id, Active(s)) else acc
        | _ => acc
      })
      val w2 = view(d2, k)
      val seen = if (p.comp_head > p.comp_ack) p.comp_head else w2.seen
      with_view(d2, k, { ...w2, seen: seen, known_ack: p.req_ack,
                          full: w2.full and p.req_ack == w2.known_ack })
    }
  }

  /// After a fault, from a window read once the worker has stopped, so its
  /// request ack is final. A completion gives its result, an entry at or
  /// below the ack was taken and is unknown, anything past it never was.
  pure def settle(d: DState, k: Slot, p: Page): DState = {
    val d1 = read_window(d, k, p)
    val pinned = view(d1, k).head + 1
    val out = out_id(view(d1, k))
    val d2 = of_slot(d1, k).fold(d1, (acc, id) => match acc.reqs.get(id).state {
      | Queued =>
        if (id == out) finish(acc, id, if (pinned <= p.req_ack) Unknown else Moved)
        else finish(acc, id, Moved)
      | Published(s) => finish(acc, id, if (s <= p.req_ack) Unknown else Moved)
      | Active(s) => finish(acc, id, if (s <= p.req_ack) Unknown else Moved)
      | _ => acc
    })
    with_view(d2, k, { ...view(d2, k), routed: false, out: NoOut, acking: false, drain: NoDrain })
  }

  /// A route to a newer generation fences the old one, as the core's move
  /// does. Queued work never reached the journal, and the rest (the out
  /// publish included) may have, with no final ack to tell.
  pure def fence(d: DState, k: Slot): DState = {
    val out = out_id(view(d, k))
    of_slot(d, k).fold(d, (acc, id) => match acc.reqs.get(id).state {
      | Queued => if (id == out) unknown_fenced(acc, id) else finish(acc, id, Moved)
      | Published(_) => unknown_fenced(acc, id)
      | Active(_) => unknown_fenced(acc, id)
      | _ => acc
    })
  }

  pure def unknown_fenced(d: DState, id: Id): DState = {
    val d1 = finish(d, id, Unknown)
    { ...d1, fenced: d1.fenced.union(Set(id)) }
  }

  /// A route comes with its journal's head, which is past zero when an
  /// earlier incarnation published there.
  pure def adopted(g: Gen, p: Page): SlotView =
    { ...fresh_view(g), head: if (p.identity == g) p.req_head else 0 }

  /// The fewest pending, then the lowest slot, among routed slots not draining.
  pure def route(d: DState): int = {
    val open = SLOTS.filter(k => view(d, k).routed and view(d, k).drain == NoDrain)
    open.fold(-1, (best, k) =>
      if (best == -1) k
      else if (open_of(d, k).size() < open_of(d, best).size()) k
      else if (open_of(d, k).size() == open_of(d, best).size() and k < best) k
      else best)
  }

  /// The out publish did not land. While the slot drains it never will.
  pure def unplaced(d: DState, k: Slot, kind: EntryKind, out: Out): DState = {
    val v = view(d, k)
    val d1 = with_view(d, k, { ...v, out: out })
    match kind {
      | Work(id) => if (v.drain != NoDrain and out == NoOut) finish(d1, id, Moved) else d1
      | DrainEntry => d1
    }
  }

  pure def placed(d: DState, k: Slot, kind: EntryKind, seq: int): DState = {
    val v = view(d, k)
    match kind {
      | Work(id) => with_view(restate(d, id, Published(seq)), k, { ...v, head: seq, out: NoOut })
      | DrainEntry => with_view(d, k, { ...v, head: seq, out: NoOut, drain: DrainAt({ seq: seq, drained: false }) })
    }
  }

  // ---- the dispatcher's transitions -----------------------------------------

  pure def device(k: Slot, g: Gen, op: Op): Effect = choreo::CustomEffect(Device({ k: k, g: g, op: op }))

  pure def forget(node: Node, m: Message): Effect = choreo::CustomEffect(Forget({ node: node, msg: m }))

  /// Every dispatcher transition handles one input and then plans, as
  /// chryso_dispatch_core's step/2 does, so no input can land between a
  /// decision and the device call it makes.
  pure def as_d(ctx: LocalContext, d: DState, effs: Set[Effect]): Transition = {
    val planned = SLOTS.fold({ d: d, effs: effs }, (acc, k) => plan_slot(acc, k))
    { post_state: { ...ctx.state, role: Disp(planned.d) }, effects: planned.effs }
  }

  /// One slot's plan, in the core's order. Publish if it can, ack what it
  /// has seen, report a drain whose gate opened.
  pure def plan_slot(acc: { d: DState, effs: Set[Effect] }, k: Slot): { d: DState, effs: Set[Effect] } = {
    val d0 = acc.d
    val publish = can_publish(d0, k)
    val kind = next_kind(d0, k)
    val d1 = if (publish) with_view(d0, k, { ...view(d0, k), out: PubOut(kind) }) else d0
    val e1 = if (publish) acc.effs.setAdd(device(k, view(d0, k).gen, Publish(kind))) else acc.effs
    val v1 = view(d1, k)
    val ack = v1.routed and v1.seen > v1.cack and not(v1.acking)
    val d2 = if (ack) with_view(d1, k, { ...v1, acking: true }) else d1
    val e2 = if (ack) e1.setAdd(device(k, v1.gen, Ack(v1.seen))) else e1
    val d3 = if (drain_open(d2, k)) with_view(d2, k, { ...view(d2, k), drain: DrainReported, routed: false }) else d2
    { d: d3, effs: e2 }
  }

  pure def next_kind(d: DState, k: Slot): EntryKind =
    if (view(d, k).drain == DrainPending) DrainEntry else Work(oldest(d, queued(d, k)))

  pure def can_publish(d: DState, k: Slot): bool = {
    val v = view(d, k)
    and {
      v.routed,
      v.out == NoOut,
      not(v.full),
      or {
        v.drain == DrainPending,
        v.drain == NoDrain and queued(d, k).size() > 0,
      },
    }
  }

  pure def on_published(ctx: LocalContext, d: DState, k: Slot, kind: EntryKind, a: Answer, done: Effect): Transition = {
    val v = view(d, k)
    if (v.out != PubOut(kind)) as_d(ctx, d, Set(done))
    else match a {
      | Ok(seq) => as_d(ctx, placed(d, k, kind, seq), Set(done))
      | Full(_) => as_d(ctx, unplaced(with_view({ ...d, stats: { ...d.stats, fulls: d.stats.fulls + 1 } }, k,
          { ...v, full: true }), k, kind, NoOut), Set(done))
      | Lost => as_d(ctx, with_view({ ...d, stats: { ...d.stats, probes: d.stats.probes + 1 } }, k,
          { ...v, out: ProbeOut(kind) }), Set(done, device(k, v.gen, Hint)))
      | _ => as_d(ctx, unplaced(d, k, kind, NoOut), Set(done))
    }
  }

  /// A probe's head says whether the lost publish landed.
  pure def resolve(d: DState, k: Slot, kind: EntryKind, h: int): DState = {
    val v = view(d, k)
    if (h == v.head + 1) placed(d, k, kind, h)
    else if (h == v.head) unplaced(d, k, kind, NoOut)
    else with_view(d, k, { ...v, out: RetryOut(kind) })
  }

  pure def on_probed(ctx: LocalContext, d: DState, k: Slot, a: Answer, done: Effect): Transition = {
    val v = view(d, k)
    match v.out {
      | ProbeOut(kind) => match a {
        | Ok(h) => as_d(ctx, resolve(d, k, kind, h), Set(done))
        | Idle(h) => as_d(ctx, resolve(d, k, kind, h), Set(done))
        | _ => as_d(ctx, with_view(d, k, { ...v, out: RetryOut(kind) }), Set(done))
      }
      | _ => as_d(ctx, d, Set(done))
    }
  }

  pure def on_acked(ctx: LocalContext, d: DState, k: Slot, a: Answer, done: Effect): Transition = {
    val v = view(d, k)
    match a {
      | Ok(x) => as_d(ctx, with_view(d, k, { ...v, cack: x, acking: false, full: false }), Set(done))
      | _ => as_d(ctx, with_view(d, k, { ...v, acking: false }), Set(done))
    }
  }

  pure def on_reply(ctx: LocalContext, d: DState, r: { call: Call, answer: Answer }): Transition = {
    val done = forget(D, Reply(r))
    val k = r.call.k
    if (r.call.g != view(d, k).gen) as_d(ctx, d, Set(done))
    else match r.call.op {
      | Publish(kind) => on_published(ctx, d, k, kind, r.answer, done)
      | Hint => on_probed(ctx, d, k, r.answer, done)
      | Ack(_) => on_acked(ctx, d, k, r.answer, done)
    }
  }

  pure def on_command(ctx: LocalContext, d: DState, m: Message): Set[Transition] = {
    val done = forget(D, m)
    match m {
      | Submit(id) => {
        val k = route(d)
        val order = d.reqs.keys().size() + 1
        val d1 =
          if (k == -1) { ...d, reqs: d.reqs.put(id, { slot: -1, gen: 0, state: Rejected, order: order }),
                         answers: d.answers.append({ id: id, state: Rejected }) }
          else { ...d, reqs: d.reqs.put(id, { slot: k, gen: view(d, k).gen, state: Queued, order: order }) }
        Set(as_d(ctx, d1, Set(done)))
      }
      | DrainCmd(c) => {
        val v = view(d, c.k)
        if (c.g == v.gen and v.routed and v.drain == NoDrain) {
          val d1 = queued(d, c.k).filter(id => id != out_id(v)).fold(d, (acc, id) => finish(acc, id, Moved))
          Set(as_d(ctx, with_view(d1, c.k, { ...view(d1, c.k), drain: DrainPending }), Set(done)))
        } else Set(as_d(ctx, d, Set(done)))
      }
      | SettleCmd(c) =>
        if (c.g == view(d, c.k).gen) Set(as_d(ctx, settle(d, c.k, ctx.extensions.pages.get(c.k)), Set(done)))
        else Set(as_d(ctx, d, Set(done)))
      | Route(c) =>
        if (c.g > view(d, c.k).gen)
          Set(as_d(ctx, with_view(fence(d, c.k), c.k, adopted(c.g, ctx.extensions.pages.get(c.k))), Set(done)))
        else Set(as_d(ctx, d, Set(done)))
      | Reply(r) => Set(on_reply(ctx, d, r))
      | Wake => Set()
    }
  }

  /// The core makes a slot's ledger on first use, and reads no window before.
  pure def touched(d: DState, k: Slot): bool = of_slot(d, k).size() > 0 or view(d, k).drain != NoDrain

  pure def retrying(d: DState): Set[Slot] = SLOTS.filter(k => match view(d, k).out {
    | RetryOut(_) => true
    | _ => false
  })

  /// The drain tick reads every routed slot's window in one batch, then
  /// probes again every slot whose probe was lost.
  pure def on_drain_tick(ctx: LocalContext, d: DState): Transition = {
    val d1 = SLOTS.fold(d, (acc, k) =>
      if (view(acc, k).routed and touched(acc, k)) read_window(acc, k, ctx.extensions.pages.get(k)) else acc)
    val again = retrying(d1)
    val d2 = again.fold(d1, (acc, k) => match view(acc, k).out {
      | RetryOut(kind) => with_view(acc, k, { ...view(acc, k), out: ProbeOut(kind) })
      | _ => acc
    })
    as_d(ctx, d2, again.map(k => device(k, view(d1, k).gen, Hint))
      .setAdd(choreo::CustomEffect(Consume({ node: D, ev: DrainTick }))))
  }

  /// The fence is acked, the worker reported drained, nothing is in flight.
  pure def drain_open(d: DState, k: Slot): bool = {
    val v = view(d, k)
    match v.drain {
      | DrainAt(r) => v.routed and r.drained and v.known_ack >= r.seq and open_of(d, k).size() == 0
      | _ => false
    }
  }

  pure def dispatcher(ctx: LocalContext, d: DState): Set[Transition] = Set(
    ctx.messages.map(m => on_command(ctx, d, m)).flatten(),
    if (ctx.events.contains(DrainTick)) Set(on_drain_tick(ctx, d)) else Set(),
    if (ctx.events.contains(ScanTick))
      Set(as_d(ctx, d, Set(choreo::CustomEffect(Scan), choreo::CustomEffect(Consume({ node: D, ev: ScanTick })))))
    else Set(),
  ).flatten()

  // ---- the worker -----------------------------------------------------------

  pure def as_w(ctx: LocalContext, w: WState, effs: Set[Effect]): Transition =
    { post_state: { ...ctx.state, role: Wk(w) }, effects: effs }

  pure def finished(kind: EntryKind): CompKind = match kind {
    | Work(id) => Finished(id)
    | DrainEntry => Drained
  }

  /// One input at a time, as exec_pump runs. A wake lets it take entries
  /// while it has credit for every completion it owes, announcing the ack
  /// before the entry has any effect. Taken entries complete in order.
  pure def running(p: Page, w: WState): bool = p.root == Live(w.gen) and p.identity == w.gen

  pure def can_take(p: Page, w: WState): bool = and {
    running(p, w),
    p.req_ack + 1 <= p.req_head,
    p.comp_head - p.comp_ack + w.taken.length() < CAPACITY,
  }

  pure def take(ctx: LocalContext, k: Slot, w: WState, p: Page): Transition = {
    val e = p.req[p.req_ack]
    as_w(ctx, { ...w, taken: w.taken.append(e) },
      Set(choreo::CustomEffect(Announce({ k: k, ack: p.req_ack + 1, kind: e.kind }))))
  }

  pure def complete(ctx: LocalContext, k: Slot, w: WState): Transition = {
    val e = w.taken[0]
    as_w(ctx, { ...w, taken: w.taken.slice(1, w.taken.length()) },
      Set(choreo::CustomEffect(Complete({ k: k, kind: finished(e.kind) }))))
  }

  /// One input at a time, as exec_pump runs. A wake lets it take entries
  /// while it has credit for every completion it owes, announcing the ack
  /// before the entry has any effect. Taken entries complete in order, and
  /// a wake with nothing to take is spent.
  pure def worker(ctx: LocalContext, k: Slot, w: WState): Set[Transition] = {
    val p = ctx.extensions.pages.get(k)
    val woken = ctx.messages.contains(Wake)
    val takes = if (woken and can_take(p, w)) Set(take(ctx, k, w, p)) else Set()
    val sleeps = if (woken and not(can_take(p, w))) Set(as_w(ctx, w, Set(forget(W(k), Wake)))) else Set()
    val completes = if (running(p, w) and w.taken.length() > 0) Set(complete(ctx, k, w)) else Set()
    takes.union(sleeps).union(completes)
  }

  pure def listener(ctx: LocalContext): Set[Transition] = match ctx.state.role {
    | Disp(d) => dispatcher(ctx, d)
    | Wk(w) => match ctx.state.process_id {
      | W(k) => worker(ctx, k, w)
      | D => Set()
    }
  }

  // ---- state ----------------------------------------------------------------

  def env: GlobalContext = choreo::s
  def dstate(g: GlobalContext): DState = match g.system.get(D).role {
    | Disp(d) => d
    | Wk(_) => EMPTY_D
  }
  def wstate(g: GlobalContext, k: Slot): WState = match g.system.get(W(k)).role {
    | Wk(w) => w
    | Disp(_) => { gen: 0, taken: List() }
  }
  def page(k: Slot): Page = env.extensions.pages.get(k)
  def ghost: Ghost = env.extensions.ghost

  pure def with_d(g: GlobalContext, d: DState): GlobalContext =
    { ...g, system: g.system.set(D, { process_id: D, role: Disp(d) }) }

  pure def with_w(g: GlobalContext, k: Slot, w: WState): GlobalContext =
    { ...g, system: g.system.set(W(k), { process_id: W(k), role: Wk(w) }) }

  pure def send_d(g: GlobalContext, m: Message): GlobalContext =
    { ...g, messages: g.messages.setBy(D, b => b.setAdd(m)) }

  action init = choreo::init({
    system: NODES.mapBy(n => match n {
      | D => { process_id: n, role: Disp(EMPTY_D) }
      | W(_) => { process_id: n, role: Wk({ gen: 1, taken: List() }) }
    }),
    messages: NODES.mapBy(_ => Set()),
    events: NODES.mapBy(_ => Set()),
    extensions: { pages: SLOTS.mapBy(_ => fresh_page(1)), ghost: EMPTY_GHOST, image: IMAGE },
  })

  // ---- the environment ------------------------------------------------------

  action submit(id: Id): bool = all {
    not(ghost.submitted.contains(id)),
    choreo::s' = with_ghost(send_d(env, Submit(id)), { ...ghost, submitted: ghost.submitted.setAdd(id) }),
  }

  action tick(ev: Event): bool = all {
    not(env.events.get(D).contains(ev)),
    choreo::s' = { ...env, events: env.events.setBy(D, b => b.setAdd(ev)) },
  }

  action lose_wake(k: Slot): bool = all {
    env.messages.get(W(k)).contains(Wake),
    choreo::s' = with_ghost({ ...env, messages: env.messages.setBy(W(k), b => b.exclude(Set(Wake))) },
      { ...ghost, lost_wakes: ghost.lost_wakes + 1 }),
  }

  /// A publish or hint whose reply the port could not read. The device acted.
  action garble(r: { call: Call, answer: Answer }): bool = all {
    env.messages.get(D).contains(Reply(r)),
    r.answer != Lost,
    match r.call.op { | Ack(_) => false | _ => true },
    choreo::s' = { ...env, messages: env.messages.setBy(D, b => b.exclude(Set(Reply(r))).setAdd(Reply({ ...r, answer: Lost }))) },
  }

  pure def draining(v: SlotView): bool = match v.drain {
    | DrainPending => true
    | DrainAt(_) => true
    | _ => false
  }

  pure def live_gen(r: RootRow): int = match r {
    | Live(g) => g
    | Stopped(_) => -1
  }

  pure def stopped_gen(r: RootRow): int = match r {
    | Stopped(g) => g
    | Live(_) => -1
  }

  /// The worker's incarnation ends, its inbox and queue with it.
  pure def stopped(g: GlobalContext, k: Slot, gen: Gen): GlobalContext = {
    val e1 = with_page(g, k, { ...g.extensions.pages.get(k), root: Stopped(gen) })
    with_w({ ...e1, messages: e1.messages.set(W(k), Set()) }, k, { gen: gen, taken: List() })
  }

  /// Root stops the worker. The fleet asks the dispatcher to settle.
  action fault(k: Slot): bool = {
    val g = live_gen(page(k).root)
    val fenced = draining(view(dstate(env), k)) and view(dstate(env), k).gen == g
    all {
      g >= 0,
      ghost.faults < MAX_FAULTS,
      choreo::s' = with_ghost(send_d(stopped(env, k, g), SettleCmd({ k: k, g: g })),
        { ...ghost, faults: ghost.faults + 1, drain_fenced: ghost.drain_fenced + (if (fenced) 1 else 0) }),
    }
  }

  /// The fleet commits a fresh identity and Root starts it, once the
  /// dispatcher no longer routes to the slot.
  action restart(k: Slot): bool = {
    val g = stopped_gen(page(k).root)
    val e1 = with_page(env, k, fresh_page(g + 1))
    val e2 = with_w({ ...e1, messages: e1.messages.set(W(k), Set()) }, k, { gen: g + 1, taken: List() })
    all {
      g >= 0,
      g < MAX_GEN,
      not(view(dstate(env), k).routed),
      not(env.messages.get(D).contains(SettleCmd({ k: k, g: g }))),
      choreo::s' = send_d(e2, Route({ k: k, g: g + 1 })),
    }
  }

  action release(k: Slot): bool = {
    val g = live_gen(page(k).root)
    all {
      g >= 0,
      view(dstate(env), k).routed,
      view(dstate(env), k).gen == g,
      view(dstate(env), k).drain == NoDrain,
      not(env.messages.get(D).contains(DrainCmd({ k: k, g: g }))),
      choreo::s' = send_d(env, DrainCmd({ k: k, g: g })),
    }
  }

  /// The fleet stops a slot whose drain the dispatcher reported.
  action stop_drained(k: Slot): bool = {
    val g = live_gen(page(k).root)
    all {
      g >= 0,
      view(dstate(env), k).drain == DrainReported,
      view(dstate(env), k).gen == g,
      choreo::s' = with_ghost(stopped(env, k, g), { ...ghost, drained_ok: ghost.drained_ok + 1 }),
    }
  }

  /// The dispatcher's incarnation ends, its ledger and inbox with it. The
  /// fleet asks again for a settle and routes the new one to every live
  /// slot it has not released. An id is never issued twice.
  action crash_d: bool = {
    val old = dstate(env)
    val box = env.messages.get(D)
    val settles = box.filter(m => match m {
      | SettleCmd(_) => true
      | _ => false
    })
    val ready = SLOTS.filter(k => {
      val g = live_gen(page(k).root)
      and {
        g >= 0,
        not(box.contains(DrainCmd({ k: k, g: g }))),
        not(view(old, k).gen == g and view(old, k).drain != NoDrain),
      }
    })
    val routes = ready.map(k => Route({ k: k, g: live_gen(page(k).root) }))
    all {
      ghost.crashes < MAX_CRASHES,
      choreo::s' = with_ghost({ ...with_d(env, REBORN_D), messages: env.messages.set(D, settles.union(routes)) },
        { ...ghost, crashes: ghost.crashes + 1, orphans: ghost.submitted }),
    }
  }

  action step = any {
    choreo::step(listener, apply_custom),
    crash_d,
    nondet id = IDS.oneOf()
    submit(id),
    nondet ev = Set(DrainTick, ScanTick).oneOf()
    tick(ev),
    nondet k = SLOTS.oneOf()
    any { lose_wake(k), fault(k), restart(k), release(k), stop_drained(k) },
    nondet r = env.messages.get(D).filterMap(m => match m { | Reply(r) => Some(r) | _ => None }).oneOf()
    garble(r),
  }

  // ---- for run tests, since an instance does not leave its module ----------

  pure def custom(c: Custom): Effect = choreo::CustomEffect(c)

  def context(n: Node): LocalContext = choreo::convert_context(env, n)

  action step_filtered(n: Node, f: Transition => bool): bool =
    choreo::step_with_filter(n, listener, apply_custom, f)

  // ---- laws -----------------------------------------------------------------

  def d: DState = dstate(env)
  def answered_ids: List[Id] = d.answers.foldl(List(), (a, x) => a.append(x.id))

  /// Every request is answered at most once, and its answer names its
  /// ledger's terminal state.
  val one_answer: bool = and {
    answered_ids.length() == d.answers.foldl(Set(), (s, x) => s.setAdd(x.id)).size(),
    d.answers.foldl(true, (ok, x) => ok and d.reqs.get(x.id).state == x.state),
    d.reqs.keys().forall(id => terminal(d.reqs.get(id).state) implies answered_ids.foldl(false, (f, x) => f or x == id)),
  }

  /// A request is answered completed only if a worker completed it.
  val no_fabrication: bool =
    d.reqs.keys().forall(id => d.reqs.get(id).state == Completed implies ghost.completed.contains(id))

  /// Unknown, after a settle, exactly for work taken and never completed
  /// (a fence has no final ack, so its unknown is honest but not precise),
  /// and moved only for work never taken.
  val settle_classes: bool = d.reqs.keys().forall(id => {
    val st = d.reqs.get(id).state
    and {
      (st == Unknown and not(d.fenced.contains(id)))
        implies (ghost.taken.contains(id) and not(ghost.completed.contains(id))),
      st == Moved implies not(ghost.taken.contains(id)),
    }
  })

  /// Neither journal ever holds more than its capacity.
  val credit: bool = SLOTS.forall(k => and {
    page(k).comp_head - page(k).comp_ack <= CAPACITY,
    page(k).req_head - page(k).req_ack <= CAPACITY,
  })

  /// The worker announces an entry's position before the entry has any effect.
  val announce_first: bool = SLOTS.forall(k => {
    val w = wstate(env, k)
    w.gen != page(k).identity or w.taken.foldl(true, (ok, e) => ok and e.seq <= page(k).req_ack)
  })

  /// Work sits only in the journal of the slot and generation it was routed
  /// to, or was left there by an incarnation that ended.
  val routed_work: bool = SLOTS.forall(k =>
    page(k).req.foldl(true, (ok, e) => ok and match e.kind {
      | Work(id) =>
        if (d.reqs.has(id)) d.reqs.get(id).slot == k and d.reqs.get(id).gen == page(k).identity
        else ghost.orphans.contains(id)
      | DrainEntry => true
    }))

  pure def work_ids(p: Page): List[Id] = p.req.foldl(List(), (a, e) => match e.kind {
    | Work(id) => a.append(id)
    | DrainEntry => a
  })

  /// An id names one request for good. No incarnation reuses an earlier
  /// one's, so a journal never holds two entries under one id and a
  /// completion is its own request's.
  val one_request_per_id: bool = and {
    d.reqs.keys().intersect(ghost.orphans).size() == 0,
    SLOTS.forall(k => work_ids(page(k)).length() == work_ids(page(k)).foldl(Set(), (a, id) => a.setAdd(id)).size()),
  }

  /// A drain is reported only once the worker has written its drained
  /// completion and nothing for the slot is still open.
  val drain_gate: bool = SLOTS.forall(k =>
    view(d, k).drain == DrainReported implies and {
      ghost.drained.contains((k, view(d, k).gen)),
      open_of(d, k).size() == 0,
    })

  /// At most one publish or hint, and one ack, outstanding per slot.
  val one_out: bool = SLOTS.forall(k => {
    val mine = env.messages.get(D).filterMap(m => match m {
      | Reply(r) => if (r.call.k == k and r.call.g == view(d, k).gen) Some(r.call.op) else None
      | _ => None
    })
    and {
      mine.filter(op => match op { | Ack(_) => false | _ => true }).size() <= 1,
      mine.filter(op => match op { | Ack(_) => true | _ => false }).size() <= 1,
    }
  })

  /// With no publish out, the ledger's head is the journal's.
  val head_known: bool = SLOTS.forall(k => {
    val v = view(d, k)
    (v.routed and v.gen == page(k).identity and v.out == NoOut) implies v.head == page(k).req_head
  })

  val safety: bool = and {
    one_answer,
    no_fabrication,
    settle_classes,
    credit,
    announce_first,
    routed_work,
    drain_gate,
    one_out,
    one_request_per_id,
    head_known,
  }

  // ---- witnesses ------------------------------------------------------------

  pure def reached(st: ReqState, dd: DState): bool = dd.reqs.keys().exists(id => dd.reqs.get(id).state == st)

  val wCompleted: bool = reached(Completed, d)
  val wUnknown: bool = reached(Unknown, d)
  val wMoved: bool = reached(Moved, d)
  val wRejected: bool = reached(Rejected, d)
  val wFull: bool = d.stats.fulls > 0
  val wProbe: bool = d.stats.probes > 0
  val wLostRecovered: bool = ghost.done_after_lost
  val wCoalesced: bool = ghost.coalesced > 0
  val wDrainDone: bool = ghost.drained_ok > 0
  val wDrainFenced: bool = ghost.drain_fenced > 0
  val wRestarted: bool = SLOTS.exists(k => page(k).identity > 1)
  val wCrashed: bool = ghost.crashes > 0
  /// The new incarnation serves a request to completion.
  val wServedAfterCrash: bool = ghost.crashes > 0 and reached(Completed, d)
  /// An ended incarnation's work is still in a journal the new one publishes to.
  val wOrphanBesideWork: bool = SLOTS.exists(k =>
    work_ids(page(k)).foldl(false, (f, id) => f or ghost.orphans.contains(id)) and
    work_ids(page(k)).foldl(false, (f, id) => f or d.reqs.has(id)))
}
