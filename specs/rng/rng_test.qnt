/// Run tests for the DRBG key's life: the boot orders rng_init takes, and the
/// edges a random walk reaches rarely.
module rng_test {
  import rng.* from "./rng"

  pure def good(s: Source): Report = { source: s, healthy: true, len: CAPACITY }
  pure def sick(s: Source): Report = { source: s, healthy: false, len: 0 }

  def took(r: Result, n: int): bool = match last {
    | Take(t) => t.result == r and t.granted == n
    | _ => false
  }

  /// RETRY, INTERVAL and MAX_REQUEST keep the order `take` relies on.
  run policyTest = init.then(all {
    MAX_REQUEST <= RETRY,
    CHARGE <= MAX_REQUEST,
    RETRY <= INTERVAL,
    MIN_SEED <= CAPACITY,
    request(0),
  })

  run healthyBootTest = init
    .then(report(good(Jitter)))
    .expect(rng.quality == Healthy and rng.until == INTERVAL)
    .then(request(MAX_REQUEST + 1)).expect(took(Ok, MAX_REQUEST))

  /// Jitter fails its health tests, the fallback seeds, a later jitter heals.
  run degradedThenHealedTest = init
    .then(report(sick(Jitter)))
    .then(report(good(Fallback)))
    .expect(rng.quality == Degraded and rng.until == RETRY)
    .then((RETRY / CHARGE).reps(_ => request(1)))
    .then(request(1)).expect(took(ReseedDue, 0))
    .then(report(good(Jitter)))
    .expect(rng.quality == Healthy and rng.source == Jitter)
    .then(request(1)).expect(took(Ok, 1))

  /// Neither provider yields a seed, so nothing is ever granted.
  run noSeedTest = init
    .then(report(sick(Jitter)))
    .then(report({ source: Fallback, healthy: true, len: 0 }))
    .expect(rng.quality == Unseeded)
    .then(request(1)).expect(took(NotSeeded, 0))
    .then(request(0)).expect(took(NotSeeded, 0))

  run intervalTest = init
    .then(report(good(Jitter)))
    .then((INTERVAL / MAX_REQUEST).reps(_ => request(MAX_REQUEST)))
    .expect(rng.until == 0 and spent == INTERVAL)
    .then(request(1)).expect(took(ReseedDue, 0))

  /// A fallback after a healthy seed adds entropy and lowers nothing.
  run fallbackNeverLowersTest = init
    .then(report(good(Jitter)))
    .then(report(good(Fallback)))
    .expect(rng.quality == Healthy and rng.source == Jitter and rng.accepted == 2)

  run restartTest = init
    .then(report(good(Jitter)))
    .then(request(1))
    .then(restart).expect(rng == FRESH)
    .then(request(1)).expect(took(NotSeeded, 0))
}
