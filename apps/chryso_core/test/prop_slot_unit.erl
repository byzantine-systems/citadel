-module(prop_slot_unit).
-moduledoc """
`chryso_slot_unit`: one `chryso_slot_life` behind a gate.

A run drives one unit through a simulated slot (`slot_world`): reads, tells
numbered around the unit's applied number, commands answered or lost,
faults, quarantines, drains, hang reports and the clock. No world here
quarantines a stopping slot (S48).

- **S2** the unit is a bare life that absorbs every input, plans only once
  told, and takes a tell by the table of `specs/fleet`'s `take`, restated
  here over Root's row as last read.
- **Q4** no command before the first tell. Anchors: told `free` under a
  live row, its next command is the STOP; told `{bound, W}` there, it stops
  the old incarnation, then commits and starts above it.
- **R2** a tell taken twice is taken once, also across a plan, and a tell
  at or below the applied number changes nothing.
- **W61** nothing before the first readable read: no row, no tell taken.
- **Rows** once read, every read is answered by one row, the last effect,
  numbered one above the last; a row goes out when it changed and at no
  other time, and planning twice plans once.
- **Views** a row carries the unit's view as that plan left it, and also
  goes out when the view less its clock changed, so a tick that fires no
  timer publishes nothing.
- **Late or early** after its first read, told before or after a run of
  reads, the unit settles in the same phase with the same owner.
- **Vacant** a row says `vacated`, and `done/1` holds after that plan and
  not before it, exactly when the unit was told, owns nothing, has no
  command out and Root's row as last read is stopped or never started.
  Anchors: told `free` under such a row it is done by that plan; under a
  live row only once the STOP was answered and a read shows it.
- **Replaced** a done unit is not wanted under the entry it applied, is
  wanted under any later one, and a fresh unit told that entry settles as
  the old one would have.
- **Wanted** `wanted/3` is false only for a vacated row, a table number at
  or below its applied one and Root stopped or never started.

| Planted defect | Caught by |
|---|---|
| the life's plan taken before the first tell | prop_no_command_before_told |
| a tell at the applied number taken again | prop_a_tell_taken_twice_is_taken_once |
| a release told to a quarantined unit left unapplied | prop_a_unit_is_its_life_behind_a_gate |
| a release applied as nothing while the identity names it | prop_a_unit_is_its_life_behind_a_gate, prop_told_late_or_early |
| a tell taken before the first read | prop_nothing_before_the_first_read |
| a row published before the first read | prop_nothing_before_the_first_read |
| a row only when a read found it changed | prop_a_unit_is_its_life_behind_a_gate |
| the quarantine number kept across a new binding | prop_a_unit_is_its_life_behind_a_gate |
| `free` applied in any phase | prop_a_unit_is_its_life_behind_a_gate |
| a hang report admitted at any generation | prop_a_unit_is_its_life_behind_a_gate |
| a view published only when the row changes | prop_a_unit_is_its_life_behind_a_gate |
| the view taken before the life's plan | prop_a_unit_is_its_life_behind_a_gate |
| the clock left in the view compared | prop_a_unit_is_its_life_behind_a_gate |
| done before Root shows the slot stopped | prop_done_waits_for_root_to_show_the_stop |
| done before the first tell | prop_no_command_before_told, prop_told_free_under_a_stopped_row_is_done |
| done with a command out | prop_a_unit_is_its_life_behind_a_gate |
| done before the plan that publishes the row (W77) | prop_a_unit_is_its_life_behind_a_gate (`done_by_a_plan`) |
| a row that never says `vacated` | prop_told_free_under_a_stopped_row_is_done |
| wanted without the table's number | prop_wanted_unless_vacated_and_current, prop_a_done_unit_replaced_settles_the_same |
| every slot always wanted | prop_wanted_unless_vacated_and_current |
| wanted without Root's row | prop_wanted_unless_vacated_and_current |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_a_unit_is_its_life_behind_a_gate/0,
    prop_nothing_before_the_first_read/0,
    prop_no_command_before_told/0,
    prop_told_free_stops_a_worker_nobody_owns/0,
    prop_told_bound_stops_then_commits_above/0,
    prop_a_tell_taken_twice_is_taken_once/0,
    prop_told_late_or_early/0,
    prop_told_free_under_a_stopped_row_is_done/0,
    prop_done_waits_for_root_to_show_the_stop/0,
    prop_a_done_unit_replaced_settles_the_same/0,
    prop_wanted_unless_vacated_and_current/0,
    prop_every_tell_is_reached/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(K, 2).
-define(WORKLOADS, [a, b, c]).
%% What a batch of runs must meet: `{Want, Outcome, Phase, Root}` of a tell.
-define(TELLS, [
    unread,
    stale,
    {free, applied, unassigned, other},
    {free, not_yet, starting, other},
    {bound, applied, unassigned, other},
    {bound, applied, unassigned, quarantined},
    {bound, not_yet, ready, other},
    {release, applied, ready, other},
    {release, applied, quarantined, quarantined},
    {release, applied, unassigned, quarantined},
    {release, told, unassigned, other},
    {release, applied, unassigned, other},
    {release, not_yet, starting, other},
    {reclaim, applied, quarantined, quarantined},
    {reclaim, applied, unassigned, quarantined},
    {reclaim, applied, unassigned, other},
    {reclaim, not_yet, ready, other}
]).
-define(PHASES, [unassigned, starting, ready, draining, stopping, backoff, quarantined, gone]).

%% S2, the tell table, the rows and the quarantine number, step by step.
prop_a_unit_is_its_life_behind_a_gate() ->
    numtests(
        500,
        ?FORALL(
            {Row, Actions},
            {row(), actions()},
            begin
                #{wrong := Wrong, seen := Seen} = run(start(Row), Actions),
                ?WHENFAIL(
                    io:format("{input, what, got, wanted}~n~0p~n", [Wrong]),
                    aggregate([C || C <- Seen, is_tuple(C), tuple_size(C) =:= 4], Wrong =:= [])
                )
            end
        )
    ).

%% W61: whatever comes before the first readable read leaves no trace.
prop_nothing_before_the_first_read() ->
    ?FORALL(
        {Row, Actions},
        {row(), list(oneof([{tell, delta(), want()}, {tick, 50}, unreadable, lost, {drained, 0}]))},
        begin
            #{unit := U, effects := Effects, wrong := Wrong} = run(start(Row), Actions),
            ?WHENFAIL(
                io:format("~0p~n~0p~n", [Effects, Wrong]),
                Effects =:= [] andalso Wrong =:= [] andalso
                    not chryso_slot_unit:told(U) andalso chryso_slot_unit:applied(U) =:= 0 andalso
                    not chryso_slot_unit:done(U)
            )
        end
    ).

%% Q4: with no tell, every effect is a row, none says vacated, and the unit
%% is never done.
prop_no_command_before_told() ->
    ?FORALL(
        {Row, Actions},
        {row(), list(untold())},
        begin
            #{effects := Effects, wrong := Wrong, unit := U} = run(start(Row), Actions),
            Commands = [E || E <- Effects, element(1, E) =/= publish],
            Vacated = [R || {publish, _, #{vacated := true} = R, _} <- Effects],
            ?WHENFAIL(
                io:format("~0p~n~0p~n~0p~n", [Commands, Vacated, Wrong]),
                Commands =:= [] andalso Vacated =:= [] andalso Wrong =:= [] andalso
                    not chryso_slot_unit:done(U)
            )
        end
    ).

%% Q4's first anchor: the gate opens onto the STOP of an incarnation nobody owns.
prop_told_free_stops_a_worker_nobody_owns() ->
    ?FORALL(
        {G, W, Reads},
        {range(1, 5), elements(?WORKLOADS), range(1, 3)},
        begin
            S0 = run(start({live, G, W}), lists:duplicate(Reads, look)),
            #{effects := Effects, unit := U} = input({tell, 1, free}, S0#{effects := []}),
            ?WHENFAIL(
                io:format("~0p~n", [Effects]),
                case Effects of
                    [{stop, ?K, Ref, G, #{}}, {arm, Ref, _} | _] ->
                        chryso_slot_unit:applied(U) =:= 1;
                    _ ->
                        false
                end
            )
        end
    ).

%% Q4's second anchor: bound under a live row, the old incarnation is stopped
%% before anything is committed, and the new generation is above it.
prop_told_bound_stops_then_commits_above() ->
    ?FORALL(
        {G, Old, W},
        {range(1, 5), elements(?WORKLOADS), elements(?WORKLOADS)},
        begin
            S0 = act(look, start({live, G, Old})),
            S1 = run(input({tell, 1, {bound, W}}, S0#{effects := []}), lists:duplicate(4, answer)),
            #{effects := Effects, unit := U, world := World} = S1,
            Life = chryso_slot_unit:life(U),
            Sent = [
                {element(1, E), element(4, E)}
             || E <- Effects, lists:member(element(1, E), [stop, commit, start])
            ],
            ?WHENFAIL(
                io:format("~0p~n", [Sent]),
                case Sent of
                    [{stop, G}, {commit, G1}, {start, G1}] when G1 > G ->
                        chryso_slot_life:phase(Life) =:= ready andalso
                            chryso_slot_life:owner(Life) =:= W andalso
                            slot_world:state(World) =:= {live, G1};
                    _ ->
                        false
                end
            )
        end
    ).

%% R2, on the model itself.
prop_a_tell_taken_twice_is_taken_once() ->
    ?FORALL(
        {Row, Actions, Delta, Want},
        {row(), actions(), delta(), want()},
        begin
            #{unit := U} = S = run(start(Row), Actions),
            Seq = chryso_slot_unit:applied(U) + Delta,
            T = {tell, Seq, resolve(Want, S)},
            Once = chryso_slot_unit:event(T, U),
            {_, Planned} = chryso_slot_unit:plan(Once),
            conjunction([
                {twice, chryso_slot_unit:event(T, Once) =:= Once},
                {across_a_plan, chryso_slot_unit:event(T, Planned) =:= Planned},
                {stale, Delta > 0 orelse Once =:= U},
                {rises, chryso_slot_unit:applied(Once) >= chryso_slot_unit:applied(U)}
            ])
        end
    ).

%% S2's second half. The world moves only by the unit's own commands here.
prop_told_late_or_early() ->
    ?FORALL(
        {Row, Want, Prefix},
        {row(), want(), list(oneof([look, answer, {tick, 20}]))},
        begin
            First = act(look, start(Row)),
            Tell = {tell, 1, Want},
            Early = settle(run(act(Tell, First), Prefix)),
            Late = settle(act(Tell, run(First, Prefix))),
            ?WHENFAIL(
                io:format("early ~0p~nlate  ~0p~n", [outcome(Early), outcome(Late)]),
                outcome(Early) =:= outcome(Late) andalso
                    maps:get(wrong, Early) =:= [] andalso maps:get(wrong, Late) =:= []
            )
        end
    ).

%% Vacant's first anchor: told `free` under a row Root never started or has
%% stopped, the unit is done by that plan, its one effect the row saying so.
prop_told_free_under_a_stopped_row_is_done() ->
    ?FORALL(
        {Row, Reads},
        {resting(), range(1, 3)},
        begin
            S0 = run(start(Row), lists:duplicate(Reads, look)),
            Before = chryso_slot_unit:done(maps:get(unit, S0)),
            #{effects := Effects, unit := U, wrong := Wrong} =
                input({tell, 1, free}, S0#{effects := []}),
            ?WHENFAIL(
                io:format("~0p~n~0p~n", [Effects, Wrong]),
                not Before andalso Wrong =:= [] andalso chryso_slot_unit:done(U) andalso
                    case Effects of
                        [{publish, ?K, #{vacated := true, applied := 1}, _}] -> true;
                        _ -> false
                    end
            )
        end
    ).

%% Vacant's second anchor: under a live row the unit is done neither when
%% told nor when Root answers the STOP, only once a read shows the slot stopped.
prop_done_waits_for_root_to_show_the_stop() ->
    ?FORALL(
        {G, W},
        {range(1, 5), elements(?WORKLOADS)},
        begin
            Told = input({tell, 1, free}, act(look, start({live, G, W}))),
            {Answer, World} = slot_world:answer(out(Told), owner(Told), maps:get(world, Told)),
            Answered = input(Answer, Told#{world := World}),
            #{effects := Effects, wrong := Wrong} = Read = act(look, Answered#{effects := []}),
            Done = [chryso_slot_unit:done(maps:get(unit, S)) || S <- [Told, Answered, Read]],
            ?WHENFAIL(
                io:format("~0p~n~0p~n~0p~n", [Done, Effects, Wrong]),
                Done =:= [false, false, true] andalso Wrong =:= [] andalso
                    case Effects of
                        [{publish, ?K, #{vacated := true}, _}] -> true;
                        _ -> false
                    end
            )
        end
    ).

%% Replaced: the done unit rests under its own entry, is wanted under the
%% next, and its successor settles that entry as it would have.
prop_a_done_unit_replaced_settles_the_same() ->
    ?FORALL(
        {Row, History, Want},
        {
            oneof([resting(), ?LET({G, W}, {range(1, 3), elements(?WORKLOADS)}, {live, G, W})]),
            oneof([fresh, owned]),
            want()
        },
        begin
            #{unit := U0, world := World} = S0 = vacated(Row, History),
            {Root, _} = slot_world:state(World),
            Last = chryso_slot_unit:row(U0),
            Applied = chryso_slot_unit:applied(U0),
            Tell = {tell, Applied + 1, resolve(Want, S0)},
            Old = settle(input(Tell, S0)),
            New = settle(input(Tell, act(look, replaced(S0)))),
            ?WHENFAIL(
                io:format("old ~0p~nnew ~0p~n", [outcome(Old), outcome(New)]),
                conjunction([
                    {done, chryso_slot_unit:done(U0)},
                    {rests, not chryso_slot_unit:wanted(Last, Applied, Root)},
                    {wanted_again, chryso_slot_unit:wanted(Last, Applied + 1, Root)},
                    {same, outcome(Old) =:= outcome(New)},
                    {newer, maps:get(inc, chryso_slot_unit:row(maps:get(unit, New))) =:= 2},
                    {clean, maps:get(wrong, Old) =:= [] andalso maps:get(wrong, New) =:= []}
                ])
            )
        end
    ).

%% A unit brought to done: told `free` at once, or after owning and letting go.
vacated(Row, fresh) ->
    settle(act({tell, 1, free}, act(look, start(Row))));
vacated(Row, owned) ->
    Ready = settle(act({tell, 1, {bound, a}}, act(look, start(Row)))),
    settle(act({drained, 0}, act({tell, 1, {release, a}}, Ready))).

%% The next incarnation over the same slot: nothing of the old unit is kept.
replaced(#{world := World, seq := Seq, wrong := Wrong}) ->
    S = start({unset, 0, none}),
    {ok, U} = chryso_slot_unit:init(#{slot => ?K, inc => 2, life => slot_world:config()}),
    S#{unit := U, world := World, seq := Seq, wrong := Wrong}.

%% Wanted, as its three reasons and their absence.
prop_wanted_unless_vacated_and_current() ->
    ?FORALL(
        {Vacated, Applied, Seq, Root},
        {
            boolean(),
            range(0, 3),
            oneof([none, range(0, 4)]),
            elements([unset, stopped, live, quarantined, gone, unknown])
        },
        begin
            {ok, U} = chryso_slot_unit:init(#{slot => ?K, inc => 1, life => slot_world:config()}),
            Row = (chryso_slot_unit:row(U))#{vacated := Vacated, applied := Applied},
            Moved = Seq =/= none andalso Seq > Applied,
            Running = not lists:member(Root, [unset, stopped]),
            conjunction([
                {no_row, chryso_slot_unit:wanted(none, Seq, Root)},
                {row,
                    chryso_slot_unit:wanted(Row, Seq, Root) =:=
                        (not Vacated orelse Moved orelse Running)}
            ])
        end
    ).

%% One batch from the run's own seed meets every row of the tell table, every
%% phase, a row sent for its view alone, a tick with and without one, and a
%% unit vacated before and after owning.
prop_every_tell_is_reached() ->
    numtests(
        1,
        ?FORALL(
            Cases,
            vector(400, {row(), resize(40, actions())}),
            begin
                Seen = lists:usort(
                    lists:append([maps:get(seen, run(start(R), A)) || {R, A} <- Cases])
                ),
                Views = [view_only, quiet_tick, loud_tick, {vacated, false}, {vacated, true}],
                Missing = (?TELLS ++ Views ++ [{phase, P} || P <- ?PHASES]) -- Seen,
                ?WHENFAIL(io:format("missing ~0p~n", [Missing]), Missing =:= [])
            end
        )
    ).

%% --- generators -------------------------------------------------------------------

%% Root's row at the start, and the workload the identity names there.
row() ->
    frequency([
        {3, {unset, 0, none}},
        {3, ?LET({G, W}, {range(1, 3), elements(?WORKLOADS)}, {live, G, W})},
        {2, ?LET({G, W}, {range(1, 3), elements(?WORKLOADS)}, {quarantined, G, W})},
        {1, ?LET({G, W}, {range(1, 3), elements(?WORKLOADS)}, {stopped, G, W})}
    ]).

%% A row Root is not running: never started, or stopped.
resting() ->
    oneof([
        {unset, 0, none},
        ?LET({G, W}, {range(1, 3), elements(?WORKLOADS)}, {stopped, G, W})
    ]).

%% Long runs: a slot takes four answers from its tell to ready.
actions() ->
    ?SIZED(Size, resize(Size * 3, list(action()))).

action() ->
    frequency([
        {90, answer},
        {18, look},
        {54, {tell, delta(), want()}},
        {9, lost},
        {9, fault},
        {9, quarantine},
        {18, {tick, oneof([1, 50, 500])}},
        {18, {drained, range(0, 1)}},
        {6, {hung, range(0, 1)}},
        {6, unreadable},
        {1, gone}
    ]).

untold() ->
    frequency([
        {6, look},
        {2, answer},
        {2, fault},
        {2, quarantine},
        {3, {tick, oneof([1, 50, 500])}},
        {2, {drained, 0}},
        {1, {hung, 0}},
        {1, unreadable},
        {1, lost}
    ]).

%% A tell's number against the unit's applied one: mostly the next.
delta() ->
    frequency([{8, 1}, {1, 2}, {2, 0}, {1, -1}]).

want() ->
    frequency([
        {2, free},
        {5, {bound, workload()}},
        {4, {release, workload()}},
        {3, {reclaim, workload()}}
    ]).

%% `named` is the workload the slot's identity names when the tell is made.
workload() ->
    frequency([{3, named}, {1, elements(?WORKLOADS)}]).

%% --- a run ------------------------------------------------------------------------

start(Row) ->
    Config = slot_world:config(),
    {ok, U} = chryso_slot_unit:init(#{slot => ?K, inc => 1, life => Config}),
    #{
        unit => U,
        world => slot_world:new(?K, Row),
        seq => 1,
        now => 0,
        n => 0,
        ref => #{
            life => chryso_slot_life:new(?K, Config, 0),
            read => false,
            told => false,
            applied => 0,
            root => unknown,
            names => none,
            quarantines => 0,
            %% Whether this unit ever owned a workload.
            owned => false,
            published => none
        },
        effects => [],
        wrong => [],
        seen => []
    }.

run(S, Actions) ->
    lists:foldl(fun act/2, S, Actions).

act(look, #{world := World, seq := Seq} = S) ->
    input({observed, slot_world:fact(Seq, World)}, S#{seq := Seq + 1});
act(unreadable, S) ->
    input({observed, unreadable}, S);
act({tell, Delta, Want}, #{unit := U} = S) ->
    input({tell, chryso_slot_unit:applied(U) + Delta, resolve(Want, S)}, S);
act(answer, #{world := World0} = S) ->
    {Answer, World} = slot_world:answer(out(S), owner(S), World0),
    act(look, input(Answer, S#{world := World}));
act(lost, S) ->
    case out(S) of
        none -> S;
        {_, Ref, _} -> input({deadline, Ref}, S)
    end;
act(fault, #{world := World} = S) ->
    act(look, S#{world := slot_world:fault(World)});
act(quarantine, #{world := World} = S) ->
    case phase(S) of
        stopping -> S;
        _ -> act(look, S#{world := slot_world:quarantine(World)})
    end;
act(gone, #{world := World} = S) ->
    act(look, S#{world := slot_world:gone(World)});
act({tick, Dt}, #{now := Now} = S) ->
    input({tick, Now + Dt}, S#{now := Now + Dt});
act({drained, Off}, S) ->
    admit({drain_complete, gen(S) + Off}, S);
act({hung, Off}, S) ->
    admit({hung, gen(S) + Off}, S).

resolve({Kind, named}, #{world := #{identity := #{workload := W}}}) -> {Kind, W};
resolve({Kind, named}, _S) -> {Kind, a};
resolve(Want, _S) -> Want.

out(#{unit := U}) -> chryso_slot_life:out(chryso_slot_unit:life(U)).
owner(#{unit := U}) -> chryso_slot_life:owner(chryso_slot_unit:life(U)).
phase(#{unit := U}) -> chryso_slot_life:phase(chryso_slot_unit:life(U)).
gen(#{unit := U}) -> chryso_slot_life:generation(chryso_slot_unit:life(U)).

%% Answer and tick until nothing moves: backoffs are 40 ms at most.
settle(S) ->
    run(S, lists:append(lists:duplicate(40, [answer, {tick, 50}]))).

outcome(#{unit := U, world := World} = S) ->
    {State, _} = slot_world:state(World),
    {phase(S), owner(S), chryso_slot_unit:told(U), chryso_slot_unit:applied(U), State}.

%% What the unit admits for itself, against the rule restated.
admit(_Intent, #{wrong := [_ | _]} = S) ->
    S;
admit({Kind, G} = Intent, #{unit := U} = S) ->
    Holds =
        gen(S) =:= G andalso
            phase(S) =:=
                case Kind of
                    drain_complete -> draining;
                    hung -> ready
                end,
    case {chryso_slot_unit:admit(Intent, U), Holds} of
        {{ok, ok, [Intent]}, true} -> input(Intent, S);
        {{error, _}, false} -> S;
        {Got, _} -> S#{wrong := [{Intent, admit, Got, Holds}]}
    end.

%% One input through the engine's step, held to the reference.
input(none, S) ->
    S;
input(_Input, #{wrong := [_ | _]} = S) ->
    S;
input(Input, #{unit := U0, ref := R0, n := N0, effects := Before, seen := Seen} = S) ->
    {_Wake, Effects, U} = chryso_reconciler:step(chryso_slot_unit, Input, U0),
    Absorbed =
        case Input of
            {observed, Obs} -> chryso_slot_unit:observe(Obs, U0);
            _ -> chryso_slot_unit:event(Input, U0)
        end,
    {Class, Wanted, R1} = ref(Input, R0),
    Content = ref_row(R1),
    Shown = {Content, still(ref_view(R1))},
    Read = element(1, Input) =:= observed,
    Due = maps:get(read, R1) andalso (Read orelse Shown =/= maps:get(published, R1)),
    R =
        case Due of
            true -> R1#{published := Shown};
            false -> R1
        end,
    Life = maps:get(life, R),
    Why =
        case {Input, Due, maps:get(published, R1)} of
            {{tick, _}, false, _} -> [quiet_tick || maps:get(read, R1)];
            {{tick, _}, true, _} -> [loud_tick];
            {_, true, {Content, _}} when not Read -> [view_only];
            _ -> []
        end,
    Vacated = maps:get(vacated, Content),
    Checks = [
        {commands, [E || E <- Effects, element(1, E) =/= publish], Wanted},
        {done, chryso_slot_unit:done(U), Vacated},
        {done_by_a_plan, chryso_slot_unit:done(Absorbed) andalso not chryso_slot_unit:done(U0),
            false},
        {view, chryso_slot_unit:view(U), ref_view(R)},
        {row, maps:with(maps:keys(Content), chryso_slot_unit:row(U)), Content},
        {rows, rows(Effects, N0, U), Due},
        {again, chryso_slot_unit:plan(U), {[], U}},
        {ready, ready(U), chryso_slot_life:phase(Life) =:= ready}
    ],
    S#{
        unit := U,
        ref := R,
        n := N0 + length([x || {publish, _, _, _} <- Effects]),
        effects := Before ++ Effects,
        wrong := [{Input, What, Got, Want} || {What, Got, Want} <- Checks, Got =/= Want],
        seen :=
            Why ++ [{vacated, maps:get(owned, R)} || Vacated] ++
            [Class, {phase, chryso_slot_life:phase(Life)} | Seen]
    }.

%% Whether one row went out, last, current, numbered next, with the view.
rows(Effects, N0, U) ->
    Row = chryso_slot_unit:row(U),
    View = chryso_slot_unit:view(U),
    N1 = N0 + 1,
    case [P || P <- Effects, element(1, P) =:= publish] of
        [] ->
            maps:get(n, Row) =/= N0;
        [{publish, ?K, #{n := N1} = Row, View} = P] ->
            lists:last(Effects) =:= P;
        Other ->
            {bad, Other}
    end.

ready(U) ->
    #{conditions := #{?K := Conds}} = chryso_slot_unit:report(U),
    chryso_cond:status(ready, Conds).

%% --- the reference ----------------------------------------------------------------

%% A bare life: it absorbs every input, and plans only once told.
ref({observed, #{root := Root, worker := Worker, fence := Fence} = Fact}, R) ->
    Names =
        case {Fact, Root} of
            {#{identity := #{generation := G, workload := W}}, #{
                state := State, slot_generation := G
            }} when State =:= live; State =:= quarantined ->
                W;
            _ ->
                none
        end,
    planned(
        read,
        absorb([{observed, #{root => Root, worker => Worker, fence => Fence}}], R#{
            read := true, root := Root, names := Names
        })
    );
ref({observed, _}, R) ->
    planned(
        unreadable,
        absorb([{observed, #{root => unknown, worker => unknown, fence => none}}], R#{
            root := unknown
        })
    );
ref({tell, _, _}, #{read := false} = R) ->
    planned(unread, R);
ref({tell, Seq, _}, #{applied := Applied} = R) when Seq =< Applied ->
    planned(stale, R);
ref({tell, Seq, Want}, #{life := Life, root := Root, names := Names} = R0) ->
    Phase = chryso_slot_life:phase(Life),
    {Inputs, Outcome} = take(Phase, Root, Names, Want),
    R1 =
        case Inputs of
            [{adopt, _} | _] -> R0#{quarantines := 0, owned := true};
            _ -> R0
        end,
    R2 = absorb(Inputs, R1),
    R =
        case Outcome of
            applied -> R2#{told := true, applied := Seq};
            told -> R2#{told := true};
            not_yet -> R2
        end,
    Held =
        case Root of
            #{state := quarantined} -> quarantined;
            _ -> other
        end,
    planned({element(1, wanted(Want)), Outcome, Phase, Held}, R);
ref(Input, R) ->
    planned(other, absorb([Input], R)).

wanted(free) -> {free};
wanted(Want) -> Want.

%% `specs/fleet`'s `take`: the life's inputs a tell becomes, and whether it
%% is applied, only told (the slot owns the workload first) or not yet.
take(gone, _Root, _Names, _Want) ->
    {[], applied};
take(unassigned, _Root, _Names, free) ->
    {[], applied};
take(unassigned, _Root, _Names, {bound, W}) ->
    {[{adopt, W}], applied};
take(ready, _Root, _Names, {release, _}) ->
    {[release], applied};
take(quarantined, _Root, _Names, {release, _}) ->
    {[], applied};
take(unassigned, #{state := quarantined}, W, {release, W}) when W =/= none ->
    {[{adopt, W}], applied};
take(unassigned, _Root, W, {release, W}) when W =/= none -> {[{adopt, W}], told};
take(unassigned, _Root, _Names, {release, _}) ->
    {[], applied};
take(quarantined, _Root, _Names, {reclaim, _}) ->
    {[reclaim], applied};
take(unassigned, #{state := quarantined}, _Names, {reclaim, W}) ->
    {[{adopt, W}, reclaim], applied};
take(unassigned, _Root, _Names, {reclaim, _}) ->
    {[], applied};
take(_Phase, _Root, _Names, _Want) ->
    {[], not_yet}.

%% A quarantine is numbered by Root's count as the life moves into it.
absorb(Inputs, R) ->
    lists:foldl(
        fun(Input, #{life := L0, quarantines := Q, root := Root} = Acc) ->
            L = chryso_slot_life:absorb(Input, L0),
            Entered =
                chryso_slot_life:phase(L) =:= quarantined andalso
                    chryso_slot_life:phase(L0) =/= quarantined,
            Acc#{
                life := L,
                quarantines :=
                    case {Entered, Root} of
                        {true, #{lifetime := N}} -> N;
                        _ -> Q
                    end
            }
        end,
        R,
        Inputs
    ).

planned(Class, #{told := true, life := L0} = R) ->
    {Effects, L} = chryso_slot_life:plan(L0),
    {Class, Effects, R#{life := L}};
planned(Class, R) ->
    {Class, [], R}.

ref_view(#{life := L, told := Told, applied := Applied}) ->
    #{life => chryso_slot_life:view(L), told => Told, applied => Applied}.

%% The view less the clock every tick moves.
still(#{life := Life} = View) ->
    View#{life := maps:remove(now, Life)}.

ref_row(#{life := L, told := Told, applied := Applied, names := Names, quarantines := Q} = R) ->
    #{
        told => Told,
        applied => Applied,
        phase => chryso_slot_life:phase(L),
        owner => chryso_slot_life:owner(L),
        gen => chryso_slot_life:generation(L),
        names => Names,
        quarantines => Q,
        vacated =>
            Told andalso chryso_slot_life:phase(L) =:= unassigned andalso
            chryso_slot_life:out(L) =:= none andalso resting(maps:get(root, R))
    }.

%% Root's row as last read: stopped, or never started.
resting(#{state := State}) -> State =:= stopped orelse State =:= unset;
resting(_Unread) -> false.
