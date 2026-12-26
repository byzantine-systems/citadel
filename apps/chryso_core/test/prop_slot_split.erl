-module(prop_slot_split).
-moduledoc """
The fleet split in two: `chryso_pool_admit` as the admitter and one
`chryso_slot_unit` per slot, over messages that may be lost, repeated or
late. `specs/fleet` names the laws; `prop_fleet_quint` replays its traces.

The world is four slots (classes 0, 0, 1, 1) on `slot_world`, and a schedule
a list of moves: `{go, P}` takes the `P`th enabled protocol step, 0 the
oldest message, so a shrunk schedule is still a schedule. No world
quarantines a stopping slot or completes the drain of a quarantined one
(S48), and none gives a slot up.

- **Q1** (differential) with no crash and every input delivered through,
  the split answers as `chryso_slot_fleet` and shows its views, conditions
  and wake. Under a quarantined row naming a workload the two differ in
  generations only (W63).
- **Q2** under any schedule: one slot a workload and one owner, a unit owns
  only what its slot is kept for, the budget holds counting unapplied
  releases, an adoption names what no other unit owns, a stale tell changes
  nothing, the table is kept before any tell, a poisoned workload is not
  placed, no more quarantines are blamed than Root made, and each on the
  workload a quarantined row owns.
- **Q3** an assign goes to the lowest slot of its class the reading shows free.
- **Q4** a unit sends no command before it is told.
- **Q5** a tell goes only to a unit whose row has not applied its entry.
- **S3** with nothing new, delivering what is pending settles every unit
  within `?ROUNDS` rounds, and adds no owner neither kept nor named.
- **V** a unit that is done may end (`{vacate, K}`): its last row stays, it
  hears nothing, and `{start, K}` puts a fresh unit in its place. No slot
  runs a worker while its unit is away, a vacated slot is still free, an
  assign that races the ending is served by the next unit, and settling
  ends every done unit and starts exactly those `wanted/3` names.
- **N1** renaming the workloads renames the replies and views.
- **R2** a reading taken twice is taken once.
- **R3** rows of two slots commute unless they compete for a workload (W60).

Thirteen interleavings are built step by step, each with the state it must pass
through. `prop_every_class_is_reached` holds the random schedules to every
answer and every turn of the protocol.

| Planted defect | Caught by |
|---|---|
| a tell sent again at every plan | S3's bound, Q5 |
| an unapplied release counted as its row's phase | two releases before a row moves, Q2 |
| the kept table not recalled | a crash between binding and telling, Q2, Q5 |
| adoption with no look at the table | two slots naming one workload, Q1, Q2 |
| the tally counted from a row's change of phase | Q2 (blames against Root's quarantines) |
| a tell to a unit that has applied its entry | Q5, and fourteen more |
| a slot with no row counted unassigned | Q3 |
| tells ahead of the keep | Q2, in every property that tells |
| the table kept only beside a tell | Q2 |
| an older row read again | R2 |
| a given-up slot's entry kept | a gone slot frees its workload |
| a release applied under quarantine left unsettled | S3 |
| a unit that plans before it is told | Q4, an unowned worker waits |
| a unit that takes a tell below its applied number | a stale tell after a new binding |
| a tell at the applied number taken again | a release told twice drains once |
| a life that adopts only names below `c` | N1, and Q1 through the table |
| a new number blamed on whatever the slot is kept for | a number left behind, Q2 |
| a number read again blamed again | Q1, Q2, S3, Q5, a number left behind |
| a quarantined row blamed whoever owns it | survives here: a unit owns only what its slot is kept for. `prop_pool_admit` B1 kills it |
| readings ordered by workload name | survives, as R3 says: rows that do not compete commute |
| a unit done while Root still runs its slot | V in Q2 (a worker with no unit), S3 |
| a unit done with a command out | S3 |
| a row that never says `vacated` | an assign racing a vacate, a vacated slot stays ended |
| wanted without the table's number | an assign racing a vacate, Q2, S3 |
| every slot always wanted | a vacated slot stays ended, S3 |
| wanted without Root's row | survives here: no world starts a slot behind its unit. `prop_slot_unit` kills it |
| done before the plan that publishes the row | survives here: a unit is asked after its plan. `prop_slot_unit` kills it (W77) |
| a view published only when the row changes | survives here: the admitter reads rows only. `prop_slot_unit` kills it |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_the_split_is_the_fleet/0,
    prop_adopted_under_quarantine_differs_in_generation_only/0,
    prop_safe_under_any_schedule/0,
    prop_every_class_is_reached/0,
    prop_pending_work_settles/0,
    prop_a_restart_tells_nobody_twice/0,
    prop_workloads_are_opaque/0,
    prop_a_reading_twice_is_once/0,
    prop_rows_commute_unless_they_compete/0,
    prop_two_releases_before_a_row_moves/0,
    prop_a_crash_between_binding_and_telling/0,
    prop_a_unit_crash_between_applying_and_publishing/0,
    prop_a_release_racing_a_fault/0,
    prop_an_unowned_worker_waits_for_the_tell/0,
    prop_two_slots_naming_one_workload/0,
    prop_a_stale_tell_after_a_new_binding/0,
    prop_a_release_told_twice_drains_once/0,
    prop_settling_races_adoption/0,
    prop_a_gone_slot_frees_its_workload/0,
    prop_a_number_left_behind_is_nobodys/0,
    prop_an_assign_racing_a_vacate/0,
    prop_a_vacated_slot_stays_ended/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(CLASSES, [0, 0, 1, 1]).
-define(SLOTS, [0, 1, 2, 3]).
-define(WORKLOADS, [a, b, c, d]).
%% S3's bound: rounds of deliver, answer and tick. The longest path is a
%% unit owned first, restarted, drained and stopped.
-define(ROUNDS, 24).
%% A settling round's tick: below `slot_world`'s command deadline, so a
%% command is answered before it is given up.
-define(PACE, 20).
%% Steps one delivering-through may take.
-define(THROUGH, 400).
-define(REACHED, [
    assigned,
    repeated,
    released,
    reclaimed,
    pardoned,
    conflict,
    poisoned,
    no_slot,
    unknown_workload,
    budget,
    not_ready,
    not_quarantined,
    adopted,
    stale_tell,
    owned_first,
    retold,
    recalled,
    blamed,
    vacated,
    started,
    unheard
]).

%% --- Q1 ---------------------------------------------------------------------------

prop_the_split_is_the_fleet() ->
    numtests(
        300,
        ?FORALL(
            {Settings, Rows, Inputs},
            {settings(), unpoisoned(rows()), inputs()},
            begin
                {Wrong, Seen} = compare(exact, Settings, Rows, Inputs),
                ?WHENFAIL(
                    io:format("{input, what, fleet, split}~n~0p~n", [Wrong]),
                    aggregate(Seen, Wrong =:= [])
                )
            end
        )
    ).

%% W63: the fleet chooses an adopted slot's generation before its first
%% read and a unit after it, so under a quarantined row, where nothing
%% lifts the choice, the two differ in generations and in nothing else.
prop_adopted_under_quarantine_differs_in_generation_only() ->
    numtests(
        300,
        ?FORALL(
            {Settings, Rows, Inputs},
            {settings(), poisoned(rows()), inputs()},
            begin
                {Wrong, Seen} = compare(order, Settings, Rows, Inputs),
                {Exact, _} = compare(exact, Settings, Rows, []),
                ?WHENFAIL(
                    io:format("{input, what, fleet, split}~n~0p~n", [Wrong]),
                    aggregate(
                        [{generations_differ, Exact =/= []} | Seen], Wrong =:= []
                    )
                )
            end
        )
    ).

%% --- Q2 to Q5 ---------------------------------------------------------------------

prop_safe_under_any_schedule() ->
    numtests(
        500,
        ?FORALL(
            {Settings, Rows, Schedule},
            {settings(), rows(), schedule()},
            begin
                #{wrong := Wrong, seen := Seen} = run(start(Settings, Rows), Schedule),
                ?WHENFAIL(
                    io:format("~0p~n", [Wrong]),
                    aggregate(lists:usort(Seen), Wrong =:= [])
                )
            end
        )
    ).

%% One batch from the run's own seed meets every answer and every turn of
%% the protocol the laws above are about.
prop_every_class_is_reached() ->
    numtests(
        1,
        ?FORALL(
            Cases,
            vector(600, {settings(), rows(), resize(40, schedule())}),
            begin
                Seen = lists:usort(
                    lists:append([maps:get(seen, run(start(S, R), Sch)) || {S, R, Sch} <- Cases])
                ),
                ?WHENFAIL(
                    io:format("missing ~0p~n", [?REACHED -- Seen]), ?REACHED -- Seen =:= []
                )
            end
        )
    ).

%% --- S3 ---------------------------------------------------------------------------

prop_pending_work_settles() ->
    numtests(
        300,
        ?FORALL(
            {Settings, Rows, Schedule},
            {settings(), rows(), schedule()},
            begin
                W0 = run(start(Settings, Rows), Schedule),
                Allowed = may_own(W0),
                W = settle(W0),
                #{units := Units, kept := Kept, wrong := Wrong} = W,
                Behind = [
                    {K, applied(U), maps:get(K, Kept, none)}
                 || K := U <- Units, {applied(U), free} =/= seq_of(maps:get(K, Kept, none), U)
                ],
                Added = [
                    {K, owner(U)}
                 || K := U <- Units,
                    owner(U) =/= none,
                    not lists:member(owner(U), maps:get(K, Allowed))
                ],
                ?WHENFAIL(
                    io:format("wrong ~0p~nbehind ~0p~nadded ~0p~n", [Wrong, Behind, Added]),
                    collect(
                        {rounds, maps:get(rounds, W, over) div 4 * 4},
                        Wrong =:= [] andalso Behind =:= [] andalso Added =:= []
                    )
                )
            end
        )
    ).

%% A unit's applied number is its entry's; the second element only pairs.
seq_of({Seq, _Want}, _U) -> {Seq, free};
seq_of(none, _U) -> none.

%% What each unit may own once settled: what its slot is kept for, what its
%% identity names while Root holds that commit, or what a row of its not yet
%% read names (W64).
may_own(#{kept := Kept, slots := Slots, units := Units, status := Status, net := Net}) ->
    #{
        K =>
            [workload(maps:get(K, Kept, none)), named(S)] ++
            [
                maps:get(names, Row)
             || Row <-
                    [chryso_slot_unit:row(maps:get(K, Units))] ++
                        [R || #{K := R} <- [Status]] ++ [R || {row, J, R} <- Net, J =:= K]
            ]
     || K := S <- Slots
    }.

named(#{state := State, gen := G, identity := #{generation := G, workload := X}}) when
    State =:= live; State =:= quarantined
->
    X;
named(_) ->
    none.

%% --- Q5 ---------------------------------------------------------------------------

prop_a_restart_tells_nobody_twice() ->
    ?FORALL(
        {Settings, Rows, Schedule},
        {settings(), rows(), schedule()},
        begin
            W0 = settle(run(start(Settings, Rows), Schedule)),
            W1 = step(read, step(crash_a, W0)),
            Views = fun(#{units := Units}) ->
                #{K => chryso_slot_unit:view(U) || K := U <- Units}
            end,
            W2 = through(W1),
            ?WHENFAIL(
                io:format("~0p~n~0p~n", [maps:get(net, W1), maps:get(wrong, W2)]),
                [M || {tell, _, _, _} = M <- maps:get(net, W1)] =:= [] andalso
                    Views(W2) =:= Views(W0) andalso
                    maps:get(kept, W2) =:= maps:get(kept, W0) andalso
                    maps:get(wrong, W2) =:= []
            )
        end
    ).

%% --- N1 ---------------------------------------------------------------------------

prop_workloads_are_opaque() ->
    ?FORALL(
        {Settings, Rows, Schedule},
        {settings(), rows(), schedule()},
        begin
            There = trace(start(Settings, Rows), Schedule),
            Here = trace(start(Settings, rename(Rows)), rename(Schedule)),
            ?WHENFAIL(io:format("~0p~n~0p~n", [rename(There), Here]), rename(There) =:= Here)
        end
    ).

%% The order-reversing renaming: a law that sorts by name would show.
rename(a) -> d;
rename(b) -> c;
rename(c) -> b;
rename(d) -> a;
rename(L) when is_list(L) -> [rename(X) || X <- L];
rename(T) when is_tuple(T) -> list_to_tuple(rename(tuple_to_list(T)));
rename(M) when is_map(M) -> #{rename(K) => rename(V) || K := V <- M};
rename(X) -> X.

trace(W0, Schedule) ->
    {_, Trace} = lists:foldl(
        fun(Move, {W, Acc}) ->
            W1 = step(Move, W),
            {W1, [observation(W1) | Acc]}
        end,
        {W0, []},
        Schedule
    ),
    lists:reverse(Trace).

observation(#{units := Units, kept := Kept, replies := Replies, admitter := A}) ->
    {
        Replies,
        Kept,
        chryso_pool_admit:tally(A),
        #{K => {phase(U), owner(U), told(U), applied(U)} || K := U <- Units}
    }.

%% --- R2, R3 -----------------------------------------------------------------------

prop_a_reading_twice_is_once() ->
    ?FORALL(
        {Table, Reading, Older},
        ?LET(T, table(), {T, reading(T), reading(T)}),
        begin
            A0 = admitter_with(Table),
            Once = chryso_pool_admit:observe(#{rows => Reading}, A0),
            {_, Planned} = chryso_pool_admit:plan(Once),
            %% Rows numbered below the ones read, slot by slot.
            Late = #{K => R#{n := 0} || K := R <- Older, is_map_key(K, Reading)},
            Mixed = maps:merge(Reading, Late),
            conjunction([
                {twice, chryso_pool_admit:observe(#{rows => Reading}, Once) =:= Once},
                {across_a_plan, chryso_pool_admit:observe(#{rows => Reading}, Planned) =:= Planned},
                {older,
                    maps:size(Late) =:= 0 orelse
                        chryso_pool_admit:observe(#{rows => Mixed}, Once) =:= Once}
            ])
        end
    ).

prop_rows_commute_unless_they_compete() ->
    numtests(
        2000,
        ?FORALL(
            {Table, Reading, {J, K}},
            ?LET(T, table(), {T, reading(T), two_slots()}),
            begin
                A0 = admitter_with(Table),
                #{J := Rj, K := Rk} = Reading,
                Rest = maps:without([J, K], Reading),
                A = chryso_pool_admit:observe(#{rows => Rest}, A0),
                Both = Rest#{J => Rj, K => Rk},
                JFirst = read_all([Rest#{J => Rj}, Both], A),
                KFirst = read_all([Rest#{K => Rk}, Both], A),
                Same = facts(JFirst) =:= facts(KFirst),
                Compete = compete(Table, J, Rj, K, Rk),
                ?WHENFAIL(
                    io:format("~0p~n~0p~n", [facts(JFirst), facts(KFirst)]),
                    collect({compete, Compete, same, Same}, Compete orelse Same)
                )
            end
        )
    ).

read_all(Readings, A) ->
    lists:foldl(fun(R, Acc) -> chryso_pool_admit:observe(#{rows => R}, Acc) end, A, Readings).

facts(A) ->
    {chryso_pool_admit:table(A), chryso_pool_admit:tally(A), chryso_pool_admit:rows(A)}.

%% `specs/fleet_test`'s `compete`: a first row claims what its identity names.
compete(Table, J, Rj, K, Rk) ->
    Claims = fun(S, #{names := X}) ->
        case Table of
            #{S := _} -> none;
            #{} -> X
        end
    end,
    Concerns = fun(S, #{names := X}) ->
        case Table of
            #{S := E} -> workload(E);
            #{} -> X
        end
    end,
    (Claims(J, Rj) =/= none andalso Claims(J, Rj) =:= Concerns(K, Rk)) orelse
        (Claims(K, Rk) =/= none andalso Claims(K, Rk) =:= Concerns(J, Rj)).

admitter_with(Table) ->
    chryso_pool_admit:event({recalled, Table}, admitter({unlimited, infinity})).

%% --- the interleavings ------------------------------------------------------------

%% Two releases before a row moves: the second is over budget, since an
%% unapplied release already disrupts.
prop_two_releases_before_a_row_moves() ->
    ?FORALL(
        Poison,
        oneof([1, infinity]),
        begin
            W0 = both_ready({{count, 1}, Poison}),
            W1 = ask({release, a}, W0),
            W2 = ask({release, b}, W1),
            W3 = ask({release, b}, settle(W2)),
            ?WHENFAIL(
                io:format("~0p~n", [[reply(W) || W <- [W1, W2, W3]]]),
                reply(W1) =:= {ok, {released, 0}} andalso
                    %% Reached: the release is on its way and unit 0 still ready.
                    phase(unit(0, W1)) =:= ready andalso
                    reply(W2) =:= {error, budget} andalso
                    reply(W3) =:= {ok, {released, 1}} andalso clean(W3)
            )
        end
    ).

%% The admitter dies after binding and before its tell arrives, with the
%% unit's newer row unread: the binding is kept, so the workload is not
%% placed on a second slot.
prop_a_crash_between_binding_and_telling() ->
    ?FORALL(
        Lost,
        boolean(),
        begin
            W0 = booted({unlimited, infinity}, lists:duplicate(4, {unset, 0, none})),
            W1 = ask({assign, a, 0}, W0),
            [{tell, 0, Seq, {bound, a}}] = maps:get(net, W1),
            W2 =
                case Lost of
                    true -> W1#{net := []};
                    false -> deliver_all(W1)
                end,
            W3 = step(read, step(crash_a, W2)),
            W4 = ask({assign, a, 0}, W3),
            W5 = settle(W4),
            ?WHENFAIL(
                io:format("~0p ~0p~n", [reply(W4), owners(W5)]),
                reply(W1) =:= {ok, {assigned, 0}} andalso
                    %% Reached: kept, and not yet told or not yet read.
                    maps:get(0, maps:get(kept, W2)) =:= {Seq, {bound, a}} andalso
                    reply(W4) =:= {ok, {assigned, 0}} andalso
                    owners(W5) =:= #{0 => a} andalso clean(W5)
            )
        end
    ).

%% The unit dies after applying a release and before saying so. Its worker
%% still runs, so it is owned again, drained and let go.
prop_a_unit_crash_between_applying_and_publishing() ->
    ?FORALL(
        Limit,
        oneof([{count, 1}, unlimited]),
        begin
            W0 = both_ready({Limit, infinity}),
            W1 = deliver_tells(ask({release, a}, W0)),
            Applied = phase(unit(0, W1)) =:= draining,
            W2 = step({crash_u, 0}, W1),
            W3 = settle(W2#{seen := []}),
            ?WHENFAIL(
                io:format("~0p ~0p~n", [owners(W3), maps:get(seen, W3)]),
                Applied andalso
                    %% Reached: a fresh unit under a worker Root still runs.
                    slot_world:state(maps:get(0, maps:get(slots, W2))) =:= {live, 1} andalso
                    lists:member(owned_first, maps:get(seen, W3)) andalso
                    owners(W3) =:= #{1 => b} andalso
                    element(1, slot_world:state(maps:get(0, maps:get(slots, W3)))) =:= stopped andalso
                    workload(maps:get(0, maps:get(kept, W3))) =:= none andalso clean(W3)
            )
        end
    ).

%% A release whose slot faults first waits, still counted, until the slot
%% is ready again.
prop_a_release_racing_a_fault() ->
    ?FORALL(
        Ticks,
        range(0, 2),
        begin
            W0 = both_ready({{count, 1}, infinity}),
            W1 = ask({release, a}, W0),
            W2 = step({look, 0}, step({fault, 0}, W1)),
            W3 = run(deliver_tells(W2), lists:duplicate(Ticks, {tick, 1})),
            W4 = ask({release, b}, through(W3)),
            W5 = settle(W4),
            ?WHENFAIL(
                io:format("~0p ~0p ~0p~n", [phase(unit(0, W3)), reply(W4), owners(W5)]),
                %% Reached: told the release while backing off, and not applied.
                phase(unit(0, W3)) =:= backoff andalso
                    applied(unit(0, W3)) < element(1, maps:get(0, maps:get(kept, W3))) andalso
                    reply(W4) =:= {error, budget} andalso
                    owners(W5) =:= #{1 => b} andalso clean(W5)
            )
        end
    ).

%% A worker nobody owns is stopped only once its unit is told.
prop_an_unowned_worker_waits_for_the_tell() ->
    ?FORALL(
        {G, Waits},
        {range(1, 3), list(oneof([{look, 0}, {tick, 50}, {tick, 500}]))},
        begin
            Rows = [{live, G, none} | lists:duplicate(3, {unset, 0, none})],
            W0 = run(start({unlimited, infinity}, Rows), [{look, 0} | Waits]),
            Live = fun(W) -> slot_world:state(maps:get(0, maps:get(slots, W))) end,
            W1 = settle(W0),
            ?WHENFAIL(
                io:format("~0p ~0p~n", [Live(W0), Live(W1)]),
                %% Reached: read, untold, and the worker untouched.
                Live(W0) =:= {live, G} andalso
                    not told(unit(0, W0)) andalso
                    chryso_slot_life:out(chryso_slot_unit:life(unit(0, W0))) =:= none andalso
                    Live(W1) =:= {stopped, G} andalso owners(W1) =:= #{} andalso clean(W1)
            )
        end
    ).

%% Two identities name one workload: the lowest slot of one reading has it,
%% and of two readings the first.
prop_two_slots_naming_one_workload() ->
    ?FORALL(
        {X, Order},
        {elements(?WORKLOADS), oneof([together, low, high])},
        begin
            Rows = [{live, 1, X}, {live, 1, X}, {unset, 0, none}, {unset, 0, none}],
            W0 = start({unlimited, infinity}, Rows),
            Shown = fun(K, W) -> step(read, deliver_all(step({look, K}, W))) end,
            W1 =
                case Order of
                    together -> step(read, deliver_all(run(W0, [{look, 1}, {look, 0}])));
                    low -> Shown(1, Shown(0, W0));
                    high -> Shown(0, Shown(1, W0))
                end,
            W2 = settle(W1),
            Winner =
                case Order of
                    high -> 1;
                    _ -> 0
                end,
            ?WHENFAIL(
                io:format("~0p ~0p~n", [Order, owners(W2)]),
                %% Reached: both rows read, both naming the workload.
                [maps:get(names, R) || _ := R <- maps:get(held, W1)] =:= [X, X] andalso
                    owners(W2) =:= #{Winner => X} andalso
                    slot_world:state(maps:get(1 - Winner, maps:get(slots, W2))) =:= {stopped, 1} andalso
                    clean(W2)
            )
        end
    ).

%% An old tell arrives after its slot was freed and bound again.
prop_a_stale_tell_after_a_new_binding() ->
    ?FORALL(
        Early,
        boolean(),
        begin
            W0 = booted({unlimited, infinity}, lists:duplicate(4, {unset, 0, none})),
            W1 = ask({assign, a, 0}, W0),
            [Old] = maps:get(net, W1),
            W2 = settle(ask({release, a}, settle(W1))),
            W3 = ask({assign, b, 0}, W2),
            %% Before the new tell or after the slot is ready for b.
            W4 =
                case Early of
                    true -> W3;
                    false -> settle(W3)
                end,
            Before = unit(0, W4),
            #{net := Net} = W4,
            W5 = step({deliver, Old}, W4#{net := [Old | Net], seen := []}),
            W6 = settle(W5),
            ?WHENFAIL(
                io:format("~0p ~0p~n", [Old, owners(W6)]),
                reply(W3) =:= {ok, {assigned, 0}} andalso
                    %% Reached: the old number is at or below the applied one.
                    element(3, Old) =< applied(Before) andalso
                    lists:member(stale_tell, maps:get(seen, W5)) andalso
                    unit(0, W5) =:= Before andalso
                    owners(W6) =:= #{0 => b} andalso clean(W6)
            )
        end
    ).

%% A release told twice (W65): the second copy comes once the slot faulted
%% and runs again, at the applied number, and must not drain it again.
prop_a_release_told_twice_drains_once() ->
    ?FORALL(
        Ticks,
        range(0, 2),
        begin
            W0 = both_ready({unlimited, infinity}),
            W1 = ask({release, a}, W0),
            [Tell] = [M || {tell, 0, _, _} = M <- maps:get(net, W1)],
            W2 = step({look, 0}, step({fault, 0}, step({deliver, Tell}, W1))),
            W3 = settle(run(W2, lists:duplicate(Ticks, {tick, 1}))),
            Before = unit(0, W3),
            #{net := Net} = W3,
            W4 = step({deliver, Tell}, W3#{net := [Tell | Net], seen := []}),
            W5 = settle(W4),
            ?WHENFAIL(
                io:format("~0p ~0p ~0p~n", [Tell, phase(unit(0, W4)), owners(W5)]),
                %% Reached: drained by the first copy, ready again, the
                %% second copy at the applied number.
                phase(unit(0, W2)) =:= backoff andalso
                    phase(Before) =:= ready andalso
                    element(3, Tell) =:= applied(Before) andalso
                    lists:member(stale_tell, maps:get(seen, W4)) andalso
                    unit(0, W4) =:= Before andalso
                    owners(W5) =:= #{0 => a, 1 => b} andalso clean(W5)
            )
        end
    ).

%% W60: slot 0 lets go of a workload slot 1's identity also names. If the
%% admitter reads slot 0's last row first, slot 1 adopts the workload; if
%% it reads slot 1's first row first, nobody does.
prop_settling_races_adoption() ->
    ?FORALL(
        {X, SettledFirst},
        {elements(?WORKLOADS), boolean()},
        begin
            Rows = [{live, 1, X}, {live, 1, X}, {unset, 0, none}, {unset, 0, none}],
            %% Slot 1 is not read, so it has no row and no entry.
            Zero = [through, {answer, 0}, through, {answer, 0}, through, {answer, 0}, through],
            W0 = run(run(start({unlimited, infinity}, Rows), [{look, 0}]), Zero ++ Zero),
            W1 = ask({release, X}, W0),
            %% Slot 0 drains and stops with none of its rows read.
            W2 = run(deliver_tells(W1), [{answer, 0}, {drained, 0}, {answer, 0}, {answer, 0}]),
            Held = [M || {row, 0, _} = M <- maps:get(net, W2)],
            W3 =
                case SettledFirst of
                    true ->
                        step(read, deliver_all(step({look, 1}, step(read, deliver_all(W2)))));
                    false ->
                        W = step(read, deliver_all(step({look, 1}, W2#{net := []}))),
                        step(read, deliver_all(W#{net := Held ++ maps:get(net, W)}))
                end,
            W4 = settle(W3),
            Expected =
                case SettledFirst of
                    true -> #{1 => X};
                    false -> #{}
                end,
            ?WHENFAIL(
                io:format("~0p ~0p ~0p~n", [reply(W1), phase(unit(0, W2)), owners(W4)]),
                reply(W1) =:= {ok, {released, 0}} andalso
                    %% Reached: slot 0 let go, its entry still a release, slot 1 unread.
                    phase(unit(0, W2)) =:= unassigned andalso
                    Held =/= [] andalso
                    maps:get(0, maps:get(kept, W2)) =:=
                        {element(1, maps:get(0, maps:get(kept, W2))), {release, X}} andalso
                    not is_map_key(1, maps:get(kept, W2)) andalso
                    owners(W4) =:= Expected andalso clean(W4)
            )
        end
    ).

%% Root gives a slot up: its workload is free to be placed again, and the
%% slot is never free itself. No random world does this.
prop_a_gone_slot_frees_its_workload() ->
    ?FORALL(
        {X, Waits},
        {elements(?WORKLOADS), list(oneof([{look, 0}, through, {tick, 50}]))},
        begin
            W0 = booted({unlimited, infinity}, lists:duplicate(4, {unset, 0, none})),
            W1 = settle(ask({assign, X, 0}, W0)),
            W2 = through(run(W1, [{gone, 0}, {look, 0}] ++ Waits)),
            W3 = ask({assign, X, 0}, W2),
            W4 = settle(W3),
            W5 = ask({assign, rename(X), 0}, settle(ask({release, X}, W4))),
            ?WHENFAIL(
                io:format("~0p ~0p ~0p~n", [reply(W3), owners(W4), reply(W5)]),
                owners(W1) =:= #{0 => X} andalso
                    %% Reached: the unit saw Root's word, and its entry is free.
                    phase(unit(0, W2)) =:= gone andalso
                    workload(maps:get(0, maps:get(kept, W2))) =:= none andalso
                    reply(W3) =:= {ok, {assigned, 1}} andalso
                    owners(W4) =:= #{1 => X} andalso
                    reply(W5) =:= {ok, {assigned, 1}} andalso clean(W5)
            )
        end
    ).

%% A unit that let go keeps its quarantine's number (W62). A restarted
%% admitter reads it under the next workload's entry and blames nobody.
prop_a_number_left_behind_is_nobodys() ->
    ?FORALL(
        {X, Looks},
        {elements(?WORKLOADS), range(0, 2)},
        begin
            Y = rename(X),
            W0 = booted({unlimited, 1}, lists:duplicate(4, {unset, 0, none})),
            W1 = settle(ask({assign, X, 0}, W0)),
            W2 = settle(run(W1, [{quarantine, 0}, {look, 0}])),
            W3 = settle(ask({reclaim, 0}, W2)),
            W4 = run(ask({assign, Y, 0}, W3), lists:duplicate(Looks, {look, 0})),
            W5 = run(W4, [{deliver, M} || {row, _, _} = M <- maps:get(net, W4)]),
            #{0 := Row} = maps:get(status, W5),
            W6 = step(read, step(crash_a, W5)),
            W7 = settle(W6),
            W8 = ask({assign, Y, 0}, settle(ask({release, Y}, W7))),
            ?WHENFAIL(
                io:format("~0p ~0p ~0p~n", [Row, tally(W6), reply(W8)]),
                tally(W2) =:= #{X => 1} andalso
                    reply(W4) =:= {ok, {assigned, 0}} andalso
                    %% Reached: let go with the number, kept for Y, not yet told.
                    maps:with([phase, owner], Row) =:= #{phase => unassigned, owner => none} andalso
                    maps:get(quarantines, Row) > 0 andalso
                    workload(maps:get(0, maps:get(kept, W5))) =:= Y andalso
                    maps:get(applied, Row) < element(1, maps:get(0, maps:get(kept, W5))) andalso
                    tally(W6) =:= #{} andalso
                    owners(W7) =:= #{0 => Y} andalso
                    reply(W8) =:= {ok, {assigned, 0}} andalso clean(W8)
            )
        end
    ).

%% V4: an assign meets a slot whose unit is ending. Whether the unit ends
%% before the ask, before the tell or not at all, the workload runs there.
prop_an_assign_racing_a_vacate() ->
    ?FORALL(
        {X, Order},
        {elements(?WORKLOADS), oneof([ended_first, tell_unheard, told_first])},
        begin
            W0 = booted({unlimited, infinity}, lists:duplicate(4, {unset, 0, none})),
            Done = chryso_slot_unit:done(unit(0, W0)),
            W1 =
                case Order of
                    ended_first -> step({vacate, 0}, W0);
                    _ -> W0
                end,
            W2 = ask({assign, X, 0}, W1),
            W3 =
                case Order of
                    ended_first -> deliver_tells(W2);
                    tell_unheard -> deliver_tells(step({vacate, 0}, W2));
                    told_first -> step({vacate, 0}, deliver_tells(W2))
                end,
            W4 = settle(W3#{seen := []}),
            Ended = Order =/= told_first,
            Inc =
                case Ended of
                    true -> 2;
                    false -> 1
                end,
            ?WHENFAIL(
                io:format("~0p ~0p ~0p ~0p~n", [Order, reply(W2), maps:get(away, W3), owners(W4)]),
                Done andalso
                    %% A vacated slot is free.
                    reply(W2) =:= {ok, {assigned, 0}} andalso
                    %% Reached: the tell met no unit, or met it before it ended.
                    lists:member(0, maps:get(away, W3)) =:= Ended andalso
                    (Ended orelse owner(unit(0, W3)) =:= X) andalso
                    lists:member(started, maps:get(seen, W4)) =:= Ended andalso
                    inc(unit(0, W4)) =:= Inc andalso
                    owners(W4) =:= #{0 => X} andalso clean(W4)
            )
        end
    ).

%% V2: a slot nobody wants stays ended, whatever is read or restarted, and a
%% unit started for it anyway ends again after one tell.
prop_a_vacated_slot_stays_ended() ->
    ?FORALL(
        {Rows, Waits, K},
        {
            [oneof([{unset, 0, none}, ?LET(G, range(1, 3), {live, G, none})]) || _ <- ?SLOTS],
            list(
                oneof([
                    read,
                    crash_a,
                    through,
                    {tick, 500},
                    {look, slot()},
                    {start_wanted, slot()}
                ])
            ),
            slot()
        },
        begin
            W0 = settle(booted({unlimited, infinity}, Rows)),
            W1 = settle(run(W0#{seen := []}, Waits)),
            W2 = step({start, K}, W1),
            W3 = settle(W2),
            ?WHENFAIL(
                io:format("~0p ~0p ~0p~n", [
                    maps:get(away, W0), maps:get(seen, W1), inc(unit(K, W3))
                ]),
                lists:sort(maps:get(away, W0)) =:= ?SLOTS andalso
                    not lists:member(started, maps:get(seen, W1)) andalso
                    lists:sort(maps:get(away, W1)) =:= ?SLOTS andalso
                    %% Reached: a fresh unit nobody asked for.
                    not lists:member(K, maps:get(away, W2)) andalso
                    not told(unit(K, W2)) andalso
                    lists:sort(maps:get(away, W3)) =:= ?SLOTS andalso
                    inc(unit(K, W3)) =:= 2 andalso
                    maps:get(kept, W3) =:= maps:get(kept, W1) andalso
                    owners(W3) =:= #{} andalso clean(W3)
            )
        end
    ).

%% --- generators -------------------------------------------------------------------

settings() ->
    {frequency([{2, unlimited}, {3, {count, 1}}, {1, {count, 2}}]), oneof([1, 2, infinity])}.

rows() ->
    [
        frequency([
            {4, {unset, 0, none}},
            {2, ?LET({G, X}, {range(1, 3), elements(?WORKLOADS)}, {live, G, X})},
            {1, ?LET(G, range(1, 3), {live, G, none})},
            {1, ?LET({G, X}, {range(1, 3), elements(?WORKLOADS)}, {quarantined, G, X})}
        ])
     || _ <- ?SLOTS
    ].

%% No quarantined row names a workload, or at least one does.
unpoisoned(Rows) ->
    ?LET(
        Drawn,
        Rows,
        [
            case Row of
                {quarantined, G, _} -> {quarantined, G, none};
                _ -> Row
            end
         || Row <- Drawn
        ]
    ).

poisoned(Rows) ->
    ?LET(
        {Drawn, K, G, X},
        {Rows, slot(), range(1, 3), elements(?WORKLOADS)},
        [
            case J of
                K -> {quarantined, G, X};
                _ -> Row
            end
         || {J, Row} <- lists:zip(?SLOTS, Drawn)
        ]
    ).

%% Long schedules: an assign takes a dozen steps to ready.
schedule() ->
    ?SIZED(Size, resize(Size * 6, list(move()))).

%% Weighted as `specs/fleet`'s step is: unweighted, a walk met a release
%% once in 10000. The picks name a slot's state, never a workload's name.
move() ->
    frequency([
        {30, {go, frequency([{3, 0}, {2, non_neg_integer()}])}},
        {22, {answer, slot()}},
        {8, through},
        {3, settle},
        {4, {look, slot()}},
        {8, {intent, intent()}},
        {5, {release_owned, non_neg_integer()}},
        {3, {assign_again, slot(), range(0, 1)}},
        {2, {reclaim_quarantined, non_neg_integer()}},
        {2, {quarantine_owned, non_neg_integer()}},
        {2, {lose, non_neg_integer()}},
        {3, {repeat, non_neg_integer()}},
        {3, {fault, slot()}},
        {2, {quarantine, slot()}},
        {2, {crash_u, slot()}},
        {5, {vacate, slot()}},
        {3, {start, slot()}},
        {2, {start_wanted, slot()}},
        {2, crash_a},
        {1, reset},
        {4, {tick, oneof([1, 50, 500])}},
        {6, {drained, slot()}},
        {1, {lost, slot()}},
        {1, {hung, slot()}}
    ]).

%% Q1's inputs: no crash, nothing lost.
inputs() ->
    ?SIZED(Size, resize(Size * 3, list(input()))).

input() ->
    frequency([
        {12, {answer, slot()}},
        {3, {look, slot()}},
        {4, {intent, {assign, elements(?WORKLOADS), range(0, 1)}}},
        {2, {intent, {release, elements(?WORKLOADS)}}},
        {1, {intent, {reclaim, slot()}}},
        {1, {intent, {pardon, elements(?WORKLOADS)}}},
        {2, {drained, slot()}},
        {1, {hung, slot()}},
        {1, {fault, slot()}},
        {2, {quarantine, slot()}},
        {2, {tick, oneof([1, 50, 500])}}
    ]).

intent() ->
    frequency([
        {5, {assign, elements(?WORKLOADS), range(0, 1)}},
        {4, {release, elements(?WORKLOADS)}},
        {2, {reclaim, slot()}},
        {1, {pardon, elements(?WORKLOADS)}}
    ]).

slot() -> elements(?SLOTS).

two_slots() ->
    ?SUCHTHAT({J, K}, {slot(), slot()}, J =/= K).

%% A table one admitter could have kept: each workload on one slot at most.
table() ->
    ?LET(
        Entries,
        [oneof([none, {range(1, 4), want()}]) || _ <- ?SLOTS],
        begin
            {Table, _} = lists:foldl(
                fun
                    ({_K, none}, Acc) ->
                        Acc;
                    ({K, {Seq, {Kind, X}}}, {T, Taken}) ->
                        case lists:member(X, Taken) of
                            true -> {T#{K => {Seq, free}}, Taken};
                            false -> {T#{K => {Seq, {Kind, X}}}, [X | Taken]}
                        end;
                    ({K, E}, {T, Taken}) ->
                        {T#{K => E}, Taken}
                end,
                {#{}, []},
                lists:zip(?SLOTS, Entries)
            ),
            Table
        end
    ).

want() ->
    oneof([free, {oneof([bound, release, reclaim]), elements(?WORKLOADS)}]).

%% Rows one unit each could have published under that table: an owner is
%% the entry's workload, and a slot with no entry has a fresh unit.
reading(Table) ->
    ?LET(
        Rows,
        [row_under(maps:get(K, Table, none)) || K <- ?SLOTS],
        maps:from_list([{K, R#{slot => K}} || {K, R} <- lists:zip(?SLOTS, Rows)])
    ).

row_under(none) ->
    ?LET(
        {N, Names},
        {range(1, 3), oneof([none | ?WORKLOADS])},
        #{
            inc => 1,
            n => N,
            told => false,
            applied => 0,
            phase => unassigned,
            owner => none,
            gen => 0,
            names => Names,
            quarantines => 0
        }
    );
row_under({Seq, Want}) ->
    ?LET(
        {N, Phase, Behind, Names, Q},
        {
            range(1, 3),
            elements([unassigned, starting, backoff, ready, draining, stopping, quarantined]),
            range(0, 1),
            oneof([none | ?WORKLOADS]),
            range(0, 2)
        },
        #{
            inc => 1,
            n => N,
            told => true,
            applied => Seq - Behind,
            phase => Phase,
            owner =>
                case Phase of
                    unassigned -> none;
                    _ -> workload({Seq, Want})
                end,
            gen => 1,
            names => Names,
            quarantines => Q
        }
    ).

%% --- the world --------------------------------------------------------------------

start(Settings, Rows) ->
    #{
        settings => Settings,
        admitter => admitter(Settings),
        %% What a `{keep, _}` wrote: it outlives the admitter.
        kept => #{},
        units => #{K => fresh(K, 1) || K <- ?SLOTS},
        slots => maps:from_list([{K, slot_world:new(K, R)} || {K, R} <- lists:zip(?SLOTS, Rows)]),
        %% Each live unit's newest row, and the reading the admitter last took.
        status => #{},
        held => #{},
        net => [],
        %% Slots whose unit ended, done: its model stays, and hears nothing.
        away => [],
        %% Each unit's armed command deadline, as the engine's timer holds it.
        timers => #{},
        seq => 1,
        now => 0,
        %% Quarantines of each workload's slot, by this suite's own count.
        hits => #{},
        %% Root's quarantines so far, and whether this admitter saw them all.
        quarantines => length([1 || {quarantined, _, _} <- Rows]),
        restarted => false,
        %% The workload each slot's unit last owned.
        last => #{},
        replies => [],
        seen => [],
        wrong => []
    }.

admitter({Limit, Poison}) ->
    {ok, A} = chryso_pool_admit:init(#{
        classes => ?CLASSES,
        budgets => [#{limit => Limit, window => always}],
        poison_budget => Poison
    }),
    A.

fresh(K, Inc) ->
    {ok, U} = chryso_slot_unit:init(#{slot => K, inc => Inc, life => slot_world:config()}),
    U.

%% Every unit read once and everything delivered.
booted(Settings, Rows) ->
    through(run(start(Settings, Rows), [{look, K} || K <- ?SLOTS])).

%% Slots 0 and 1 ready for a and b.
both_ready(Settings) ->
    W = booted(Settings, lists:duplicate(4, {unset, 0, none})),
    settle(ask({assign, b, 0}, settle(ask({assign, a, 0}, W)))).

run(W, Moves) ->
    lists:foldl(fun step/2, W, Moves).

ask(Intent, W) ->
    step({intent, Intent}, W).

reply(#{replies := [{_Intent, Reply} | _]}) -> Reply.

clean(#{wrong := Wrong}) -> Wrong =:= [].

tally(#{admitter := A}) -> chryso_pool_admit:tally(A).

owners(#{units := Units}) ->
    #{K => owner(U) || K := U <- Units, owner(U) =/= none}.

unit(K, #{units := Units}) -> maps:get(K, Units).

owner(U) -> chryso_slot_life:owner(chryso_slot_unit:life(U)).
phase(U) -> chryso_slot_life:phase(chryso_slot_unit:life(U)).
told(U) -> chryso_slot_unit:told(U).
applied(U) -> chryso_slot_unit:applied(U).
inc(U) -> maps:get(inc, chryso_slot_unit:row(U)).

away(K, #{away := Away}) -> lists:member(K, Away).

%% The keeper's question, from the last row, the kept table and Root's row.
wanted(K, #{status := Status, kept := Kept, slots := Slots}) ->
    Seq =
        case Kept of
            #{K := {N, _Want}} -> N;
            #{} -> none
        end,
    {Root, _} = slot_world:state(maps:get(K, Slots)),
    chryso_slot_unit:wanted(maps:get(K, Status, none), Seq, Root).

workload({_Seq, {_Kind, X}}) -> X;
workload(_) -> none.

deliver_all(#{net := Net} = W) ->
    run(W, [{deliver, M} || M <- Net]).

deliver_tells(#{net := Net} = W) ->
    run(W, [{deliver, M} || {tell, _, _, _} = M <- Net]).

%% One move, then the invariants. A world found wrong stays as it is.
step(_Move, #{wrong := [_ | _]} = W) ->
    W;
step(Move, W) ->
    #{units := Units, last := Last} = W1 = invariants(Move, move(Move, W)),
    W1#{last := maps:merge(Last, #{K => owner(U) || K := U <- Units, owner(U) =/= none})}.

move(through, W) ->
    through(W);
move(settle, W) ->
    settle(W);
move({go, P}, #{net := Net, units := Units} = W) ->
    Enabled =
        [{deliver, M} || M <- Net] ++ [read] ++ [{look, K} || K <- ?SLOTS] ++
            [
                {answer, K}
             || K := U <- Units, chryso_slot_life:out(chryso_slot_unit:life(U)) =/= none
            ],
    move(lists:nth(P rem length(Enabled) + 1, Enabled), W);
move({deliver, {tell, K, Seq, Want} = M}, #{net := Net, units := Units} = W0) ->
    U0 = maps:get(K, Units),
    W = unit_input(K, {tell, Seq, Want}, W0#{net := Net -- [M]}),
    U = unit(K, W),
    Stale = Seq =< applied(U0),
    Tags =
        [stale_tell || Stale] ++
            [unheard || lists:member(K, maps:get(away, W0))] ++
            [owned_first || not Stale, told(U), owner(U) =/= none, applied(U) < Seq] ++
            [retold || applied(U) > applied(U0), inc(U) > 1],
    check([{{stale_tell_changed, K, Seq}, not Stale orelse U =:= U0}], seen(Tags, W));
move({deliver, {row, K, Row} = M}, #{net := Net, status := Status, units := Units} = W) ->
    Inc = inc(maps:get(K, Units)),
    Newer =
        case {Row, Status} of
            {#{inc := Inc, n := N}, #{K := #{inc := Inc0, n := N0}}} -> {Inc, N} > {Inc0, N0};
            {#{inc := Inc}, #{}} -> true;
            {_, _} -> false
        end,
    W#{
        net := Net -- [M],
        status :=
            case Newer of
                true -> Status#{K => Row};
                false -> Status
            end
    };
move(read, #{status := Status, kept := Before, units := Units, admitter := A0} = W0) ->
    W = admitter_input({observed, #{rows => Status}}, W0#{held := Status}),
    #{kept := After, admitter := A} = W,
    Adopted = [{K, X} || K := {1, {bound, X}} <- After, not is_map_key(K, Before)],
    Twice = [{K, X, J} || {K, X} <- Adopted, J := U <- Units, J =/= K, owner(U) =:= X],
    Blamed = chryso_pool_admit:tally(A) =/= chryso_pool_admit:tally(A0),
    Was = chryso_pool_admit:tally(A0),
    Unearned = [
        X
     || X := N <- chryso_pool_admit:tally(A),
        N > maps:get(X, Was, 0),
        [] =:= [K || K := #{phase := quarantined, owner := O} <- Status, O =:= X]
    ],
    check(
        [{{adopted_twice, Twice}, Twice =:= []}, {{blamed_another, Unearned}, Unearned =:= []}],
        seen([adopted || Adopted =/= []] ++ [blamed || Blamed], W)
    );
move({look, K}, #{slots := Slots, seq := Seq} = W) ->
    unit_input(K, {observed, slot_world:fact(Seq, maps:get(K, Slots))}, W#{seq := Seq + 1});
move({answer, K}, #{slots := Slots, units := Units} = W) ->
    U = maps:get(K, Units),
    Out = chryso_slot_life:out(chryso_slot_unit:life(U)),
    {Answer, S} = slot_world:answer(Out, owner(U), maps:get(K, Slots)),
    W1 = W#{slots := Slots#{K := S}},
    move(
        {look, K},
        case Answer of
            none -> W1;
            _ -> unit_input(K, Answer, W1)
        end
    );
move({intent, Intent}, #{admitter := A, kept := Kept, held := Held, hits := Hits} = W0) ->
    #{settings := {_, Poison}} = W0,
    case chryso_pool_admit:admit(Intent, A) of
        {ok, Reply, Events} ->
            W1 = lists:foldl(fun admitter_input/2, W0, Events),
            W2 =
                case Intent of
                    {pardon, X} -> W1#{hits := maps:remove(X, Hits)};
                    _ -> W1
                end,
            Placed =
                case {Intent, Reply, Events} of
                    {{assign, X1, Class}, {assigned, K}, [_ | _]} -> [{X1, Class, K}];
                    _ -> []
                end,
            check(
                [
                    {
                        {not_the_lowest_free, Placed},
                        [P || {_, Class1, K1} = P <- Placed, K1 =/= lowest_free(Class1, Kept, Held)] =:=
                            []
                    },
                    {
                        {poisoned_placed, Placed},
                        [P || {X2, _, _} = P <- Placed, maps:get(X2, Hits, 0) >= Poison] =:= []
                    }
                ],
                replied(Intent, {ok, Reply}, class(Reply, Events), W2)
            );
        {error, Why} ->
            replied(Intent, {error, Why}, Why, W0)
    end;
move({release_owned, P}, #{units := Units} = W) ->
    %% The workload of the `P`th ready unit in slot order, or of the `P`th
    %% that owns one: a second release then meets the budget, not `not_ready`.
    Owning = [U || {_K, U} <- lists:sort(maps:to_list(Units)), owner(U) =/= none],
    case {[owner(U) || U <- Owning, phase(U) =:= ready], [owner(U) || U <- Owning]} of
        {[], []} -> W;
        {[], Owned} -> move({intent, {release, lists:nth(P rem length(Owned) + 1, Owned)}}, W);
        {Ready, _} -> move({intent, {release, lists:nth(P rem length(Ready) + 1, Ready)}}, W)
    end;
move({assign_again, K, Class}, #{last := Last} = W) ->
    %% The workload slot `K`'s unit last owned.
    case Last of
        #{K := X} -> move({intent, {assign, X, Class}}, W);
        #{} -> W
    end;
move({reclaim_quarantined, P}, #{units := Units} = W) ->
    case [K || {K, U} <- lists:sort(maps:to_list(Units)), phase(U) =:= quarantined] of
        [] -> W;
        Held -> move({intent, {reclaim, lists:nth(P rem length(Held) + 1, Held)}}, W)
    end;
move({quarantine_owned, P}, #{units := Units} = W) ->
    case [K || {K, U} <- lists:sort(maps:to_list(Units)), owner(U) =/= none] of
        [] -> W;
        Owning -> move({quarantine, lists:nth(P rem length(Owning) + 1, Owning)}, W)
    end;
move({lose, P}, #{net := Net} = W) ->
    case Net of
        [] -> W;
        _ -> W#{net := Net -- [lists:nth(P rem length(Net) + 1, Net)]}
    end;
move({repeat, P}, #{net := Net} = W) ->
    case Net of
        [] -> W;
        _ -> W#{net := Net ++ [lists:nth(P rem length(Net) + 1, Net)]}
    end;
move({fault, K}, #{slots := Slots} = W) ->
    W#{slots := Slots#{K := slot_world:fault(maps:get(K, Slots))}};
move({quarantine, K}, #{slots := Slots, units := Units, hits := Hits} = W) ->
    U = maps:get(K, Units),
    S = maps:get(K, Slots),
    case {phase(U), slot_world:state(S)} of
        {Phase, {live, _}} when Phase =/= stopping ->
            W#{
                slots := Slots#{K := slot_world:quarantine(S)},
                quarantines := maps:get(quarantines, W) + 1,
                hits :=
                    case owner(U) of
                        none -> Hits;
                        X -> Hits#{X => maps:get(X, Hits, 0) + 1}
                    end
            };
        {_, _} ->
            W
    end;
move({gone, K}, #{slots := Slots} = W) ->
    W#{slots := Slots#{K := slot_world:gone(maps:get(K, Slots))}};
move({crash_u, K}, #{units := Units, net := Net, status := Status, timers := Timers} = W) ->
    case away(K, W) of
        true ->
            W;
        false ->
            W#{
                units := Units#{K := fresh(K, inc(maps:get(K, Units)) + 1)},
                timers := maps:remove(K, Timers),
                net := [M || M <- Net, element(2, M) =/= K],
                status := maps:remove(K, Status)
            }
    end;
move({vacate, K}, #{units := Units, net := Net, status := Status, timers := Timers} = W) ->
    %% The unit ends: every row it sent is in, the last one stays.
    U = maps:get(K, Units),
    case chryso_slot_unit:done(U) andalso not away(K, W) of
        true ->
            seen([vacated], W#{
                away := [K | maps:get(away, W)],
                timers := maps:remove(K, Timers),
                net := [M || M <- Net, not (element(1, M) =:= row andalso element(2, M) =:= K)],
                status := Status#{K => chryso_slot_unit:row(U)}
            });
        false ->
            W
    end;
move({start, K}, #{units := Units, away := Away} = W) ->
    case away(K, W) of
        true ->
            seen([started], W#{
                units := Units#{K := fresh(K, inc(maps:get(K, Units)) + 1)}, away := Away -- [K]
            });
        false ->
            W
    end;
move({start_wanted, K}, W) ->
    case away(K, W) andalso wanted(K, W) of
        true -> move({start, K}, W);
        false -> W
    end;
move(crash_a, #{settings := Settings, kept := Kept} = W) ->
    seen(
        [recalled || map_size(Kept) > 0],
        admitter_input({recalled, Kept}, W#{
            admitter := admitter(Settings), hits := #{}, held := #{}, restarted := true
        })
    );
move(reset, #{settings := Settings, units := Units} = W) ->
    W#{
        admitter := admitter(Settings),
        kept := #{},
        units := #{K => fresh(K, inc(U) + 1) || K := U <- Units},
        status := #{},
        held := #{},
        net := [],
        away := [],
        timers := #{},
        hits := #{},
        restarted := true
    };
move({tick, Dt}, #{now := Now0} = W) ->
    Now = Now0 + Dt,
    admitter_input(
        {tick, Now},
        lists:foldl(
            fun(K, Acc) -> overdue(K, unit_input(K, {tick, Now}, Acc)) end, W#{now := Now}, ?SLOTS
        )
    );
move({drained, K}, #{slots := Slots} = W) ->
    %% S48: no drain of a slot Root quarantined completes.
    case slot_world:state(maps:get(K, Slots)) of
        {quarantined, _} -> W;
        _ -> admitted(K, drain_complete, W)
    end;
move({hung, K}, W) ->
    admitted(K, hung, W);
move({lost, K}, W) ->
    case chryso_slot_life:out(chryso_slot_unit:life(unit(K, W))) of
        none -> W;
        {_, Ref, _} -> unit_input(K, {deadline, Ref}, W)
    end.

%% The engine's timer: a command still out past its deadline is given up.
overdue(K, #{timers := Timers, now := Now} = W) ->
    case {chryso_slot_life:out(chryso_slot_unit:life(unit(K, W))), Timers} of
        {{_, Ref, _}, #{K := {Ref, At}}} when At =< Now -> unit_input(K, {deadline, Ref}, W);
        {_, _} -> W
    end.

%% What a unit admits for itself.
admitted(K, Kind, W) ->
    U = unit(K, W),
    Intent = {Kind, chryso_slot_life:generation(chryso_slot_unit:life(U))},
    case chryso_slot_unit:admit(Intent, U) of
        {ok, ok, Events} -> lists:foldl(fun(E, Acc) -> unit_input(K, E, Acc) end, W, Events);
        {error, _} -> W
    end.

class({assigned, _}, []) -> repeated;
class({Kind, _}, _) -> Kind;
class(pardoned, _) -> pardoned.

replied(Intent, Reply, Class, #{replies := Replies} = W) ->
    seen([Class], W#{replies := [{Intent, Reply} | Replies]}).

seen(Tags, #{seen := Seen} = W) ->
    W#{seen := Tags ++ Seen}.

check(Checks, #{wrong := Wrong} = W) ->
    W#{wrong := Wrong ++ [What || {What, false} <- Checks]}.

%% Q3, from the reading held and the table kept.
lowest_free(Class, Kept, Held) ->
    Free = [
        K
     || {K, C} <- lists:enumerate(0, ?CLASSES),
        C =:= Class,
        #{K := {Seq, _}} <- [Kept],
        #{K := #{applied := Applied, phase := unassigned}} <- [Held],
        Applied =:= Seq
    ],
    case Free of
        [] -> none;
        _ -> lists:min(Free)
    end.

%% One input to a unit through the engine's step. Rows join the messages.
unit_input(K, Input, #{units := Units, net := Net, timers := Timers, away := Away} = W) ->
    unit_input(lists:member(K, Away), K, Input, Units, Net, Timers, W).

unit_input(true, _K, _Input, _Units, _Net, _Timers, W) ->
    W;
unit_input(false, K, Input, Units, Net, Timers, W) ->
    U0 = maps:get(K, Units),
    {_Wake, Effects, U} = chryso_reconciler:step(chryso_slot_unit, Input, U0),
    Commands = [E || E <- Effects, element(1, E) =/= publish],
    check(
        [
            {{command_before_told, K, Commands}, told(U) orelse Commands =:= []},
            {{applied_fell, K}, applied(U) >= applied(U0)}
        ],
        W#{
            units := Units#{K := U},
            net := Net ++ [{row, K1, R} || {publish, K1, R, _View} <- Effects],
            timers := maps:merge(Timers, #{K => {Ref, At} || {arm, Ref, At} <- Effects})
        }
    ).

%% One input to the admitter. Its keep is written before its tells go out.
admitter_input(Input, #{admitter := A0, kept := Kept0, net := Net} = W) ->
    {_Wake, Effects, A} = chryso_reconciler:step(chryso_pool_admit, Input, A0),
    Kept =
        case [T || {keep, T} <- Effects] of
            [] -> Kept0;
            [T | _] -> T
        end,
    Tells = [E || {tell, _, _, _} = E <- Effects],
    #{held := Held, quarantines := Quarantines, restarted := Restarted} = W,
    Blames = lists:sum(maps:values(chryso_pool_admit:tally(A))),
    check(
        [
            {
                {blamed_more_than_quarantined, Blames, Quarantines},
                Restarted orelse Blames =< Quarantines
            },
            {{kept_after_told, Effects}, Effects =:= [{keep, Kept} || Kept =/= Kept0] ++ Tells},
            {{table_not_kept, Input}, chryso_pool_admit:table(A) =:= Kept},
            {
                {told_what_is_not_kept, Tells},
                [T || {tell, K, Seq, Want} = T <- Tells, maps:get(K, Kept, none) =/= {Seq, Want}] =:=
                    []
            },
            {
                {told_a_unit_not_behind, Tells},
                [
                    T
                 || {tell, K, Seq, _} = T <- Tells,
                    not (is_map_key(K, Held) andalso maps:get(applied, maps:get(K, Held)) < Seq)
                ] =:= []
            }
        ],
        W#{admitter := A, kept := Kept, net := Net ++ Tells}
    ).

%% Q2, folded from the units and the kept table.
invariants(Move, #{kept := Kept, units := Units, slots := Slots, settings := {Limit, _}} = W) ->
    Owners = [{K, owner(U)} || K := U <- Units, owner(U) =/= none],
    Unwatched = [
        K
     || K <- maps:get(away, W),
        lists:member(element(1, slot_world:state(maps:get(K, Slots))), [live, quarantined])
    ],
    Bound = [X || _ := E <- Kept, X <- [workload(E)], X =/= none],
    Astray = [{K, X} || {K, X} <- Owners, workload(maps:get(K, Kept, none)) =/= X],
    Unfollowed = [
        {K, E}
     || K := U <- Units, E <- [maps:get(K, Kept, none)], not follows(E, U)
    ],
    Disrupting = [
        K
     || K := U <- Units,
        lists:member(phase(U), [draining, stopping]) orelse
            releasing(maps:get(K, Kept, none), U, maps:get(K, Slots))
    ],
    Cap =
        case Limit of
            {count, N} -> N;
            unlimited -> length(?SLOTS)
        end,
    check(
        [
            {{Move, kept_for_two_slots, Bound}, length(Bound) =:= length(lists:usort(Bound))},
            {
                {Move, owned_by_two_units, Owners},
                length(Owners) =:= length(lists:usort([X || {_, X} <- Owners]))
            },
            {{Move, owner_not_kept, Astray}, Astray =:= []},
            {{Move, entry_not_followed, Unfollowed}, Unfollowed =:= []},
            {{Move, worker_with_no_unit, Unwatched}, Unwatched =:= []},
            {{Move, over_budget, Disrupting}, length(Disrupting) =< Cap}
        ],
        W
    ).

follows(none, U) ->
    not told(U);
follows({Seq, Want}, U) ->
    %% A slot Root gave up owns nothing, whatever its entry says.
    applied(U) =< Seq andalso
        (applied(U) < Seq orelse phase(U) =:= gone orelse
            case Want of
                {bound, X} -> owner(U) =:= X;
                free -> owner(U) =:= none;
                _ -> true
            end).

releasing({Seq, {release, _}}, U, S) ->
    applied(U) < Seq andalso element(1, slot_world:state(S)) =/= quarantined;
releasing(_Entry, _U, _S) ->
    false.

%% Deliver, oldest first, and read, until a reading sends nothing.
through(W) ->
    through(W, ?THROUGH).

through(#{wrong := [_ | _]} = W, _Left) ->
    W;
through(#{wrong := Wrong} = W, 0) ->
    W#{wrong := Wrong ++ [never_delivered_through]};
through(#{net := [M | _]} = W, Left) ->
    through(step({deliver, M}, W), Left - 1);
through(W0, Left) ->
    case step(read, W0) of
        #{net := []} = W -> W;
        W -> through(W, Left - 1)
    end.

%% S3's procedure: every done unit ended, every wanted one started, every
%% command answered, every drain's gate opened, the clock moved `?PACE` a
%% round, until nothing is pending.
settle(W) ->
    settle(W, 1).

settle(#{wrong := [_ | _]} = W, _Round) ->
    W;
settle(#{wrong := Wrong} = W, Round) when Round > ?ROUNDS ->
    W#{wrong := Wrong ++ [{not_settled, observation(W)}]};
settle(W0, Round) ->
    W1 = lists:foldl(
        fun(K, Acc) ->
            through(run(Acc, [{vacate, K}, {start_wanted, K}, {drained, K}, {answer, K}]))
        end,
        through(W0),
        ?SLOTS
    ),
    W = through(step({tick, ?PACE}, W1)),
    case quiet(W) of
        true -> W#{rounds => Round};
        false -> settle(W, Round + 1)
    end.

quiet(#{units := Units, kept := Kept, slots := Slots, net := Net} = W) ->
    Net =:= [] andalso
        lists:all(
            fun({K, U}) ->
                Life = chryso_slot_unit:life(U),
                {State, _} = slot_world:state(maps:get(K, Slots)),
                %% A unit is away exactly when it is done, and then not wanted.
                away(K, W) =:= chryso_slot_unit:done(U) andalso
                    not (away(K, W) andalso wanted(K, W)) andalso
                    chryso_slot_life:out(Life) =:= none andalso
                    case {phase(U), maps:get(K, Kept, none)} of
                        {unassigned, {Seq, free}} -> applied(U) =:= Seq andalso State =/= live;
                        {ready, {Seq, {bound, _}}} -> applied(U) =:= Seq;
                        {quarantined, {Seq, {bound, _}}} -> applied(U) =:= Seq;
                        {gone, {_, free}} -> true;
                        {_, _} -> false
                    end
            end,
            maps:to_list(Units)
        ).

%% --- Q1's two systems -------------------------------------------------------------

%% The first input after which the two differ, and the answers met.
compare(Mask, Settings, Rows, Inputs) ->
    F0 = fleet_start(Settings, Rows),
    S0 = booted(Settings, Rows),
    {Wrong, Seen, _, _} = lists:foldl(
        fun
            (Input, {[], Seen, F, S}) ->
                {FReply, F1} = fleet_input(Input, F),
                S1 = through(step(Input, S)),
                SReply =
                    case Input of
                        {intent, _} -> reply(S1);
                        _ -> none
                    end,
                {
                    [{Input, reply, FReply, SReply} || FReply =/= SReply] ++
                        differ(Mask, Input, F1, S1),
                    [answer(FReply) || FReply =/= none] ++ Seen,
                    F1,
                    S1
                };
            (_Input, Found) ->
                Found
        end,
        {differ(Mask, boot, F0, S0), [], F0, S0},
        Inputs
    ),
    {Wrong, Seen}.

answer({ok, {Kind, _}}) -> Kind;
answer({ok, Reply}) -> Reply;
answer({error, Why}) -> Why.

differ(Mask, Input, #{fleet := M, slots := FSlots0}, #{units := Units, slots := SSlots0} = S) ->
    #{wrong := Wrong} = S,
    #{conditions := FConds0, wake := FWake} = chryso_slot_fleet:report(M),
    Reports = [chryso_slot_unit:report(U) || _ := U <- Units],
    SConds0 = lists:foldl(fun(#{conditions := C}, Acc) -> maps:merge(Acc, C) end, #{}, Reports),
    SWake = chryso_wake:all([Wake || #{wake := Wake} <- Reports]),
    FViews = #{K => seen_as(Mask, V) || K := V <- chryso_slot_fleet:view(M)},
    SViews =
        #{
            K => seen_as(Mask, chryso_slot_life:view(chryso_slot_unit:life(U)))
         || K := U <- Units
        },
    [FSlots, SSlots] = [#{K => seen_as(Mask, X) || K := X <- Xs} || Xs <- [FSlots0, SSlots0]],
    [FConds, SConds] = [
        #{K => #{Name => seen_as(Mask, C) || Name := C <- Cs} || K := Cs <- Conds}
     || Conds <- [FConds0, SConds0]
    ],
    [{Input, split, [], Wrong} || Wrong =/= []] ++
        [
            {Input, {view, K, Key}, maps:get(Key, FV), maps:get(Key, maps:get(K, SViews))}
         || K := FV <- FViews,
            Key <- maps:keys(FV),
            maps:get(Key, FV) =/= maps:get(Key, maps:get(K, SViews))
        ] ++
        [{Input, root, FSlots, SSlots} || FSlots =/= SSlots] ++
        [{Input, conditions, FConds, SConds} || FConds =/= SConds] ++
        [{Input, wake, FWake, SWake} || FWake =/= SWake].

%% `order` leaves out what a generation's value decides, and keeps the rest.
seen_as(exact, X) ->
    X;
seen_as(order, #{out := Out} = View) ->
    Masked = maps:without([gen, crc, root, worker], View),
    Masked#{
        out :=
            case Out of
                {Kind, Ref, _G} -> {Kind, Ref};
                none -> none
            end,
        root_state => maps:get(state, maps:get(root, View), none)
    };
seen_as(order, #{identity := Identity} = Slot) ->
    (maps:without([gen], Slot))#{
        identity :=
            case Identity of
                #{workload := X} -> X;
                none -> none
            end
    };
seen_as(order, #{observed_generation := _} = Condition) ->
    maps:without([observed_generation], Condition).

fleet_start({Limit, Poison}, Rows) ->
    {ok, M} = chryso_slot_fleet:init(#{
        classes => ?CLASSES,
        budgets => [#{limit => Limit, window => always}],
        poison_budget => Poison,
        life => slot_world:config()
    }),
    Slots = maps:from_list([{K, slot_world:new(K, R)} || {K, R} <- lists:zip(?SLOTS, Rows)]),
    F = #{fleet => M, slots => Slots, timers => #{}, seq => 1, now => 0},
    fleet_see(?SLOTS, F).

%% One snapshot of some slots.
fleet_see(Ks, #{slots := Slots, seq := Seq} = F) ->
    Facts = [slot_world:fact(Seq, maps:get(K, Slots)) || K <- Ks],
    fleet_feed(
        {observed, #{slots => Facts, fence => #{root_generation => 1, seq => Seq}}},
        F#{seq := Seq + 1}
    ).

fleet_feed(Input, #{fleet := M0, timers := Timers} = F) ->
    {_Wake, Effects, M} = chryso_reconciler:step(chryso_slot_fleet, Input, M0),
    F#{
        fleet := M,
        timers := maps:merge(Timers, #{K => {{K, N}, At} || {arm, {K, N}, At} <- Effects})
    }.

fleet_overdue(K, #{fleet := M, timers := Timers, now := Now} = F) ->
    case {chryso_slot_life:out(chryso_slot_fleet:life(K, M)), Timers} of
        {{_, Ref, _}, #{K := {Ref, At}}} when At =< Now -> fleet_feed({to, K, {deadline, Ref}}, F);
        {_, _} -> F
    end.

fleet_admit(Intent, #{fleet := M} = F) ->
    case chryso_slot_fleet:admit(Intent, M) of
        {ok, Reply, Events} -> {{ok, Reply}, lists:foldl(fun fleet_feed/2, F, Events)};
        {error, Why} -> {{error, Why}, F}
    end.

fleet_input({intent, Intent}, F) ->
    fleet_admit(Intent, F);
fleet_input({look, K}, F) ->
    {none, fleet_see([K], F)};
fleet_input({answer, K}, #{fleet := M, slots := Slots} = F) ->
    Life = chryso_slot_fleet:life(K, M),
    {Answer, S} = slot_world:answer(
        chryso_slot_life:out(Life), chryso_slot_life:owner(Life), maps:get(K, Slots)
    ),
    F1 = F#{slots := Slots#{K := S}},
    {none,
        fleet_see(
            [K],
            case Answer of
                none -> F1;
                _ -> fleet_feed({to, K, Answer}, F1)
            end
        )};
fleet_input({fault, K}, #{slots := Slots} = F) ->
    {none, F#{slots := Slots#{K := slot_world:fault(maps:get(K, Slots))}}};
fleet_input({quarantine, K}, #{fleet := M, slots := Slots} = F) ->
    S = maps:get(K, Slots),
    case {chryso_slot_life:phase(chryso_slot_fleet:life(K, M)), slot_world:state(S)} of
        {Phase, {live, _}} when Phase =/= stopping ->
            {none, F#{slots := Slots#{K := slot_world:quarantine(S)}}};
        {_, _} ->
            {none, F}
    end;
fleet_input({tick, Dt}, #{now := Now0} = F) ->
    Now = Now0 + Dt,
    {none, lists:foldl(fun fleet_overdue/2, fleet_feed({tick, Now}, F#{now := Now}), ?SLOTS)};
fleet_input({Kind, K}, #{fleet := M, slots := Slots} = F) when Kind =:= drained; Kind =:= hung ->
    G = chryso_slot_life:generation(chryso_slot_fleet:life(K, M)),
    case {Kind, slot_world:state(maps:get(K, Slots))} of
        {drained, {quarantined, _}} ->
            {none, F};
        {drained, _} ->
            {_, F1} = fleet_admit({drain_complete, K, G}, F),
            {none, F1};
        {hung, _} ->
            {_, F1} = fleet_admit({hung, K, G}, F),
            {none, F1}
    end.
