/// Run tests for the fleet spec: the crash interleavings built step by step,
/// the algebra of repeated and reordered messages, and convergence.
module fleet_test {
  import basicSpells.* from "../vendor/choreo/spells/basicSpells"
  import fleet.* from "./fleet"

  pure val EMPTY: Page = page(Stopped, 1)

  action boot(a: Page, b: Page): bool = start_from(Map(0 -> a, 1 -> b))

  action idle: bool = all {
    units' = units,
    admitter' = admitter,
    kept' = kept,
    pages' = pages,
    net' = net,
    event' = event,
    ghost' = ghost,
  }

  /// The unit publishes and the admitter reads the row.
  action shown(k: Slot): bool =
    publish(k).then(deliver(Publish({ k: k, row: row_of(units.get(k), pages.get(k)) })))

  action receives(k: Slot): bool = {
    val e = entry_of(kept.get(k))
    deliver(Tell({ k: k, seq: e.seq, want: e.want }))
  }

  action hears(k: Slot): bool = tell(k).then(receives(k))

  /// One fair round of a slot: shown, told if due, one command if any.
  action round(k: Slot): bool = shown(k)
    .then(if (due(table.get(k), admitter.rows.get(k))) hears(k) else idle)
    .then(if (can_progress(units.get(k), pages.get(k)) and units.get(k).phase != Stopping)
            advance(k) else idle)
    .then(if (can_progress(units.get(k), pages.get(k))) advance(k) else idle)

  action ready(k: Slot): bool = round(k).then(shown(k)).expect(units.get(k).phase == Ready)

  def replied_with(r: Reply): bool = replied(r)
  def owner(k: Slot): Option[Workload] = units.get(k).owner

  def followed(k: Slot): bool = {
    val e = entry_of(kept.get(k))
    units.get(k).applied == e.seq and workload(table.get(k)) == owner(k)
  }

  action bothFree: bool = boot(EMPTY, EMPTY).then(round(0)).then(shown(0))
    .then(round(1)).then(shown(1))

  action bothReady: bool = bothFree
    .then(place(1)).then(ready(0))
    .then(place(2)).then(ready(1))

  /// A second release before the first one's row moves is refused.
  run twoReleasesTest = bothReady
    .then(release(1)).expect(replied_with(Released(0)))
    .then(release(2)).expect(replied_with(OverBudget))

  /// The admitter dies between placing and telling: the placing is kept.
  run crashBeforeTellTest = bothFree
    .then(place(1))
    .then(crash_a)
    .then(shown(1))
    .then(place(1)).expect(replied_with(Assigned(0)))
    .then(ready(0))
    .expect(owner(0) == Some(1) and owner(1) == None)

  /// The unit dies after applying a release and before saying so. Its worker
  /// still runs, so it is owned, drained and let go again.
  run crashAfterReleaseTest = bothReady
    .then(release(1)).then(hears(0))
    .then(crash_u(0))
    .then(place(1)).expect(replied_with(Assigned(0)))
    .then(round(0)).expect(units.get(0).phase == Ready)
    .then(round(0)).then(shown(0))
    .expect(owner(0) == None and workload(table.get(0)) == None)

  /// A release whose slot faults first waits, still counted, until ready.
  run releaseRacesFaultTest = bothReady
    .then(release(1))
    .then(fault(0))
    .then(shown(0)).then(hears(0))
    .expect(units.get(0).phase == Starting)
    .then(release(2)).expect(replied_with(OverBudget))
    .then(advance(0)).then(round(0)).then(shown(0))
    .expect(owner(0) == None)

  /// A quarantine ends a release that had not begun, and frees the budget.
  run quarantineEndsReleaseTest = bothReady
    .then(release(1)).then(quarantine(0))
    .then(shown(0)).then(hears(0)).then(shown(0))
    .expect(owner(0) == Some(1) and table.get(0) == Some({ seq: 3, want: Bound(1) }))
    .then(release(2)).expect(replied_with(Released(1)))

  /// A worker nobody owns is stopped only once its unit is told.
  run unownedStoppedTest = boot({ ...page(Live, 1), named: None }, EMPTY)
    .expect(not(can_progress(units.get(0), pages.get(0))))
    .then(round(0))
    .expect(pages.get(0).held == Stopped and owner(0) == None)

  /// Two slots name one workload: the first row read has it, in either order.
  run twoNamesLowTest = boot(page(Live, 3), page(Live, 3))
    .then(shown(0)).then(shown(1)).then(round(0)).then(round(1))
    .expect(owner(0) == Some(3) and owner(1) == None)
  run twoNamesHighTest = boot(page(Live, 3), page(Live, 3))
    .then(shown(1)).then(shown(0)).then(round(0)).then(round(1))
    .expect(owner(1) == Some(3) and owner(0) == None)

  /// An old tell after its slot was bound again: told twice, the second
  /// copy late.
  run staleTellTest = bothReady
    .then(release(1)).then(shown(0)).then(hears(0)).then(tell(0))
    .then(round(0)).then(shown(0))
    .then(place(3)).then(ready(0))
    .expect(net.contains(Tell({ k: 0, seq: 3, want: Release(1) })))
    .then(deliver(Tell({ k: 0, seq: 3, want: Release(1) })))
    .expect(owner(0) == Some(3) and units.get(0).phase == Ready)

  /// A release told twice: the second copy comes once the slot faulted and
  /// runs again, at the applied number, and changes nothing.
  run toldTwiceTest = bothReady
    .then(release(1)).then(hears(0))
    .then(tell(0))
    .then(fault(0)).then(advance(0))
    .then(receives(0))
    .expect(owner(0) == Some(1) and units.get(0).phase == Ready)

  /// A quarantine is blamed once, however often its unit dies, and the
  /// workload is refused until pardoned.
  run poisonedTest = bothFree
    .then(place(1)).then(ready(0))
    .then(quarantine(0)).then(shown(0))
    .then(crash_u(0)).then(shown(0)).then(hears(0)).then(shown(0))
    .expect(admitter.poison.get(1) == 1)
    .then(reclaim(0)).then(round(0)).then(shown(0))
    .then(place(1)).expect(replied_with(Poisoned))
    .then(pardon(1))
    .then(place(1)).expect(replied_with(Assigned(0)))

  /// A unit that let go keeps its quarantine's number. A restarted admitter
  /// reads it under the next workload's entry and blames nobody.
  run blameStaysTest = bothFree
    .then(place(1)).then(ready(0))
    .then(quarantine(0)).then(shown(0))
    .expect(admitter.poison.get(1) == 1)
    .then(reclaim(0)).then(hears(0)).then(shown(0))
    .then(place(2)).expect(replied_with(Assigned(0)))
    .then(crash_a)
    .then(shown(0))
    .expect(units.get(0).quarantines == 1 and admitter.poison.get(2) == 0)
    .then(ready(0))
    .expect(owner(0) == Some(2) and not(ghost.misblamed))

  /// A reset leaves the pages, and the identity gives the workload back.
  run adoptedTest = bothReady
    .then(reset)
    .then(ready(0)).then(ready(1))
    .expect(owner(0) == Some(1) and owner(1) == Some(2))

  /// S3: from wherever a walk stops, eight fair rounds leave each slot told
  /// and owning what its entry names. Nothing in `safety` asks for this.
  run convergesTest = init
    .then(40.reps(_ => step))
    .then(8.reps(_ => round(0).then(round(1))))
    .then(shown(0)).then(shown(1))
    .expect(followed(0) and followed(1))

  // ---- repeated and reordered messages ---------------------------------------

  pure def reads(a: Admitter, ks: Slot -> Option[Entry], m: Msg): Admitter = match m {
    | Publish(x) => receive(a, ks, x.k, x.row)
    | Tell(_) => a
  }

  def repeats(m: Msg): bool = match m {
    | Tell(x) => {
        val p = pages.get(x.k)
        val once = take(units.get(x.k), p, x.seq, x.want)
        take(once, p, x.seq, x.want) == once
      }
    | Publish(_) => {
        val once = reads(admitter, kept, m)
        reads(once, kept, m) == once
      }
  }

  def commute(m: Msg, n: Msg): bool =
    reads(reads(admitter, kept, m), kept, n) == reads(reads(admitter, kept, n), kept, m)

  /// The workload a first row would adopt.
  def claims(m: Msg): Option[Workload] = match m {
    | Tell(_) => None
    | Publish(x) => if (table.get(x.k) == None) x.row.names else None
  }

  /// The workload a row's slot is kept for, or would adopt.
  def concerns(m: Msg): Option[Workload] = match m {
    | Tell(_) => None
    | Publish(x) => if (table.get(x.k) == None) x.row.names else workload(table.get(x.k))
  }

  /// A first row names a workload the other row's slot also concerns.
  def compete(m: Msg, n: Msg): bool = or {
    claims(m) != None and claims(m) == concerns(n),
    claims(n) != None and claims(n) == concerns(m),
  }

  /// Taking a message twice is taking it once.
  run repeatsTest = init
    .then(30.reps(_ => step))
    .then(publish(0)).then(publish(1))
    .expect(net.forall(m => repeats(m)))

  /// Rows of different slots commute unless they compete for a workload.
  run rowsCommuteTest = init
    .then(30.reps(_ => step))
    .then(publish(0)).then(publish(1))
    .expect(net.forall(m => net.forall(n => compete(m, n) or commute(m, n))))

  /// And there the order is seen: two first rows.
  run rowsCompeteTest = boot(page(Live, 3), page(Live, 3))
    .then(publish(0)).then(publish(1))
    .expect(net.exists(m => net.exists(n => compete(m, n) and not(commute(m, n)))))

  /// Slot 0 ran workload 3 and was released; slot 1's identity names it too.
  action drained: bool = boot(page(Live, 3), page(Live, 3))
    .then(round(0)).then(round(0))
    .expect(owner(0) == Some(3) and table.get(1) == None)
    .then(release(3)).then(hears(0))
    .then(advance(0)).then(advance(0))
    .expect(units.get(0).phase == Unassigned)

  /// A row that ends an entry against a first row (W60): the order is seen.
  run settleRacesAdoptionTest = drained
    .then(publish(0)).then(publish(1))
    .expect(net.exists(m => net.exists(n => compete(m, n) and not(commute(m, n)))))
  run settledFirstTest = drained
    .then(shown(0)).then(shown(1)).then(round(1))
    .expect(owner(1) == Some(3))
  run adoptionFirstTest = drained
    .then(shown(1)).then(shown(0)).then(round(1)).then(round(1))
    .expect(owner(1) == None)
}
