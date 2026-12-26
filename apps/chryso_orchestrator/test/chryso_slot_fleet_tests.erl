-module(chryso_slot_fleet_tests).
-moduledoc """
The slot lifecycle end to end over the fake pool, on the split: a lifecycle
per slot (`chryso_slot_unit` on the engine), the admitter
(`chryso_pool_fleet`), the status process, the pool port, and the Root port
over `pool_root_bridge`, which turns START and STOP into the fake's row
moves. A workload is assigned, committed, started and ready with no other
help, then serves an echo through `chryso_dispatch`, and a fault (Root
holding the slot stopped) brings it back at a newer generation.

Restarts: a new admitter recalls its table and moves nothing (T5); a new
lifecycle, told its entry again, stops the old incarnation and readies a
newer generation (T2); with the table gone as after a BEAM restart, the
identity names the owner (R1).

| Planted defect | Caught by |
|---|---|
| the commit's CRC computed without the slot's class | an_assigned_workload_becomes_ready_and_serves |
| the adapter dropping a commit's answer | an_assigned_workload_becomes_ready_and_serves |
| a fault not backed off (the slot left ready) | a_fault_comes_back_at_a_newer_generation |
| the adapter dropping the drain notice (the slot never stops) | a_drain_waits_for_work_in_flight |
| the drain's word sent to the admitter, not the slot's lifecycle | a_drain_waits_for_work_in_flight |
| an abandon leaving work in flight unanswered | a_drain_past_its_deadline_is_fenced |
| a hang report sent to the admitter, not the slot's lifecycle | a_hung_worker_is_replaced |
| Root's row read without its lifetime count, so a quarantine is unnumbered (W70) | a_quarantine_poisons_its_workload |
| the admitter's table not kept | a_restarted_admitter_moves_nothing |
| a restarted lifecycle declared ready at its old generation | a_restarted_lifecycle_fences_and_readies |
| a new pool not adopting from the identity | a_new_pool_adopts_from_the_identity |
| the keeper and operator ahead of the slot trees in `chryso_pool_sup` | liveness_crashes_leave_workloads_alone |
""".
-include_lib("eunit/include/eunit.hrl").
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).

config() ->
    slot_split_rig:config().

%% The split with no dispatcher: the pool port, the Root port, the status
%% process, a lifecycle per slot and the admitter.
setup() ->
    setup(config()).

setup(Config) ->
    Pids = slot_split_rig:start(),
    [slot_split_rig:unit(K, 1, Config) || K <- [0, 1, 2]],
    _ = slot_split_rig:fleet(),
    _ = slot_split_rig:operator(Config),
    ok = slot_split_rig:heard(),
    Pids.

cleanup(Pids) ->
    kill(whereis(chryso_dispatch)),
    slot_split_rig:stop(Pids).

kill(P) -> slot_split_rig:kill(P).

until(F) -> until(F, 400).
until(_F, 0) ->
    timeout;
until(F, N) ->
    case F() of
        true ->
            ok;
        _ ->
            timer:sleep(10),
            until(F, N - 1)
    end.

phase(K) ->
    case chryso_slots:fleet() of
        #{K := #{phase := P}} -> P;
        _ -> unknown
    end.

gen(K) ->
    case chryso_slots:fleet() of
        #{K := #{gen := G}} -> G;
        _ -> unknown
    end.

owner(K) ->
    case chryso_slots:fleet() of
        #{K := #{owner := W}} -> W;
        _ -> unknown
    end.

fleet_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun an_assigned_workload_becomes_ready_and_serves/1,
        fun placement_and_refusals/1,
        fun a_release_drains_and_leaves_the_routes/1,
        fun a_fault_comes_back_at_a_newer_generation/1,
        fun a_restarted_admitter_moves_nothing/1,
        fun a_restarted_lifecycle_fences_and_readies/1,
        fun a_new_pool_adopts_from_the_identity/1
    ]}.

an_assigned_workload_becomes_ready_and_serves(_) ->
    Assigned = chryso_slots:assign(7, 0),
    Ready = until(fun() -> phase(0) =:= ready end),
    %% The dispatcher emits telemetry events (B6.11).
    {ok, _} = application:ensure_all_started(telemetry),
    {ok, D} = chryso_dispatch:start_link(#{
        slot_max => 13,
        keep => 8,
        burst => 64,
        window => 1000,
        max_pending => 16,
        drain_ms => 10,
        routes_ms => 20,
        routes => fun() -> chryso_slots:ready_routes([0, 0, 1]) end
    }),
    unlink(D),
    ok = until(fun() -> chryso_slots:ready_routes([0, 0, 1]) =/= [] end),
    ok = until(fun() -> routed(0) end),
    Echo = chryso_dispatch:submit(0, #{workload => 1, payload => <<"lifecycle">>}, 2000),
    Replay = chryso_slots:fleet_replay(),
    [
        ?_assertEqual({assigned, 0}, Assigned),
        ?_assertEqual(ok, Ready),
        ?_assertEqual({ok, <<"lifecycle">>}, Echo),
        ?_assertMatch(ok, replay_ok(Replay))
    ].

%% The decision log refolds to every logged decision.
replay_ok(match) -> ok;
replay_ok(Other) -> Other.

placement_and_refusals(_) ->
    A = chryso_slots:assign(1, 0),
    B = chryso_slots:assign(2, 0),
    C = chryso_slots:assign(3, 0),
    Again = chryso_slots:assign(1, 0),
    Other = chryso_slots:assign(1, 1),
    NotReady = chryso_slots:release(99),
    Reclaim = chryso_slots:reclaim(0),
    [
        ?_assertEqual({assigned, 0}, A),
        ?_assertEqual({assigned, 1}, B),
        ?_assertEqual({error, no_slot}, C),
        ?_assertEqual({assigned, 0}, Again),
        ?_assertEqual({error, conflict}, Other),
        ?_assertEqual({error, unknown_workload}, NotReady),
        ?_assertEqual({error, not_quarantined}, Reclaim)
    ].

a_release_drains_and_leaves_the_routes(_) ->
    {assigned, 2} = chryso_slots:assign(5, 1),
    ok = until(fun() -> phase(2) =:= ready end),
    Before = chryso_slots:ready_routes([0, 0, 1]),
    Released = chryso_slots:release(5),
    After = chryso_slots:ready_routes([0, 0, 1]),
    [
        ?_assertMatch([#{slot := 2, class := 1}], Before),
        ?_assertEqual({released, 2}, Released),
        ?_assertEqual(draining, phase(2)),
        ?_assertEqual([], After)
    ].

%% Root holding the slot stopped at its generation is a worker fault: the
%% slot backs off, then commits and starts a newer generation.
a_fault_comes_back_at_a_newer_generation(_) ->
    {assigned, 0} = chryso_slots:assign(9, 0),
    ok = until(fun() -> phase(0) =:= ready end),
    G0 = gen(0),
    ok = chryso_fake_pool:stop_row(0),
    Back = until(fun() -> phase(0) =:= ready andalso gen(0) > G0 end),
    [?_assertEqual(ok, Back), ?_assert(gen(0) > G0)].

%% The admitter killed while slot 0 runs workload 9, and a fresh one started:
%% it recalls its table, and the slot stays ready at its generation under
%% the same lifecycle process.
a_restarted_admitter_moves_nothing(_) ->
    {assigned, 0} = chryso_slots:assign(9, 0),
    ok = until(fun() -> phase(0) =:= ready end),
    Before = {gen(0), whereis(chryso_slots:life(0)), slot_split_rig:table()},
    kill(whereis(chryso_pool_fleet)),
    _ = slot_split_rig:fleet(),
    Again = chryso_slots:assign(9, 0),
    Other = chryso_slots:assign(4, 0),
    timer:sleep(100),
    After = {gen(0), whereis(chryso_slots:life(0)), maps:with([0], slot_split_rig:table())},
    [
        ?_assertEqual({assigned, 0}, Again),
        ?_assertEqual({assigned, 1}, Other),
        ?_assertEqual({ready, 9}, {phase(0), owner(0)}),
        ?_assertEqual(setelement(3, Before, maps:with([0], element(3, Before))), After)
    ].

%% Slot 0's lifecycle killed and started at a newer incarnation: the
%% admitter tells it its entry again, and it stops the incarnation it did
%% not start and readies a newer generation for the same owner.
a_restarted_lifecycle_fences_and_readies(_) ->
    {assigned, 0} = chryso_slots:assign(9, 0),
    {assigned, 1} = chryso_slots:assign(4, 0),
    ok = until(fun() -> phase(0) =:= ready andalso phase(1) =:= ready end),
    {G0, G1} = {gen(0), gen(1)},
    kill(whereis(chryso_slots:life(0))),
    _ = slot_split_rig:unit(0, 9),
    Back = until(fun() -> phase(0) =:= ready andalso gen(0) > G0 end),
    [
        ?_assertEqual(ok, Back),
        ?_assertEqual(9, owner(0)),
        ?_assertEqual({ready, G1, 4}, {phase(1), gen(1), owner(1)})
    ].

%% Every process gone and the table with it, as after a BEAM restart, while
%% Root still runs slot 0: the new pool learns the owner from the identity,
%% stops the old incarnation and readies a newer generation (law R1).
a_new_pool_adopts_from_the_identity(_) ->
    {assigned, 0} = chryso_slots:assign(9, 0),
    ok = until(fun() -> phase(0) =:= ready end),
    G0 = gen(0),
    [
        kill(whereis(N))
     || N <- [chryso_pool_operator, chryso_pool_fleet | [chryso_slots:life(K) || K <- [0, 1, 2]]]
    ],
    ok = pool_test_config:forget(),
    [slot_split_rig:unit(K, 9) || K <- [0, 1, 2]],
    _ = slot_split_rig:fleet(),
    _ = slot_split_rig:operator(),
    Back = until(fun() -> phase(0) =:= ready andalso gen(0) > G0 end),
    Again = chryso_slots:assign(9, 0),
    [
        ?_assertEqual(ok, Back),
        ?_assertEqual(9, owner(0)),
        ?_assertEqual({assigned, 0}, Again),
        ?_assertEqual([unassigned, unassigned], [phase(1), phase(2)])
    ].

%% --- hangs ------------------------------------------------------------------------

%% The whole pool tree, so a hang travels from the worker's page through its
%% controller, the keeper and the operator to the slot's lifecycle, with no
%% want given.
hang_setup() ->
    persistent_term:put({pool_root_bridge, child_base}, 6),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    {ok, _} = application:ensure_all_started(telemetry),
    {ok, Root} = chryso_root_port:start_link(pool_root_bridge),
    {ok, Pool} = chryso_pool_sup:start_link((config())#{
        round_ms => 40,
        round_deadline_ms => 30,
        hang_rounds => 3,
        grace_rounds => 0,
        degraded_percent => 50
    }),
    [unlink(P) || P <- [Root, Pool]],
    ok = until(fun chryso_fake_pool:held/0),
    [ok = chryso_fake_pool:stop_row(K) || K <- [0, 1, 2]],
    ok = slot_split_rig:heard(),
    {assigned, 0} = chryso_slots:assign(9, 0),
    ok = until(fun() -> phase(0) =:= ready end),
    [Root, Pool].

hang_cleanup([Root, Pool]) ->
    Ref = monitor(process, Pool),
    exit(Pool, shutdown),
    receive
        {'DOWN', Ref, process, Pool, _} -> ok
    end,
    kill(Root),
    ok = pool_test_config:forget(),
    chryso_fake_pool:stop().

hang_test_() ->
    {foreach, fun hang_setup/0, fun hang_cleanup/1, [
        fun a_hung_worker_is_replaced/1,
        fun a_quarantine_poisons_its_workload/1,
        fun a_busy_worker_is_left_alone/1,
        fun liveness_crashes_leave_workloads_alone/1
    ]}.

a_hung_worker_is_replaced(_) ->
    G0 = gen(0),
    ok = chryso_fake_pool:mode(0, stall),
    Back = until(fun() -> phase(0) =:= ready andalso gen(0) > G0 end),
    ?_assertEqual(ok, Back).

%% Spinning moves progress and answers rounds: 15 rounds change nothing.
a_busy_worker_is_left_alone(_) ->
    G0 = gen(0),
    ok = chryso_fake_pool:mode(0, spin),
    timer:sleep(600),
    ?_assertEqual({ready, G0}, {phase(0), gen(0)}).

%% A crash of the keeper, the operator or a slot controller leaves the slot
%% ready at its generation, under the same admitter and lifecycle processes.
liveness_crashes_leave_workloads_alone(_) ->
    G0 = gen(0),
    Kept = [whereis(chryso_pool_fleet), whereis(chryso_slots:life(0))],
    Names = [chryso_slot_keeper, chryso_pool_operator, chryso_slots:name(0)],
    Seen = [
        begin
            Old = whereis(Name),
            kill(Old),
            Back = until(fun() -> is_pid(whereis(Name)) andalso whereis(Name) =/= Old end),
            %% The lifecycle decides from a read, so one taken from here on
            %% shows whatever the crash made it do.
            ok = chryso_controller:scan(chryso_slots:life(0), 5000),
            Now = [whereis(chryso_pool_fleet), whereis(chryso_slots:life(0))],
            {Name, Back, phase(0), gen(0), Now =:= Kept}
        end
     || Name <- Names
    ],
    ?_assertEqual([{Name, ok, ready, G0, true} || Name <- Names], Seen).

%% Root quarantines slot 0 as often as the budget allows (2): each time the
%% reclaimed slot is free, the workload is placed again after the first,
%% refused after the second, and placed once pardoned (law P1).
a_quarantine_poisons_its_workload(_) ->
    Round = fun() ->
        Assigned = chryso_slots:assign(9, 0),
        ok = until(fun() -> phase(0) =:= ready end),
        ok = chryso_fake_pool:quarantine(0),
        ok = until(fun() -> phase(0) =:= quarantined end),
        Reclaimed = chryso_slots:reclaim(0),
        ok = until(fun() -> phase(0) =:= unassigned end),
        {Assigned, Reclaimed}
    end,
    Rounds = [Round(), Round()],
    Refused = chryso_slots:assign(9, 0),
    Other = chryso_slots:assign(4, 1),
    [
        ?_assertEqual([{{assigned, 0}, {reclaimed, 0}} || _ <- [1, 2]], Rounds),
        ?_assertEqual({error, poisoned}, Refused),
        ?_assertEqual({assigned, 2}, Other),
        ?_assertEqual(pardoned, chryso_slots:pardon(9)),
        ?_assertEqual({assigned, 0}, chryso_slots:assign(9, 0))
    ].

%% --- drains ------------------------------------------------------------------------

%% The split with the dispatcher, lifecycles whose drains time out after
%% `DrainMs`, and slot 0 ready. The port has no scan tick, so a worker in
%% `quiet` wake mode takes nothing until the test hints it.
drain_setup(DrainMs) ->
    Pids = setup((config())#{drain_deadline_ms => DrainMs}),
    %% The dispatcher emits telemetry events (B6.11).
    {ok, _} = application:ensure_all_started(telemetry),
    {ok, D} = chryso_dispatch:start_link(#{
        slot_max => 13,
        keep => 8,
        burst => 64,
        window => 1000,
        max_pending => 16,
        drain_ms => 10,
        routes_ms => 20,
        routes => fun() -> chryso_slots:ready_routes([0, 0, 1]) end
    }),
    unlink(D),
    {assigned, 0} = chryso_slots:assign(21, 0),
    ok = until(fun() -> phase(0) =:= ready end),
    ok = until(fun() -> chryso_slots:ready_routes([0, 0, 1]) =/= [] end),
    %% The dispatcher reads routes on its own tick: wait until it has taken
    %% one naming slot 0, so a submit is never refused for want of a route.
    ok = until(fun() -> routed(0) end),
    Pids.

routed(K) ->
    lists:any(
        fun
            ({{routes, Routes}, _}) -> lists:any(fun(#{slot := S}) -> S =:= K end, Routes);
            (_) -> false
        end,
        chryso_dispatch:decisions()
    ).

drain_test_() ->
    [
        {setup, fun() -> drain_setup(30000) end, fun cleanup/1,
            fun a_drain_waits_for_work_in_flight/1},
        {setup, fun() -> drain_setup(300) end, fun cleanup/1,
            fun a_drain_past_its_deadline_is_fenced/1}
    ].

%% An echo published but not yet taken; the slot released; the worker woken.
%% The echo answers ok before the slot is stopped, and the slot ends
%% unassigned with no owner.
a_drain_waits_for_work_in_flight(_) ->
    ok = chryso_fake_pool:wake_mode(0, quiet),
    Self = self(),
    Caller = spawn(fun() ->
        Self ! {echo, chryso_dispatch:submit(0, #{workload => 1, payload => <<"held">>}, 20000)}
    end),
    ok = until(fun() -> maps:get(0, maps:get(per_slot, chryso_dispatch:stats()), 0) =:= 1 end),
    Released = chryso_slots:release(21),
    Draining = phase(0),
    timer:sleep(100),
    G = gen(0),
    ok = chryso_fake_pool:wake_mode(0, normal),
    {Server, Req} = chryso_pool_port:hint_request(0, G),
    {_, _} = gen_server:call(Server, Req, 2000),
    Echo =
        receive
            {echo, A} -> A
        after 10000 -> timeout
        end,
    Done = until(fun() -> phase(0) =:= unassigned end),
    Owner = owner(0),
    _ = Caller,
    [
        ?_assertEqual({released, 0}, Released),
        ?_assertEqual(draining, Draining),
        ?_assertEqual({ok, <<"held">>}, Echo),
        ?_assertEqual(ok, Done),
        ?_assertEqual(none, Owner)
    ].

%% The same, but the worker is never woken: past the deadline the slot is
%% fenced, the echo answers unknown (never success), and the slot ends
%% unassigned.
a_drain_past_its_deadline_is_fenced(_) ->
    ok = chryso_fake_pool:wake_mode(0, quiet),
    Self = self(),
    _ = spawn(fun() ->
        Self ! {echo, chryso_dispatch:submit(0, #{workload => 1, payload => <<"lost">>}, 20000)}
    end),
    ok = until(fun() -> maps:get(0, maps:get(per_slot, chryso_dispatch:stats()), 0) =:= 1 end),
    {released, 0} = chryso_slots:release(21),
    Echo =
        receive
            {echo, A} -> A
        after 10000 -> timeout
        end,
    Done = until(fun() -> phase(0) =:= unassigned end),
    [?_assertEqual(unknown, Echo), ?_assertEqual(ok, Done)].
