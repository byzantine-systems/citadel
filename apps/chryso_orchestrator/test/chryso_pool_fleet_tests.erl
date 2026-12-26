-module(chryso_pool_fleet_tests).
-moduledoc """
`chryso_pool_fleet` over the fake pool (`slot_split_rig`), a lifecycle per
slot: what `admit/1` waits for, and that each wait ends.

- **Heard**: a refusal made while a slot with a running lifecycle is
  unheard is asked again once it is heard, so the first assign after a
  start is placed, on the lowest slot its reading shows free, which need
  not be the class's lowest (W69). With every slot heard a refusal waits
  for nothing, a
  slot with no lifecycle is not waited for, and a lifecycle held for good
  delays the refusal by the bound and no more.
- **Fresh**: an admission is decided on rows read after the call, by an
  admitter that reads at no other time.
- **Visible**: when an admission returns, its slot's published row has
  applied it; with the lifecycle held it returns after 2 s all the same. A
  vacated slot's lifecycle is started and told by the call itself.
- **The start waits for nobody**, lifecycles held or not (W68).

| Planted defect | Caught by |
|---|---|
| a refusal never asked again | the_first_assign_waits_for_its_slot |
| who is unheard read after the refusal (W68's first fix) | the_first_assign_after_a_start_is_placed |
| a refusal asked again at once, not when heard | the_first_assign_waits_for_its_slot |
| a slot with no lifecycle waited for | a_slot_with_no_lifecycle_is_not_waited_for |
| a refusal that waits with every slot heard | a_refusal_waits_for_nothing |
| a wait that gives up 20 s late | a_held_lifecycle_delays_no_refusal_past_the_bound, a_held_lifecycle_delays_no_answer_past_the_bound |
| an intent with no read before it | an_admission_reads_first, an_admission_is_visible |
| an admission that returns before its row | an_admission_is_visible, a_held_lifecycle_delays_no_answer_past_the_bound |
| who has a lifecycle read after the rows (W79) | the_first_assign_after_a_start_is_placed |
| the operator not asked to read | an_assign_to_a_vacated_slot_is_visible |
| the admitter not asked to read again | an_assign_to_a_vacated_slot_is_visible |
| an admission that waits ten times its bound | a_held_lifecycle_delays_no_answer_past_the_bound |
| a start that waits for the slots (the design before W68) | `chryso_slots_tests:a_crash_looping_pool_stops_the_tree`, observed |
""".
-include_lib("eunit/include/eunit.hrl").
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-import(slot_split_rig, [until/1, row/1, kill/1, table/0]).

setup() ->
    Pids = slot_split_rig:start(),
    [slot_split_rig:unit(K, 1) || K <- [0, 1, 2]],
    _ = slot_split_rig:operator(),
    Pids.

%% An admitter that reads at its start and when asked, never by its clock.
quiet() ->
    Spec = chryso_slots:admit_spec(slot_split_rig:config()),
    slot_split_rig:fleet(Spec#{resync_ms := 600000}).

fleet_test_() ->
    {foreach, fun setup/0, fun slot_split_rig:stop/1, [
        fun the_start_waits_for_nobody/1,
        fun the_first_assign_waits_for_its_slot/1,
        fun a_slot_with_no_lifecycle_is_not_waited_for/1,
        fun an_admission_reads_first/1,
        fun an_admission_is_visible/1,
        fun a_held_lifecycle_delays_no_answer_past_the_bound/1,
        fun an_assign_to_a_vacated_slot_is_visible/1,
        fun a_restarted_admitter_hears_at_once/1,
        fun a_refusal_waits_for_nothing/1
    ]}.

held_test_() ->
    {timeout, 30,
        {setup, fun setup/0, fun slot_split_rig:stop/1,
            fun a_held_lifecycle_delays_no_refusal_past_the_bound/1}}.

%% Fifteen fresh pools under their supervisor, each asked as soon as it is
%% up: the lifecycles are being heard while the assign is decided, and every
%% one is placed on a slot of its class (W69: not always the lowest).
first_assign_test_() ->
    {timeout, 60, fun the_first_assign_after_a_start_is_placed/0}.

the_first_assign_after_a_start_is_placed() ->
    Replies = [fresh_pool_assign() || _ <- lists:seq(1, 15)],
    ?assertEqual([], [R || R <- Replies, R =/= {assigned, 0}, R =/= {assigned, 1}]).

fresh_pool_assign() ->
    persistent_term:put({pool_root_bridge, child_base}, 6),
    {ok, _} = chryso_fake_pool:start(#{classes => [0, 0, 1], child_base => 6}),
    {ok, _} = application:ensure_all_started(telemetry),
    {ok, Root} = chryso_root_port:start_link(pool_root_bridge),
    {ok, Pool} = chryso_pool_sup:start_link(slot_split_rig:config()),
    [unlink(P) || P <- [Root, Pool]],
    try
        ok = until(fun chryso_fake_pool:held/0),
        [ok = chryso_fake_pool:stop_row(K) || K <- [0, 1, 2]],
        chryso_pool_fleet:admit({assign, 9, 0})
    after
        Ref = monitor(process, Pool),
        exit(Pool, shutdown),
        receive
            {'DOWN', Ref, process, Pool, _} -> ok
        end,
        kill(Root),
        _ = persistent_term:erase({chryso_dispatch, handle}),
        ok = pool_test_config:forget(),
        ok = chryso_fake_pool:stop()
    end.

the_start_waits_for_nobody(_) ->
    Holders = [hold(chryso_slots:life(K)) || K <- [0, 1, 2]],
    {Micros, Fleet} = timer:tc(fun slot_split_rig:fleet/0),
    [H ! release || H <- Holders],
    [?_assert(is_pid(Fleet)), ?_assertMatch(M when M < 500000, Micros)].

%% Slot 2, the one large slot, is held for 150 ms from before the admitter
%% starts, so its row cannot apply the first entry. The assign is refused,
%% waits for the slot and is placed: no settling by the caller.
the_first_assign_waits_for_its_slot(_) ->
    Holder = hold(chryso_slots:life(2)),
    _ = quiet(),
    {ok, _} = timer:send_after(150, Holder, release),
    {Micros, Large} = timer:tc(fun() -> chryso_pool_fleet:admit({assign, 5, 1}) end),
    Row = row(2),
    [
        ?_assertEqual({assigned, 2}, Large),
        ?_assertMatch(M when M >= 100000, Micros),
        ?_assertMatch(M when M < 4000000, Micros),
        ?_assertMatch(#{applied := 2, owner := 5}, Row)
    ].

%% Slot 2's lifecycle is gone: no row, never free, and nothing to wait for.
a_slot_with_no_lifecycle_is_not_waited_for(_) ->
    kill(whereis(chryso_slots:life(2))),
    _ = quiet(),
    ok = until(fun() -> row(2) =:= none end),
    {Micros, Large} = timer:tc(fun() -> chryso_pool_fleet:admit({assign, 5, 1}) end),
    Small = chryso_pool_fleet:admit({assign, 7, 0}),
    [
        ?_assertEqual({error, no_slot}, Large),
        ?_assertMatch(M when M < 1000000, Micros),
        ?_assertEqual({assigned, 0}, Small)
    ].

%% Slot 2 is held for good: the refusal comes at the bound, as it was.
a_held_lifecycle_delays_no_refusal_past_the_bound(_) ->
    Holder = hold(chryso_slots:life(2)),
    _ = quiet(),
    {Micros, Large} = timer:tc(fun() -> chryso_pool_fleet:admit({assign, 5, 1}) end),
    Holder ! release,
    [
        ?_assertEqual({error, no_slot}, Large),
        ?_assertMatch(M when M >= 5000000, Micros),
        ?_assertMatch(M when M < 9000000, Micros)
    ].

%% The release needs the slot's ready row: an admitter deciding on its last
%% reading, taken before the slot started, refuses it `not_ready`.
an_admission_reads_first(_) ->
    _ = quiet(),
    %% A quiet admitter tells at this call's read, so either small slot may
    %% be the first heard (W69).
    {assigned, K} = chryso_pool_fleet:admit({assign, 7, 0}),
    ok = until(fun() -> chryso_slot_status:routes() =/= [] end),
    Released = chryso_pool_fleet:admit({release, 7}),
    [
        ?_assert(lists:member(K, [0, 1])),
        ?_assertEqual({released, K}, Released),
        ?_assertMatch(#{applied := 3, phase := draining}, row(K))
    ].

%% Workload 7 ready on slot 0, whose lifecycle is then held for 150 ms. The
%% admission waits for it, and its row shows the release the moment the call
%% returns. An owned slot: a free one has no lifecycle to hold.
an_admission_is_visible(_) ->
    ok = owned(),
    Holder = hold(chryso_slots:life(0)),
    {ok, _} = timer:send_after(150, Holder, release),
    {Micros, Released} = timer:tc(fun() -> chryso_pool_fleet:admit({release, 7}) end),
    After = {row(0), chryso_slot_status:routes()},
    [
        ?_assertEqual({released, 0}, Released),
        ?_assertMatch(M when M >= 100000, Micros),
        ?_assertMatch({#{applied := 3, phase := draining}, []}, After)
    ].

%% The lifecycle is held past the bound: the answer comes at the bound, and
%% the lifecycle applies it once it runs.
a_held_lifecycle_delays_no_answer_past_the_bound(_) ->
    ok = owned(),
    Holder = hold(chryso_slots:life(0)),
    {Micros, Released} = timer:tc(fun() -> chryso_pool_fleet:admit({release, 7}) end),
    Held = row(0),
    Holder ! release,
    Applied = until(fun() -> maps:get(applied, row(0)) =:= 3 end),
    [
        ?_assertEqual({released, 0}, Released),
        ?_assertMatch(M when M >= 2000000, Micros),
        ?_assertMatch(M when M < 4000000, Micros),
        ?_assertMatch(#{applied := 2, phase := ready}, Held),
        ?_assertEqual(ok, Applied)
    ].

%% Every slot vacated, and neither the operator nor the admitter reads by
%% its clock: the assign itself has the slot's lifecycle started and told.
an_assign_to_a_vacated_slot_is_visible(_) ->
    kill(whereis(chryso_pool_operator)),
    _ = slot_split_rig:operator(slot_split_rig:config(), 600000),
    _ = slot_split_rig:fleet(),
    ok = until(fun() -> lists:all(fun vacated/1, [0, 1, 2]) end),
    kill(whereis(chryso_pool_fleet)),
    _ = quiet(),
    {Micros, Assigned} = timer:tc(fun() -> chryso_pool_fleet:admit({assign, 7, 0}) end),
    Row = row(0),
    [
        ?_assertEqual({assigned, 0}, Assigned),
        ?_assertMatch(M when M < 1000000, Micros),
        ?_assertMatch(#{inc := 2, applied := 2, owner := 7, vacated := false}, Row),
        ?_assert(vacated(1)),
        ?_assert(vacated(2))
    ].

%% Slot `K`'s last row says so, and its lifecycle is gone.
vacated(K) ->
    whereis(chryso_slots:life(K)) =:= undefined andalso
        case row(K) of
            #{vacated := V} -> V;
            none -> false
        end.

%% Workload 7 ready on slot 0.
owned() ->
    _ = slot_split_rig:fleet(),
    ok = slot_split_rig:settled(),
    {assigned, 0} = chryso_pool_fleet:admit({assign, 7, 0}),
    until(fun() -> chryso_slot_status:routes() =/= [] end).

%% A killed admitter's successor recalls its table, finds every row applied
%% and answers at once (Q5: it tells nobody).
a_restarted_admitter_hears_at_once(_) ->
    _ = slot_split_rig:fleet(),
    ok = slot_split_rig:heard(),
    {assigned, 0} = chryso_pool_fleet:admit({assign, 9, 0}),
    ok = until(fun() -> chryso_slot_status:routes() =/= [] end),
    Before = {table(), [maps:remove(n, row(K)) || K <- [0, 1, 2]]},
    kill(whereis(chryso_pool_fleet)),
    _ = slot_split_rig:fleet(),
    {Micros, Replies} = timer:tc(fun() ->
        [chryso_pool_fleet:admit(I) || I <- [{assign, 9, 0}, {assign, 5, 7}]]
    end),
    After = {table(), [maps:remove(n, row(K)) || K <- [0, 1, 2]]},
    [
        ?_assertEqual([{assigned, 0}, {error, no_slot}], Replies),
        ?_assertMatch(M when M < 1000000, Micros),
        ?_assertEqual(Before, After)
    ].

a_refusal_waits_for_nothing(_) ->
    _ = slot_split_rig:fleet(),
    ok = slot_split_rig:settled(),
    {Micros, Replies} = timer:tc(fun() ->
        [
            chryso_pool_fleet:admit(I)
         || I <- [{release, 99}, {reclaim, 0}, {pardon, 9}, {assign, 1, 7}, nonsense]
        ]
    end),
    [
        ?_assertEqual(
            [
                {error, unknown_workload},
                {error, not_quarantined},
                pardoned,
                {error, no_slot},
                {error, bad_intent}
            ],
            Replies
        ),
        ?_assertMatch(M when M < 1000000, Micros)
    ].

%% Suspend the process registered as `Name` until this holder is told
%% `release`. The one process that suspends is the one that may resume.
hold(Name) ->
    Self = self(),
    Pid = whereis(Name),
    true = is_pid(Pid),
    Holder = spawn(fun() ->
        true = erlang:suspend_process(Pid),
        Self ! {held, self()},
        receive
            release -> true = erlang:resume_process(Pid)
        end
    end),
    receive
        {held, Holder} -> Holder
    end.
