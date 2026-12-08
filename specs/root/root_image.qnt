/**
 * The host harness's image (tests/host/root/suite_root_fallback.c), drivers
 * 0 to 3, the crasher (4) absent, the BEAM at 5, and two pool slots at 6
 * and 7. One place for the values root_small and root_test both bind, since
 * an instance's constant bindings are not exported with it.
 */
module root_image {
  pure val IMAGE_DRIVERS: Set[int] = Set(0, 1, 2, 3)
  pure val IMAGE_BEAM: int = 5
  pure val IMAGE_SLOTS: Set[int] = Set(6, 7)
  pure val IMAGE_CHILD_IDS: Set[int] = 0.to(8)
  pure val IMAGE_DRIVER_BUDGET: int = 3
  pure val IMAGE_BEAM_BUDGET: int = 2
  /// Below two of the budget choices, so a walk reaches the cap. The harness
  /// uses 64 (chryso_control_hard_budget_max), and the replays read it per trace.
  pure val IMAGE_HARD_MAX: int = 4
  pure val IMAGE_TOKENS: int = 4
  pure val IMAGE_REFILL_TICKS: int = 400
  pure val IMAGE_SLOT_FAULTS: int = 3
  pure val IMAGE_LEAK_TICKS: int = 1000
  pure val IMAGE_ABI: int = 1
  pure val IMAGE_CNTFRQ: int = 62500000
  /// Root's generation, which status.c fixes at 1 since Root is not
  /// restartable in this topology.
  pure val IMAGE_GENERATION: int = 1
  pure val IMAGE_BUDGET_CHOICES: Set[int] = Set(0, 1, 2, 3, 5, 70)
  pure val IMAGE_TICK_CHOICES: Set[int] = Set(50, 100, 400, 1000)
}
