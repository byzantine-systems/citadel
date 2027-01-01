/**
 * When beam_server's DRBG key may answer and when it must reseed. Entropy is
 * abstract. `last` holds each step's input and answer, which
 * suite_rng_quint replays through the C.
 *
 * | Spec    | C (src/pd/beam/security/rng_state.h) |
 * |---------|--------------------------------------|
 * | judge   | rng_judge                            |
 * | absorb  | rng_state_absorb                     |
 * | take    | rng_state_take                       |
 * | FRESH   | a zero-initialised rng_state         |
 *
 * `until` is the charge left before a reseed attempt. A request is charged its
 * length, at least CHARGE. RETRY >= MAX_REQUEST, so one attempt always lets it
 * through.
 *
 * | Law                      | Planted defect that it kills             |
 * |--------------------------|------------------------------------------|
 * | noOutputBeforeSeed       | an unseeded take is granted              |
 * | refusalHasNoEffect       | a refused take still spends its charge   |
 * | qualityJoins             | the newest source replaces the quality   |
 * | rejectedKeepsKey         | a rejected report counts as a new key    |
 * | attemptWithinInterval    | the due test is off by the request       |
 * | weakRetriesSooner        | a rejected report waits a whole interval |
 * | requestsBounded          | a request is granted whole               |
 * | incarnationStartsFresh   | a restart keeps the old state            |
 */
module rng {
  // The policy, in small units. C takes it as a parameter.
  pure val INTERVAL: int = 16
  pure val RETRY: int = 8
  pure val MAX_REQUEST: int = 4
  pure val CHARGE: int = 2
  pure val MIN_SEED: int = 2
  pure val CAPACITY: int = 4

  type Source = NoSource | Jitter | Fallback
  type Quality = Unseeded | Degraded | Healthy
  type Verdict = Accepted | Overrun | Unhealthy | Empty | Short
  type Result = Ok | NotSeeded | ReseedDue

  /// What a provider says it did: `len` bytes, and whether they passed its
  /// own health tests.
  type Report = { source: Source, healthy: bool, len: int }

  type Rng = {
    quality: Quality,
    source: Source,
    until: int,
    accepted: int,
    overrun: int,
    unhealthy: int,
    empty: int,
    short: int,
    requests: int,
    bytes: int,
  }

  type Policy = {
    interval: int, retry: int, max_request: int,
    charge: int, min_seed: int, capacity: int,
  }

  type Event =
    | Boot(Policy)
    | Absorb({ report: Report, verdict: Verdict, before: Rng })
    | Take({ len: int, result: Result, granted: int, before: Rng })
    | Restart

  pure val POLICY: Policy = {
    interval: INTERVAL, retry: RETRY, max_request: MAX_REQUEST,
    charge: CHARGE, min_seed: MIN_SEED, capacity: CAPACITY,
  }

  pure val FRESH: Rng = {
    quality: Unseeded, source: NoSource, until: 0,
    accepted: 0, overrun: 0, unhealthy: 0, empty: 0, short: 0,
    requests: 0, bytes: 0,
  }

  pure def lesser(a: int, b: int): int = if (a < b) a else b
  pure def greater(a: int, b: int): int = if (a > b) a else b

  pure def rank(q: Quality): int = match q {
    | Unseeded => 0
    | Degraded => 1
    | Healthy => 2
  }

  pure def join(a: Quality, b: Quality): Quality = if (rank(a) >= rank(b)) a else b

  /// The best quality a source can give.
  pure def strength(s: Source): Quality = match s {
    | NoSource => Unseeded
    | Jitter => Healthy
    | Fallback => Degraded
  }

  /// An overrun outranks every other verdict, since the provider wrote past
  /// its buffer whatever else it says.
  pure def judge(r: Report): Verdict =
    if (r.len > CAPACITY) Overrun
    else if (not(r.healthy)) Unhealthy
    else if (r.len == 0) Empty
    else if (r.len < MIN_SEED) Short
    else Accepted

  pure def tallied(s: Rng, v: Verdict): Rng = match v {
    | Accepted => { ...s, accepted: s.accepted + 1 }
    | Overrun => { ...s, overrun: s.overrun + 1 }
    | Unhealthy => { ...s, unhealthy: s.unhealthy + 1 }
    | Empty => { ...s, empty: s.empty + 1 }
    | Short => { ...s, short: s.short + 1 }
  }

  /// Seeding and reseeding are one operation. Only an accepted report touches
  /// the key. A rejected one before any seed leaves nothing to retry for.
  pure def absorb(s: Rng, r: Report): Rng = {
    val v = judge(r)
    val t = tallied(s, v)
    if (v == Accepted) {
      ...t,
      quality: join(s.quality, strength(r.source)),
      source: if (rank(strength(r.source)) >= rank(s.quality)) r.source else s.source,
      until: if (strength(r.source) == Healthy) INTERVAL else RETRY,
    }
    else if (s.quality == Unseeded) t
    else { ...t, until: RETRY }
  }

  pure def charged(n: int): int = greater(n, CHARGE)

  pure def take(s: Rng, len: int): { rng: Rng, result: Result, granted: int } = {
    val n = lesser(len, MAX_REQUEST)
    if (s.quality == Unseeded) { rng: s, result: NotSeeded, granted: 0 }
    else if (n == 0) { rng: s, result: Ok, granted: 0 }
    else if (s.until < charged(n)) { rng: s, result: ReseedDue, granted: 0 }
    else {
      rng: {
        ...s,
        until: s.until - charged(n),
        requests: s.requests + 1,
        bytes: s.bytes + n,
      },
      result: Ok,
      granted: n,
    }
  }

  var rng: Rng
  var last: Event
  /// Charge granted since the last report, and whether that report left the
  /// key both healthy and fresh. Kept apart from the state it judges.
  var spent: int
  var strong: bool

  action init: bool = all {
    rng' = FRESH,
    last' = Boot(POLICY),
    spent' = 0,
    strong' = false,
  }

  action report(r: Report): bool = all {
    rng' = absorb(rng, r),
    last' = Absorb({ report: r, verdict: judge(r), before: rng }),
    spent' = 0,
    strong' = and { judge(r) == Accepted, r.source == Jitter },
  }

  action request(len: int): bool = {
    val t = take(rng, len)
    all {
      rng' = t.rng,
      last' = Take({ len: len, result: t.result, granted: t.granted, before: rng }),
      spent' = if (t.granted > 0) spent + charged(t.granted) else spent,
      strong' = strong,
    }
  }

  /// A BEAM restart. The writable segment is restored before any C runs.
  action restart: bool = all {
    rng' = FRESH,
    last' = Restart,
    spent' = 0,
    strong' = false,
  }

  action some_report: bool = {
    nondet source = Set(Jitter, Fallback).oneOf()
    nondet healthy = Set(true, false).oneOf()
    nondet len = 0.to(CAPACITY + 1).oneOf()
    report({ source: source, healthy: healthy, len: len })
  }

  action some_request: bool = {
    nondet len = 0.to(MAX_REQUEST + 2).oneOf()
    request(len)
  }

  /// Requests outweigh reports, so a walk drains `until`, and a restart is
  /// one draw in a dozen of the rare branch.
  action step: bool = any {
    some_request,
    some_request,
    some_request,
    some_request,
    some_request,
    some_report,
    {
      nondet pick = 1.to(12).oneOf()
      if (pick == 1) restart else some_request
    },
  }

  // ---- laws -----------------------------------------------------------------

  val noOutputBeforeSeed: bool = match last {
    | Take(t) => t.granted > 0 implies t.before.quality != Unseeded
    | _ => true
  }

  val refusalHasNoEffect: bool = match last {
    | Take(t) => t.result != Ok implies (rng == t.before and t.granted == 0)
    | _ => true
  }

  val qualityJoins: bool = match last {
    | Absorb(a) => rank(rng.quality) == greater(rank(a.before.quality),
        if (a.verdict == Accepted) rank(strength(a.report.source)) else 0)
    | _ => true
  }

  val rejectedKeepsKey: bool = match last {
    | Absorb(a) => a.verdict != Accepted implies and {
        rng.accepted == a.before.accepted,
        rng.quality == a.before.quality,
        rng.source == a.before.source,
      }
    | _ => true
  }

  val attemptWithinInterval: bool = spent <= INTERVAL

  val weakRetriesSooner: bool = not(strong) implies spent <= RETRY

  val requestsBounded: bool = match last {
    | Take(t) => t.granted <= MAX_REQUEST
    | _ => true
  }

  val incarnationStartsFresh: bool = match last {
    | Restart => and { rng.quality == Unseeded, rng.until == 0, rng.accepted == 0 }
    | _ => true
  }

  val safety: bool = and {
    noOutputBeforeSeed,
    refusalHasNoEffect,
    qualityJoins,
    rejectedKeepsKey,
    attemptWithinInterval,
    weakRetriesSooner,
    requestsBounded,
    incarnationStartsFresh,
  }

  // ---- witnesses ------------------------------------------------------------

  def answered(r: Result): bool = match last {
    | Take(t) => t.result == r
    | _ => false
  }

  def judged(v: Verdict): bool = match last {
    | Absorb(a) => a.verdict == v
    | _ => false
  }

  val wGranted: bool = answered(Ok) and rng.bytes > 0
  val wNotSeeded: bool = answered(NotSeeded)
  val wReseedDue: bool = answered(ReseedDue)
  val wOverrun: bool = judged(Overrun)
  val wUnhealthy: bool = judged(Unhealthy)
  val wEmpty: bool = judged(Empty)
  val wShort: bool = judged(Short)
  val wDegraded: bool = rng.quality == Degraded
  val wShortRead: bool = match last {
    | Take(t) => t.result == Ok and t.granted < t.len
    | _ => false
  }
  val wRaised: bool = match last {
    | Absorb(a) => a.before.quality == Degraded and rng.quality == Healthy
    | _ => false
  }
  /// The old key keeps serving after a failed reseed.
  val wServesAfterFailure: bool = match last {
    | Take(t) => t.granted > 0 and rng.quality == Healthy and not(strong)
    | _ => false
  }
  val wIntervalSpent: bool = spent == INTERVAL
}
