-module(chryso_slot_tree).
-moduledoc """
One slot's processes, `one_for_one`, registered as `chryso_slots:tree(K)`.

It starts empty. `chryso_slot_keeper` starts the slot's liveness controller
in it as a `temporary` child (`chryso_slots:live_child/2`): the operator
paces that controller's restarts, so its crashes never spend this tree's
intensity (3 in 10 s).

`init/1` first reaps a controller a killed tree left (`chryso_orphans`).
""".
-behaviour(supervisor).

-export([start_link/1, init/1]).

-doc "Start slot `K`'s tree.".
-spec start_link(K :: chryso_slots:slot()) -> supervisor:startlink_ret().
start_link(K) ->
    supervisor:start_link({local, chryso_slots:tree(K)}, ?MODULE, K).

-doc false.
-spec init(chryso_slots:slot()) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init(K) ->
    ok = chryso_orphans:reap([chryso_slots:name(K)]),
    {ok, {#{strategy => one_for_one, intensity => 3, period => 10}, []}}.
