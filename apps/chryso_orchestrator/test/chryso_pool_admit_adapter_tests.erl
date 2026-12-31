-module(chryso_pool_admit_adapter_tests).
-moduledoc """
The admitter as a process: `chryso_pool_admit` on the engine through
`chryso_pool_admit_adapter`, with a lifecycle per slot, over the fake pool
(`slot_split_rig`). The pool's API reaches it under the fleet's name.

| Planted defect | Caught by |
|---|---|
| a tell cast to the liveness controller's name | effects, and the fixture's setup (no unit applies) |
| a tell cast bare, outside the engine's `{event, _}` | effects, and the fixture's setup |
| a keep performed as nothing | effects, the_table_is_kept_at_every_change |
| `recall/1` feeding nothing | effects, a_restarted_admitter_recalls_and_tells_nobody |
| a lost read fed as an empty reading | a_lost_read_feeds_nothing |
| the admitter's spec with no `intent_key` | the_table_is_kept_at_every_change |
""".
-include_lib("eunit/include/eunit.hrl").
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-import(slot_split_rig, [until/1, row/1, kill/1, table/0, settled/0]).

-define(A, chryso_pool_admit_adapter).
-define(KEY, {chryso_slots, table}).

setup() ->
    Pids = slot_split_rig:start(),
    [slot_split_rig:unit(K, 1) || K <- [0, 1, 2]],
    _ = slot_split_rig:admitter(),
    _ = slot_split_rig:operator(),
    ok = settled(),
    Pids.

admit_test_() ->
    {foreach, fun setup/0, fun slot_split_rig:stop/1, [
        fun every_unit_is_told_free_first/1,
        fun an_assigned_workload_becomes_ready/1,
        fun placement_and_refusals/1,
        fun the_table_is_kept_at_every_change/1,
        fun a_restarted_admitter_recalls_and_tells_nobody/1,
        fun a_restarted_lifecycle_is_told_again/1
    ]}.

every_unit_is_told_free_first(_) ->
    [
        ?_assertEqual(#{0 => {1, free}, 1 => {1, free}, 2 => {1, free}}, table()),
        ?_assertMatch(#{told := true, applied := 1, phase := unassigned}, row(0)),
        ?_assertEqual(match, chryso_slots:fleet_replay())
    ].

an_assigned_workload_becomes_ready(_) ->
    Assigned = chryso_slots:assign(7, 0),
    Ready = until(fun() -> chryso_slot_status:routes() =/= [] end),
    [
        ?_assertEqual({assigned, 0}, Assigned),
        ?_assertEqual(ok, Ready),
        ?_assertMatch([{0, _}], chryso_slot_status:routes()),
        ?_assertMatch(#{applied := 2, owner := 7, phase := ready}, row(0)),
        ?_assertEqual(match, chryso_slots:fleet_replay())
    ].

%% As the monolith answers, slot by slot (law S1 holds the rest).
placement_and_refusals(_) ->
    A = chryso_slots:assign(1, 0),
    B = chryso_slots:assign(2, 0),
    C = chryso_slots:assign(3, 0),
    Again = chryso_slots:assign(1, 0),
    Other = chryso_slots:assign(1, 1),
    Unknown = chryso_slots:release(99),
    Reclaim = chryso_slots:reclaim(0),
    [
        ?_assertEqual({assigned, 0}, A),
        ?_assertEqual({assigned, 1}, B),
        ?_assertEqual({error, no_slot}, C),
        ?_assertEqual({assigned, 0}, Again),
        ?_assertEqual({error, conflict}, Other),
        ?_assertEqual({error, unknown_workload}, Unknown),
        ?_assertEqual({error, not_quarantined}, Reclaim)
    ].

%% What is kept is the table, after a read changed it and after an intent.
the_table_is_kept_at_every_change(_) ->
    Read = persistent_term:get(?KEY, none),
    {assigned, 2} = chryso_slots:assign(5, 1),
    Intent = persistent_term:get(?KEY, none),
    [
        ?_assertEqual(#{0 => {1, free}, 1 => {1, free}, 2 => {1, free}}, Read),
        ?_assertEqual(#{0 => {1, free}, 1 => {1, free}, 2 => {2, {bound, 5}}}, Intent),
        ?_assertEqual(Intent, table())
    ].

%% A killed admitter's successor holds the table it kept, answers the same
%% assign as before, and moves no lifecycle (Q5).
a_restarted_admitter_recalls_and_tells_nobody(_) ->
    {assigned, 0} = chryso_slots:assign(9, 0),
    ok = until(fun() -> chryso_slot_status:routes() =/= [] end),
    ok = settled(),
    Before = {table(), [stable(row(K)) || K <- [0, 1, 2]]},
    kill(whereis(chryso_pool_fleet)),
    _ = slot_split_rig:admitter(),
    Recalled = table(),
    Settled = settled(),
    Again = chryso_slots:assign(9, 0),
    %% Ten more rows from the slot: a tell would have moved `applied`.
    #{n := N0} = row(0),
    ok = until(fun() -> maps:get(n, row(0)) >= N0 + 10 end),
    After = {table(), [stable(row(K)) || K <- [0, 1, 2]]},
    [
        ?_assertEqual(element(1, Before), Recalled),
        ?_assertEqual(ok, Settled),
        ?_assertEqual({assigned, 0}, Again),
        ?_assertEqual(Before, After)
    ].

%% A row less its publish counter.
stable(Row) -> maps:remove(n, Row).

%% A lifecycle killed after it was told comes back untold at a higher
%% incarnation, and its first row brings the tell again.
a_restarted_lifecycle_is_told_again(_) ->
    {assigned, 0} = chryso_slots:assign(9, 0),
    ok = until(fun() -> chryso_slot_status:routes() =/= [] end),
    [{0, G0}] = chryso_slot_status:routes(),
    kill(whereis(chryso_slots:life(0))),
    _ = slot_split_rig:unit(0, 9),
    Back = until(fun() ->
        case chryso_slot_status:routes() of
            [{0, G}] -> G > G0 andalso maps:get(inc, row(0)) =:= 9;
            _ -> false
        end
    end),
    [
        ?_assertEqual(ok, Back),
        ?_assertMatch(#{inc := 9, owner := 9, applied := 2, phase := ready}, row(0)),
        ?_assertEqual({assigned, 0}, chryso_slots:assign(9, 0))
    ].

%% --- the callbacks alone --------------------------------------------------------------

a_lost_read_feeds_nothing_test_() ->
    Rows = #{0 => #{inc => 1, n => 1}},
    [
        ?_assertEqual([], ?A:observation(lost, 2, 0, #{})),
        ?_assertEqual([], ?A:observation({reply, unknown}, 2, 0, #{})),
        ?_assertEqual(
            [{observed, #{rows => Rows, read => 2}}], ?A:observation({reply, Rows}, 2, 0, #{})
        )
    ].

effects_test_() ->
    Table = #{0 => {1, free}},
    [
        ?_assertEqual({keep, Table}, ?A:perform({keep, Table}, #{}, #{})),
        ?_assertEqual(
            {notify, chryso_slots:life(3), {event, {tell, 2, {bound, 9}}}},
            ?A:perform({tell, 3, 2, {bound, 9}}, #{}, #{})
        ),
        ?_assertEqual(kept, ?A:remember({assign, 1, 0}, {assigned, 0}, kept)),
        ?_assertEqual([], ?A:recall(none)),
        ?_assertEqual([{recalled, Table}], ?A:recall(Table))
    ].
