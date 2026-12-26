-module(chryso_slot_tree).
-moduledoc """
One slot's processes, `one_for_one`, registered as `chryso_slots:tree(K)`.

- The slot's lifecycle (`chryso_slots:life_child/2`), `transient` and
  `significant`: this tree restarts it after a crash, each time at a higher
  incarnation, and four crashes in 10 s end the tree. A lifecycle that ends
  `normal` has vacated its slot (`chryso_slot_unit:done/1`), and the tree
  ends with it (`auto_shutdown`).
- The slot's liveness controller (`chryso_slots:live_child/2`), started by
  `chryso_slot_keeper` as a `temporary` child: the operator paces its
  restarts, so its crashes never spend this tree's intensity.

A tree that gives up takes both with it and logs a supervisor report with
`reason => reached_max_restart_intensity`. The keeper sees the controller
go, and the operator starts the tree again: after a backoff when it gave
up, and only once the slot is wanted when it vacated.

`init/1` first reaps what a killed tree left (`chryso_orphans`).
""".
-behaviour(supervisor).

-export([start_link/2, start_life/2, init/1]).

-doc "Start slot `K`'s tree; `Lives` holds every slot's lifecycle child.".
-spec start_link(Lives :: chryso_slot_tree_sup:lives(), K :: chryso_slots:slot()) ->
    supervisor:startlink_ret().
start_link(Lives, K) ->
    supervisor:start_link({local, chryso_slots:tree(K)}, ?MODULE, {maps:get(K, Lives), K}).

-doc """
Start slot `K`'s lifecycle from its engine `Spec`, at a fresh incarnation:
the number only rises within one BEAM, so a restarted lifecycle's rows
outrank the dead one's.
""".
-spec start_life(K :: chryso_slots:slot(), Spec :: chryso_controller:spec()) ->
    gen_statem:start_ret().
start_life(K, #{params := Params} = Spec) ->
    Inc = erlang:unique_integer([monotonic, positive]),
    chryso_controller:start_link(chryso_slots:life(K), Spec#{params := Params#{inc := Inc}}).

-doc false.
-spec init({supervisor:child_spec(), chryso_slots:slot()}) ->
    {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init({Life, K}) ->
    ok = chryso_orphans:reap([chryso_slots:life(K), chryso_slots:name(K)]),
    Flags = #{
        strategy => one_for_one,
        intensity => 3,
        period => 10,
        auto_shutdown => any_significant
    },
    {ok, {Flags, [Life]}}.
