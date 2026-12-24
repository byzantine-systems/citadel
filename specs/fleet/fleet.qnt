/**
 * Which workload each pool slot is for, decided by one admitter and carried
 * out by one unit per slot, over messages that may be lost, repeated or late.
 *
 * The admitter numbers what it wants of each slot and tells the unit until
 * the unit's row shows that number applied. `kept` outlives the admitter,
 * `pages` (Root's row and the identity) outlive the BEAM.
 *
 * | Spec                | Erlang                                             |
 * |---------------------|----------------------------------------------------|
 * | ask                 | chryso_pool_admit:admit/2 over decide/2            |
 * | receive, settled    | chryso_pool_admit:observe/2                        |
 * | tell                | chryso_pool_admit:plan/1 ({keep, _}, {tell, ...})  |
 * | take                | chryso_slot_unit:event/2 ({tell, ...})             |
 * | advance, fault, hold| chryso_slot_life, through chryso_slot_unit         |
 * | publish             | chryso_slot_status                                 |
 *
 * Each law is named here once, with the property that holds it in the code.
 *
 * | Law                    | Erlang law                                      |
 * |------------------------|-------------------------------------------------|
 * | one_slot_per_workload  | prop_slot_split Q2                              |
 * | units_follow_table     | prop_slot_split Q2, S3                          |
 * | budget_holds           | prop_slot_split Q2                              |
 * | poison_refused         | prop_slot_split Q2                              |
 * | adopted_once           | prop_slot_split Q2                              |
 * | no_command_before_told | prop_slot_split Q4                              |
 * | stale_tell_ignored     | prop_slot_split Q2                              |
 * | blamed_its_own         | prop_pool_admit B1, prop_slot_split Q2          |
 *
 * Left out on purpose: slot classes, time, backoff (a slot backing off reads
 * Starting), `gone`, the request path (specs/pool) and a reclaim by anyone
 * but the admitter. A generation matters only by its order. Root and the
 * identity are read at once, so a unit sees a fault as it happens. The first
 * pages are arbitrary, two slots naming one workload included.
 *
 * Checked by sampling (quint run). Each law kills its defect in plants.json.
 */
module fleet {
  import basicSpells.* from "../vendor/choreo/spells/basicSpells"

  pure val SLOTS: Set[int] = Set(0, 1)
  pure val WORKLOADS: Set[int] = Set(1, 2, 3)
  pure val BUDGET: int = 1
  pure val POISON_BUDGET: int = 1
  pure val MAX_CRASHES: int = 2

  // ---- types ----------------------------------------------------------------

  type Slot = int
  type Workload = int
  type Gen = int

  type Phase = Unassigned | Starting | Ready | Draining | Stopping | Quarantined
  type Want = Bound(Workload) | Release(Workload) | Reclaim(Workload) | Free
  type Entry = { seq: int, want: Want }

  /// What a unit publishes. `names` is the workload its identity names while
  /// Root holds that commit live or quarantined.
  type Row = {
    inc: int,
    applied: int,
    phase: Phase,
    owner: Option[Workload],
    names: Option[Workload],
    quarantines: int,
  }

  type Msg =
    | Tell({ k: Slot, seq: int, want: Want })
    | Publish({ k: Slot, row: Row })

  /// `quarantines` is the number of the quarantine that ended this binding.
  type Unit = {
    inc: int,
    applied: int,
    told: bool,
    phase: Phase,
    owner: Option[Workload],
    gen: Gen,
    quarantines: int,
  }

  /// Lost by crash_a. `learned` is the admitter's working copy of an entry,
  /// newer than the kept one.
  type Admitter = {
    rows: Slot -> Option[Row],
    learned: Slot -> Option[Entry],
    poison: Workload -> int,
  }

  /// Root's row and the identity page of one slot.
  type Held = Stopped | Live | Quarantine
  type Page = { held: Held, gen: Gen, named: Option[Workload], quarantines: int }

  type Intent = Assign(Workload) | ReleaseW(Workload) | ReclaimK(Slot) | Pardon(Workload)
  type Reply =
    | Assigned(Slot)
    | Released(Slot)
    | Reclaimed(Slot)
    | Pardoned
    | Poisoned
    | NoSlot
    | UnknownWorkload
    | NotReady
    | NotQuarantined
    | OverBudget

  type Step =
    | Boot
    | Asked({ intent: Intent, reply: Reply })
    | Told({ k: Slot, seq: int, want: Want })
    | Delivered(Msg)
    | Lost(Msg)
    | Published(Slot)
    | Advanced(Slot)
    | Faulted(Slot)
    | HeldBack(Slot)
    | CrashedA
    | CrashedU(Slot)
    | Rebooted

  /// Never read by a transition but for the crash count.
  type Ghost = {
    crashes: int,
    crashed: Set[Slot],
    commands: Slot -> int,
    took: Slot -> List[int],
    adopted_twice: bool,
    misblamed: bool,
    hits: Workload -> int,
    placed_hits: int,
    retold: bool,
    readopted: bool,
    reclaimed: bool,
  }

  // ---- the admitter's reading of its table ----------------------------------

  pure def workload(e: Option[Entry]): Option[Workload] = match e {
    | None => None
    | Some(x) => match x.want {
        | Bound(w) => Some(w)
        | Release(w) => Some(w)
        | Reclaim(w) => Some(w)
        | Free => None
      }
  }

  pure def is_release(want: Want): bool = match want {
    | Release(_) => true
    | _ => false
  }

  pure def is_reclaim(want: Want): bool = match want {
    | Reclaim(_) => true
    | _ => false
  }

  /// What an applied entry has become: vacated is Free, and a release or a
  /// reclaim whose slot runs on is Bound again. The number stays, since the
  /// unit needs no word of it.
  pure def settled(e: Entry, r: Row): Entry =
    if (r.applied != e.seq) e
    else if (r.phase == Unassigned) { ...e, want: Free }
    else if (is_release(e.want) and r.phase.in(Set(Starting, Ready, Quarantined))) bound(e, r)
    else if (is_reclaim(e.want) and r.phase.in(Set(Starting, Ready))) bound(e, r)
    else e

  pure def bound(e: Entry, r: Row): Entry = match r.owner {
    | Some(w) => { ...e, want: Bound(w) }
    | None => e
  }

  pure def table_of(a: Admitter, kept: Slot -> Option[Entry]): Slot -> Option[Entry] =
    SLOTS.mapBy(k => if (a.learned.get(k) != None) a.learned.get(k) else kept.get(k))

  pure def slot_of(t: Slot -> Option[Entry], w: Workload): Option[Slot] =
    find(SLOTS, k => workload(t.get(k)) == Some(w))

  /// A slot's phase as an admission may count on it. None is never free.
  pure def counted(e: Option[Entry], r: Option[Row]): Option[Phase] = match e {
    | None => None
    | Some(x) => match r {
        | None => if (is_release(x.want)) Some(Draining) else None
        | Some(row) =>
            if (row.applied == x.seq) Some(row.phase)
            else match x.want {
              | Bound(_) => Some(Starting)
              | Release(_) => if (row.phase == Quarantined) Some(Quarantined) else Some(Draining)
              | Reclaim(_) => Some(Quarantined)
              | Free => None
            }
      }
  }

  pure def next_seq(e: Option[Entry]): int = match e {
    | None => 1
    | Some(x) => x.seq + 1
  }

  pure def set_want(t: Slot -> Option[Entry], k: Slot, want: Want): Slot -> Option[Entry] =
    t.put(k, Some({ seq: next_seq(t.get(k)), want: want }))

  type Ruling = { reply: Reply, table: Slot -> Option[Entry], pardon: Option[Workload] }

  pure def refuse(t: Slot -> Option[Entry], reply: Reply): Ruling =
    { reply: reply, table: t, pardon: None }

  /// chryso_pool_admit:decide/2, one class.
  pure def decide(a: Admitter, t: Slot -> Option[Entry], intent: Intent): Ruling = {
    val phases = SLOTS.mapBy(k => counted(t.get(k), a.rows.get(k)))
    match intent {
      | Assign(w) => match slot_of(t, w) {
          | Some(k) => refuse(t, Assigned(k))
          | None => {
              val free = SLOTS.filter(k => phases.get(k) == Some(Unassigned))
              if (a.poison.get(w) >= POISON_BUDGET) refuse(t, Poisoned)
              else if (free == Set()) refuse(t, NoSlot)
              else {
                val k = lowest(free)
                { reply: Assigned(k), table: set_want(t, k, Bound(w)), pardon: None }
              }
            }
        }
      | ReleaseW(w) => match slot_of(t, w) {
          | None => refuse(t, UnknownWorkload)
          | Some(k) => {
              val disrupting = SLOTS.filter(j =>
                phases.get(j).in(Set(Some(Draining), Some(Stopping))))
              if (phases.get(k) != Some(Ready)) refuse(t, NotReady)
              else if (disrupting.size() >= BUDGET) refuse(t, OverBudget)
              else { reply: Released(k), table: set_want(t, k, Release(w)), pardon: None }
            }
        }
      | ReclaimK(k) =>
          if (phases.get(k) != Some(Quarantined)) refuse(t, NotQuarantined)
          else match t.get(k) {
            | None => refuse(t, NotQuarantined)
            | Some(e) => {
                val again = is_reclaim(e.want)
                val t1 = match workload(Some(e)) {
                  | Some(w) => if (again) t else set_want(t, k, Reclaim(w))
                  | None => t
                }
                { reply: Reclaimed(k), table: t1, pardon: None }
              }
          }
      | Pardon(w) => { reply: Pardoned, table: t, pardon: Some(w) }
    }
  }

  pure def lowest(ks: Set[Slot]): Slot =
    ks.fold(1000, (acc, k) => if (k < acc) k else acc)

  /// A new row: blame its quarantine once, on the workload its unit owns
  /// quarantined, then settle the entry it acknowledges. A number left on a
  /// unit that let go is nobody's. A slot with no entry adopts the workload
  /// its identity names, unless another slot has it.
  pure def receive(a: Admitter, kept: Slot -> Option[Entry], k: Slot, row: Row): Admitter = {
    val t = table_of(a, kept)
    val blamed = match a.rows.get(k) {
      | Some(old) => old.quarantines
      | None => 0
    }
    val poison = match workload(t.get(k)) {
      | Some(w) =>
          if (row.quarantines > blamed and row.phase == Quarantined and row.owner == Some(w))
            a.poison.setBy(w, n => n + 1)
          else a.poison
      | None => a.poison
    }
    val entry = match t.get(k) {
      | Some(e) => settled(e, row)
      | None => { seq: 1, want: adoption(t, row) }
    }
    {
      rows: a.rows.put(k, Some({ ...row, quarantines: max(blamed, row.quarantines) })),
      learned: a.learned.put(k, Some(entry)),
      poison: poison,
    }
  }

  pure def adoption(t: Slot -> Option[Entry], row: Row): Want = match row.names {
    | Some(w) => if (slot_of(t, w) == None) Bound(w) else Free
    | None => Free
  }

  // ---- a unit ---------------------------------------------------------------

  pure def fresh(inc: int): Unit = {
    inc: inc,
    applied: 0,
    told: false,
    phase: Unassigned,
    owner: None,
    gen: 0,
    quarantines: 0,
  }

  pure def names(p: Page): Option[Workload] = if (p.held == Stopped) None else p.named

  /// Start owning w. A slot Root holds quarantined is quarantined at once.
  pure def own(u: Unit, p: Page, w: Workload): Unit = {
    ...u,
    told: true,
    owner: Some(w),
    gen: max(u.gen, p.gen) + 1,
    phase: if (p.held == Quarantine) Quarantined else Starting,
    quarantines: if (p.held == Quarantine) p.quarantines else 0,
  }

  pure def let_go(u: Unit, seq: int): Unit =
    { ...u, phase: Unassigned, owner: None, applied: seq }

  /// One tell. It is applied when it takes effect, and otherwise told again,
  /// so taking it twice is taking it once.
  /// A slot with no owner that must let w go owns w first when its worker is
  /// still Root's, so the drain and the reclaim have something to act on.
  pure def take(u: Unit, p: Page, seq: int, want: Want): Unit =
    if (seq <= u.applied) u
    else match want {
      | Free => if (u.phase == Unassigned) { ...u, told: true, applied: seq } else u
      | Bound(w) => if (u.phase == Unassigned) { ...own(u, p, w), applied: seq } else u
      | Release(w) =>
          if (u.phase == Ready) { ...u, phase: Draining, applied: seq }
          // Only a reclaim frees a quarantined slot, so the release has ended.
          else if (u.phase == Quarantined) { ...u, applied: seq }
          else if (u.phase == Unassigned and p.held == Quarantine and p.named == Some(w))
            { ...own(u, p, w), applied: seq }
          else if (u.phase == Unassigned and names(p) == Some(w)) own(u, p, w)
          else if (u.phase == Unassigned) { ...u, told: true, applied: seq }
          else u
      | Reclaim(w) =>
          if (u.phase == Quarantined) let_go(u, seq)
          else if (u.phase == Unassigned and p.held == Quarantine) let_go(own(u, p, w), seq)
          else if (u.phase == Unassigned) { ...u, told: true, applied: seq }
          else u
    }

  pure def row_of(u: Unit, p: Page): Row = {
    inc: u.inc,
    applied: u.applied,
    phase: u.phase,
    owner: u.owner,
    names: names(p),
    quarantines: u.quarantines,
  }

  type Moved = { unit: Unit, page: Page }

  /// The slot's next command and its answer: start the owner's worker, end a
  /// drain, stop it, or stop a worker nobody owns.
  pure def progress(u: Unit, p: Page): Moved = match u.phase {
    | Starting => {
        val g = max(u.gen, p.gen + 1)
        {
          unit: { ...u, phase: Ready, gen: g },
          page: { ...p, held: Live, gen: g, named: u.owner },
        }
      }
    | Draining => { unit: { ...u, phase: Stopping }, page: p }
    | Stopping => { unit: { ...u, phase: Unassigned, owner: None }, page: { ...p, held: Stopped } }
    | _ => { unit: u, page: { ...p, held: Stopped } }
  }

  pure def can_progress(u: Unit, p: Page): bool =
    u.told and (u.phase.in(Set(Starting, Draining, Stopping))
                or (u.phase == Unassigned and p.held == Live))

  // ---- state ----------------------------------------------------------------

  var units: Slot -> Unit
  var admitter: Admitter
  var kept: Slot -> Option[Entry]
  var pages: Slot -> Page
  var net: Set[Msg]
  var event: Step
  var ghost: Ghost

  pure val NOTHING: Admitter = {
    rows: SLOTS.mapBy(_ => None),
    learned: SLOTS.mapBy(_ => None),
    poison: WORKLOADS.mapBy(_ => 0),
  }

  pure val QUIET: Ghost = {
    crashes: 0,
    crashed: Set(),
    commands: SLOTS.mapBy(_ => 0),
    took: SLOTS.mapBy(_ => List()),
    adopted_twice: false,
    misblamed: false,
    hits: WORKLOADS.mapBy(_ => 0),
    placed_hits: 0,
    retold: false,
    readopted: false,
    reclaimed: false,
  }

  action start_from(first: Slot -> Page): bool = all {
    units' = SLOTS.mapBy(_ => fresh(1)),
    admitter' = NOTHING,
    kept' = SLOTS.mapBy(_ => None),
    pages' = first,
    net' = Set(),
    event' = Boot,
    ghost' = QUIET,
  }

  pure def page(held: Held, w: Workload): Page =
    if (held == Stopped) { held: Stopped, gen: 0, named: None, quarantines: 0 }
    else { held: held, gen: 1, named: Some(w), quarantines: if (held == Quarantine) 1 else 0 }

  action init: bool = {
    nondet h0 = Set(Stopped, Live, Quarantine).oneOf()
    nondet h1 = Set(Stopped, Live, Quarantine).oneOf()
    nondet w0 = WORKLOADS.oneOf()
    nondet w1 = WORKLOADS.oneOf()
    start_from(Map(0 -> page(h0, w0), 1 -> page(h1, w1)))
  }

  // ---- actions --------------------------------------------------------------

  val table: Slot -> Option[Entry] = table_of(admitter, kept)

  /// An operator's intent. What it was decided from is kept with it.
  action ask(intent: Intent): bool = {
    val r = decide(admitter, table, intent)
    val placed = r.table != table and (match intent {
      | Assign(_) => true
      | _ => false
    })
    val hits = match intent {
      | Assign(w) => ghost.hits.get(w)
      | _ => 0
    }
    all {
      kept' = r.table,
      admitter' = {
        ...admitter,
        learned: SLOTS.mapBy(_ => None),
        poison: match r.pardon {
          | Some(w) => admitter.poison.put(w, 0)
          | None => admitter.poison
        },
      },
      ghost' = {
        ...ghost,
        hits: match r.pardon {
          | Some(w) => ghost.hits.put(w, 0)
          | None => ghost.hits
        },
        placed_hits: if (placed) max(ghost.placed_hits, hits) else ghost.placed_hits,
      },
      event' = Asked({ intent: intent, reply: r.reply }),
      units' = units,
      pages' = pages,
      net' = net,
    }
  }

  action place(w: Workload): bool = ask(Assign(w))
  action release(w: Workload): bool = ask(ReleaseW(w))
  action reclaim(k: Slot): bool = ask(ReclaimK(k))
  action pardon(w: Workload): bool = ask(Pardon(w))

  pure def due(e: Option[Entry], r: Option[Row]): bool = match r {
    | None => false
    | Some(row) => match e {
        | None => false
        | Some(x) => row.applied < x.seq
      }
  }

  pure def entry_of(e: Option[Entry]): Entry = match e {
    | Some(x) => x
    | None => { seq: 0, want: Free }
  }

  /// Tell a unit whose row has not applied its entry. The table is kept
  /// first, so no tell can outlive what it was told from.
  action tell(k: Slot): bool = {
    val e = entry_of(table.get(k))
    val x = { k: k, seq: e.seq, want: e.want }
    all {
      due(table.get(k), admitter.rows.get(k)),
      net' = net.union(Set(Tell(x))),
      event' = Told(x),
      kept' = table,
      admitter' = { ...admitter, learned: SLOTS.mapBy(_ => None) },
      units' = units,
      pages' = pages,
      ghost' = ghost,
    }
  }

  type World = { units: Slot -> Unit, pages: Slot -> Page, admitter: Admitter, ghost: Ghost }

  /// A tell reaches its unit. Root's RECLAIM is atomic with the tell that
  /// asks for it.
  pure def told(s: World, k: Slot, seq: int, want: Want): World = {
    val u = s.units.get(k)
    val p = s.pages.get(k)
    val v = take(u, p, seq, want)
    val reclaims = is_reclaim(want) and p.held == Quarantine and v.applied != u.applied
    {
      ...s,
      units: s.units.put(k, v),
      pages: if (reclaims) s.pages.put(k, { ...p, held: Stopped }) else s.pages,
      ghost: {
        ...s.ghost,
        took: if (v.applied != u.applied or (v != u and seq <= u.applied))
                s.ghost.took.setBy(k, l => l.append(seq))
              else s.ghost.took,
        retold: s.ghost.retold or (v != u and s.ghost.crashed.contains(k)),
        reclaimed: s.ghost.reclaimed or reclaims,
      },
    }
  }

  /// A row reaches the admitter.
  pure def read(s: World, ks: Slot -> Option[Entry], k: Slot, row: Row): World = {
    val a = receive(s.admitter, ks, k, row)
    val adopts = table_of(s.admitter, ks).get(k) == None
    val w = workload(a.learned.get(k))
    val held = SLOTS.exists(j => j != k and s.units.get(j).owner == w)
    val wronged = WORKLOADS.exists(x => and {
      a.poison.get(x) > s.admitter.poison.get(x),
      not(row.phase == Quarantined and row.owner == Some(x)),
    })
    {
      ...s,
      admitter: a,
      ghost: {
        ...s.ghost,
        adopted_twice: s.ghost.adopted_twice or (adopts and w != None and held),
        misblamed: s.ghost.misblamed or wronged,
      },
    }
  }

  action deliver(m: Msg): bool = {
    val s = { units: units, pages: pages, admitter: admitter, ghost: ghost }
    val t = match m {
      | Tell(x) => told(s, x.k, x.seq, x.want)
      | Publish(x) => read(s, kept, x.k, x.row)
    }
    all {
      event' = Delivered(m),
      net' = net.exclude(Set(m)),
      kept' = kept,
      units' = t.units,
      pages' = t.pages,
      admitter' = t.admitter,
      ghost' = t.ghost,
    }
  }

  action lose(m: Msg): bool = all {
    net' = net.exclude(Set(m)),
    event' = Lost(m),
    units' = units,
    admitter' = admitter,
    kept' = kept,
    pages' = pages,
    ghost' = ghost,
  }

  /// A unit's row replaces the one on its way: rows arrive in order.
  action publish(k: Slot): bool = {
    val row = row_of(units.get(k), pages.get(k))
    all {
      net' = net.filter(m => match m {
        | Publish(x) => x.k != k
        | Tell(_) => true
      }).union(Set(Publish({ k: k, row: row }))),
      event' = Published(k),
      units' = units,
      admitter' = admitter,
      kept' = kept,
      pages' = pages,
      ghost' = ghost,
    }
  }

  action advance(k: Slot): bool = {
    val m = progress(units.get(k), pages.get(k))
    all {
      can_progress(units.get(k), pages.get(k)),
      units' = units.put(k, m.unit),
      pages' = pages.put(k, m.page),
      ghost' = { ...ghost, commands: ghost.commands.setBy(k, n => n + 1) },
      event' = Advanced(k),
      admitter' = admitter,
      kept' = kept,
      net' = net,
    }
  }

  /// Root stops a worker that faulted.
  action fault(k: Slot): bool = {
    val u = units.get(k)
    all {
      pages.get(k).held == Live,
      pages' = pages.put(k, { ...pages.get(k), held: Stopped }),
      units' = if (u.phase.in(Set(Ready, Draining))) units.put(k, { ...u, phase: Starting }) else units,
      event' = Faulted(k),
      admitter' = admitter,
      kept' = kept,
      net' = net,
      ghost' = ghost,
    }
  }

  /// Root quarantines a worker that faulted too often. A stopping slot is
  /// left out: see FINDINGS on a quarantine during a stop.
  action quarantine(k: Slot): bool = {
    val u = units.get(k)
    val p = pages.get(k)
    val n = p.quarantines + 1
    all {
      p.held == Live,
      u.phase != Stopping,
      pages' = pages.put(k, { ...p, held: Quarantine, quarantines: n }),
      units' = if (u.owner != None) units.put(k, { ...u, phase: Quarantined, quarantines: n })
               else units,
      ghost' = {
        ...ghost,
        hits: match u.owner {
          | Some(w) => ghost.hits.setBy(w, h => h + 1)
          | None => ghost.hits
        },
      },
      event' = HeldBack(k),
      admitter' = admitter,
      kept' = kept,
      net' = net,
    }
  }

  action crash_a: bool = all {
    ghost.crashes < MAX_CRASHES,
    admitter' = NOTHING,
    ghost' = { ...ghost, crashes: ghost.crashes + 1, hits: WORKLOADS.mapBy(_ => 0) },
    event' = CrashedA,
    units' = units,
    kept' = kept,
    pages' = pages,
    net' = net,
  }

  /// A unit's mailbox dies with it.
  action crash_u(k: Slot): bool = all {
    ghost.crashes < MAX_CRASHES,
    units' = units.put(k, fresh(units.get(k).inc + 1)),
    net' = net.filter(m => match m {
      | Tell(x) => x.k != k
      | Publish(_) => true
    }),
    ghost' = {
      ...ghost,
      crashes: ghost.crashes + 1,
      crashed: ghost.crashed.union(Set(k)),
      commands: ghost.commands.put(k, 0),
      took: ghost.took.put(k, List()),
    },
    event' = CrashedU(k),
    admitter' = admitter,
    kept' = kept,
    pages' = pages,
  }

  /// The BEAM restarts: only the pages are left.
  action reset: bool = all {
    ghost.crashes < MAX_CRASHES,
    units' = SLOTS.mapBy(k => fresh(units.get(k).inc + 1)),
    admitter' = NOTHING,
    kept' = SLOTS.mapBy(_ => None),
    net' = Set(),
    ghost' = {
      ...QUIET,
      crashes: ghost.crashes + 1,
      placed_hits: ghost.placed_hits,
      misblamed: ghost.misblamed,
      reclaimed: ghost.reclaimed,
      retold: ghost.retold,
      readopted: true,
    },
    event' = Rebooted,
    pages' = pages,
  }

  /// The protocol's own steps outweigh intents, and intents the faults, so
  /// walks reach drains and reclaims and not only their beginnings.
  action step: bool = {
    nondet k = SLOTS.oneOf()
    nondet w = WORKLOADS.oneOf()
    any {
      { nondet m = net.oneOf() deliver(m) },
      { nondet m = net.oneOf() deliver(m) },
      { nondet m = net.oneOf() deliver(m) },
      tell(k),
      tell(k),
      publish(k),
      publish(k),
      advance(k),
      any { place(w), place(w), release(w), release(w), reclaim(k), pardon(w) },
      any {
        { nondet m = net.oneOf() lose(m) },
        fault(k),
        quarantine(k),
        crash_a,
        crash_u(k),
        reset,
      },
    }
  }

  // ---- laws -----------------------------------------------------------------

  /// No workload is kept for two slots, and no two units own one.
  val one_slot_per_workload: bool = SLOTS.forall(j => SLOTS.forall(k =>
    j < k implies and {
      workload(kept.get(j)) == None or workload(kept.get(j)) != workload(kept.get(k)),
      units.get(j).owner == None or units.get(j).owner != units.get(k).owner,
    }))

  /// A unit owns only what its slot is kept for, and once it has applied its
  /// entry it owns exactly what the entry says.
  val units_follow_table: bool = SLOTS.forall(k => {
    val u = units.get(k)
    and {
      u.owner != None implies u.owner == workload(kept.get(k)),
      match kept.get(k) {
        | None => not(u.told)
        | Some(e) => u.applied <= e.seq and (u.applied == e.seq implies (match e.want {
            | Bound(w) => u.owner == Some(w)
            | Free => u.owner == None
            | Release(_) => true
            | Reclaim(_) => true
          }))
      },
    }
  })

  /// Slots draining, stopping or about to drain never pass the budget.
  val budget_holds: bool = SLOTS.filter(k => {
    val u = units.get(k)
    or {
      u.phase.in(Set(Draining, Stopping)),
      pages.get(k).held != Quarantine and (match kept.get(k) {
        | Some(e) => is_release(e.want) and u.applied < e.seq
        | None => false
      }),
    }
  }).size() <= BUDGET

  /// Nothing is placed once its slots were quarantined too often under this
  /// admitter, until pardoned.
  val poison_refused: bool = ghost.placed_hits < POISON_BUDGET

  /// No slot adopts a workload while another slot's unit owns it. That no
  /// two entries keep it is one_slot_per_workload.
  val adopted_once: bool = not(ghost.adopted_twice)

  val no_command_before_told: bool =
    SLOTS.forall(k => units.get(k).told or ghost.commands.get(k) == 0)

  /// The numbers one incarnation takes only rise.
  val stale_tell_ignored: bool = SLOTS.forall(k => {
    val l = ghost.took.get(k)
    l.indices().forall(i => i == 0 or l.nth(i - 1) < l.nth(i))
  })

  /// A tally rises only on a row whose unit is quarantined owning that
  /// workload, so a number a unit kept after letting go is never the next
  /// workload's.
  val blamed_its_own: bool = not(ghost.misblamed)

  val safety: bool = and {
    one_slot_per_workload,
    units_follow_table,
    budget_holds,
    poison_refused,
    adopted_once,
    no_command_before_told,
    stale_tell_ignored,
    blamed_its_own,
  }

  // ---- witnesses ------------------------------------------------------------

  def replied(r: Reply): bool = match event {
    | Asked(x) => x.reply == r
    | _ => false
  }

  /// The admitter has seen a slot it assigned (its second entry) ready.
  val wReadyAfterAssign: bool = SLOTS.exists(k => match kept.get(k) {
    | Some(e) => and {
        e.seq > 1,
        e.want == Bound(1) or e.want == Bound(2) or e.want == Bound(3),
        counted(table.get(k), admitter.rows.get(k)) == Some(Ready),
      }
    | None => false
  })
  val wVacatedAfterRelease: bool = SLOTS.exists(k => match kept.get(k) {
    | Some(e) => is_release(e.want) and workload(table.get(k)) == None
    | None => false
  })
  val wReclaimed: bool = ghost.reclaimed
  /// Bound by its first entry, which only an adoption writes, and ready.
  val wAdoptedAfterReset: bool = ghost.readopted and SLOTS.exists(k =>
    units.get(k).phase == Ready and entry_of(kept.get(k)).seq == 1)
  val wRetoldAfterCrash: bool = ghost.retold
  val wRefusedPoisoned: bool = replied(Poisoned)
  val wRefusedBudget: bool = replied(OverBudget)
}
