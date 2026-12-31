/**
 * `root` over the harness image (root_image). The simulation, the traces and
 * the model checker run this module.
 */
module root_small {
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
}
