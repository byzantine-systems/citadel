-module(chryso_pool_admit).
-moduledoc """
Which workload each slot is for, decided from a summary of the pool: who
owns what, each slot's phase, the disruption budgets and the poison tally.
`decide/2` reads nothing else, so whoever holds those facts can admit.

- **S1**: on the summary of any fleet, `decide/2` answers as
  `chryso_slot_fleet:admit/2` does, with the same reply and the same change
  (`prop_pool_admit`).

A slot whose phase is not known is never free and never reclaimed.

As a `chryso_reconciler` it is the admitter of `specs/fleet`: it numbers what
it wants of each slot in a table and tells the slot's unit until the unit's
row shows that number applied. The row is the acknowledgement.

- **Kept before told**: `plan/1` emits `{keep, Table}` ahead of any tell made
  from a table not yet kept.
- **Once per row**: a unit is told an entry once from each row read, so a
  lost tell is repaired by the unit's next row and a refused one never loops.
- **R2**: a row read twice, or an older one, changes nothing.
- **Absent is not free**: a reading holds every row there is, and a slot it
  leaves out has no phase.
- **Blamed its own**: a tally rises only on a row whose unit is quarantined
  owning that workload, so a number a unit kept after letting go is never
  the next workload's.

The poison tally and the blamed numbers die with the admitter, so a restart
pardons. Laws in `prop_slot_split` and `prop_fleet_quint`.
""".
-behaviour(chryso_reconciler).

-export([decide/2]).
-export([init/1, observe/2, event/2, plan/1, report/1, phase/1, kind/1, transitions/0, admit/2]).
-export([table/1, kept/1, rows/1, tally/1, summary/1]).
-export_type([summary/0, intent/0, change/0, model/0, entry/0, table/0]).

-doc "What is wanted of a slot, numbered: a unit applies each number once.".
-type entry() :: {pos_integer(), chryso_slot_unit:want()}.

-doc "The entry of every slot a row was ever read for.".
-type table() :: #{non_neg_integer() => entry()}.

-doc "The admitter.".
-opaque model() :: #{
    classes := #{non_neg_integer() => non_neg_integer()},
    table := table(),
    %% What the last `{keep, _}` held.
    kept := table(),
    %% The newest row of each slot in the last reading.
    rows := #{non_neg_integer() => chryso_slot_unit:row()},
    %% The highest quarantine number blamed on each slot's workload.
    blamed := #{non_neg_integer() => non_neg_integer()},
    %% The row and entry each slot was last told from.
    told := #{non_neg_integer() => {non_neg_integer(), non_neg_integer(), pos_integer()}},
    poison := #{term() => pos_integer()},
    budgets := chryso_budget:budgets(),
    poison_budget := pos_integer() | infinity,
    now := non_neg_integer()
}.

-doc "What an admission depends on. `phases` may miss a slot whose phase is not known.".
-type summary() :: #{
    classes := #{non_neg_integer() => non_neg_integer()},
    owners := #{term() => non_neg_integer()},
    phases := #{non_neg_integer() => chryso_slot_life:phase()},
    budgets := chryso_budget:budgets(),
    now := non_neg_integer(),
    poison := #{term() => non_neg_integer()},
    poison_budget := pos_integer() | infinity
}.

-doc "An operator's intent.".
-type intent() ::
    {assign, term(), non_neg_integer()}
    | {release, term()}
    | {reclaim, non_neg_integer()}
    | {pardon, term()}.

-doc "What an admitted intent changes: `none` for the repeat of an assign.".
-type change() ::
    none
    | {bind, non_neg_integer(), term()}
    | {release, non_neg_integer(), term()}
    | {reclaim, non_neg_integer()}
    | {pardon, term()}.

-doc "Admit or refuse one intent. Any other term is a `bad_intent`.".
-spec decide(intent() | term(), summary()) -> {ok, term(), change()} | {error, atom()}.
decide({assign, W, Class}, #{owners := Owners, classes := Classes} = S) ->
    case Owners of
        #{W := K} when map_get(K, Classes) =:= Class -> {ok, {assigned, K}, none};
        #{W := _} -> {error, conflict};
        #{} -> place(W, Class, S)
    end;
decide({release, W}, #{owners := Owners} = S) ->
    case Owners of
        #{W := K} -> release(K, W, S);
        #{} -> {error, unknown_workload}
    end;
decide({reclaim, K}, #{classes := Classes, phases := Phases}) ->
    case {Classes, Phases} of
        {#{K := _}, #{K := quarantined}} -> {ok, {reclaimed, K}, {reclaim, K}};
        {#{K := _}, _} -> {error, not_quarantined};
        {_, _} -> {error, unknown_slot}
    end;
decide({pardon, W}, _S) ->
    {ok, pardoned, {pardon, W}};
decide(_Other, _S) ->
    {error, bad_intent}.

%% The lowest unassigned slot of the class (law L8), unless the workload's
%% slots were quarantined too often (law P1).
-spec place(term(), term(), summary()) -> {ok, term(), change()} | {error, atom()}.
place(W, Class, #{classes := Classes, phases := Phases, poison := Poison, poison_budget := Max}) ->
    Free = [K || K := C <- Classes, C =:= Class, maps:get(K, Phases, unknown) =:= unassigned],
    %% An infinite budget is an atom, which every integer is below.
    case {maps:get(W, Poison, 0) >= Max, Free} of
        {true, _} ->
            {error, poisoned};
        {false, []} ->
            {error, no_slot};
        {false, _} ->
            K = lists:min(Free),
            {ok, {assigned, K}, {bind, K, W}}
    end.

%% A stopping slot is still being disrupted (law G2).
-spec release(non_neg_integer(), term(), summary()) -> {ok, term(), change()} | {error, atom()}.
release(K, W, #{phases := Phases, budgets := Budgets, now := Now}) ->
    Ready = length([K1 || K1 := ready <- Phases]),
    Disrupting = length([K1 || K1 := P <- Phases, P =:= draining orelse P =:= stopping]),
    case maps:get(K, Phases, unknown) of
        ready ->
            case chryso_budget:allowed(Budgets, Ready + Disrupting, Disrupting, 0, Now) of
                0 -> {error, budget};
                _ -> {ok, {released, K}, {release, K, W}}
            end;
        _ ->
            {error, not_ready}
    end.

%% --- the table ----------------------------------------------------------------------

-doc "Build the admitter from validated params: no entry and no row.".
-spec init(term()) -> {ok, model()} | {error, {bad_config, atom()}}.
init(#{classes := Classes, budgets := Budgets, poison_budget := Poison}) when
    is_list(Classes), Classes =/= []
->
    case chryso_budget:new(Budgets) of
        {ok, B} ->
            {ok, #{
                classes => maps:from_list(lists:enumerate(0, Classes)),
                table => #{},
                kept => #{},
                rows => #{},
                blamed => #{},
                told => #{},
                poison => #{},
                budgets => B,
                poison_budget => Poison,
                now => 0
            }};
        {error, _} ->
            {error, {bad_config, budgets}}
    end;
init(_) ->
    {error, {bad_config, classes}}.

-doc """
Absorb a reading of every unit's row, lowest slot first (`specs/fleet`'s
`receive`). A slot the reading leaves out loses its row and keeps its entry.
""".
-spec observe(term(), model()) -> model().
observe(#{rows := Reading}, #{classes := Classes, rows := Rows0} = M) when is_map(Reading) ->
    Present = maps:with(maps:keys(Classes), Reading),
    lists:foldl(
        fun({K, Row}, Acc) -> read(K, Row, Acc) end,
        M#{rows := maps:with(maps:keys(Present), Rows0)},
        lists:sort(maps:to_list(Present))
    );
observe(_Unreadable, M) ->
    M.

%% A newer row: blame its quarantine once, on its owner, then settle the
%% entry it acknowledges. A slot with no entry adopts what its identity names.
read(K, #{inc := Inc, n := N, quarantines := Q} = Row, #{rows := Rows} = M) ->
    case Rows of
        #{K := #{inc := Inc0, n := N0}} when {Inc, N} =< {Inc0, N0} ->
            M;
        #{} ->
            #{table := Table, blamed := Blamed, poison := Poison} = M,
            Was = maps:get(K, Blamed, 0),
            Poison1 = blame(workload(maps:get(K, Table, none)), Q > Was, Row, Poison),
            Entry =
                case Table of
                    #{K := E} -> settled(E, Row);
                    #{} -> {1, adoption(Table, Row)}
                end,
            M#{
                rows := Rows#{K => Row},
                blamed := Blamed#{K => max(Was, Q)},
                table := Table#{K => Entry},
                poison := Poison1
            }
    end;
read(_K, _Malformed, M) ->
    M.

%% A new number is blamed on the workload its unit owns quarantined. One
%% left on a unit that let go is nobody's.
blame(W, true, #{phase := quarantined, owner := W}, Poison) when W =/= none ->
    Poison#{W => maps:get(W, Poison, 0) + 1};
blame(_W, _New, _Row, Poison) ->
    Poison.

%% What an applied entry has become. The number stays.
settled({Seq, _Want}, #{phase := gone}) ->
    {Seq, free};
settled({Seq, _Want}, #{applied := Seq, phase := unassigned}) ->
    {Seq, free};
settled({Seq, {release, _}} = E, #{applied := Seq, phase := Phase} = Row) when
    Phase =:= starting; Phase =:= backoff; Phase =:= ready; Phase =:= quarantined
->
    bound(E, Row);
settled({Seq, {reclaim, _}} = E, #{applied := Seq, phase := Phase} = Row) when
    Phase =:= starting; Phase =:= backoff; Phase =:= ready
->
    bound(E, Row);
settled(E, _Row) ->
    E.

bound(E, #{owner := none}) -> E;
bound({Seq, _Want}, #{owner := W}) -> {Seq, {bound, W}}.

adoption(Table, #{names := W}) when W =/= none ->
    case [K || K := E <- Table, workload(E) =:= W] of
        [] -> {bound, W};
        [_ | _] -> free
    end;
adoption(_Table, _Row) ->
    free.

workload({_Seq, {_Kind, W}}) -> W;
workload(_) -> none.

-doc """
Absorb the clock, an admitted change, or the table a previous admitter kept.
A kept table is taken only by an admitter that has read and decided nothing.
""".
-spec event(term(), model()) -> model().
event({tick, Now}, #{now := Then} = M) when is_integer(Now) ->
    M#{now := max(Now, Then)};
event({admitted, {bind, K, W}}, M) ->
    want(K, {bound, W}, M);
event({admitted, {release, K, W}}, M) ->
    want(K, {release, W}, M);
event({admitted, {reclaim, K}}, #{table := Table} = M) ->
    case Table of
        #{K := {_Seq, {reclaim, _}}} -> M;
        #{K := {_Seq, {_Kind, W}}} -> want(K, {reclaim, W}, M);
        #{} -> M
    end;
event({admitted, {pardon, W}}, #{poison := Poison} = M) ->
    M#{poison := maps:remove(W, Poison)};
event({recalled, Kept}, #{table := Table, rows := Rows, classes := Classes} = M) when
    map_size(Table) =:= 0, map_size(Rows) =:= 0
->
    case well_formed(Kept, Classes) of
        true -> M#{table := Kept, kept := Kept};
        false -> M
    end;
event(_Other, M) ->
    M.

want(K, Want, #{table := Table} = M) ->
    Seq =
        case Table of
            #{K := {N, _}} -> N + 1;
            #{} -> 1
        end,
    M#{table := Table#{K => {Seq, Want}}}.

%% One workload a slot at most, each entry numbered, each slot the pool's.
well_formed(Kept, Classes) when is_map(Kept) ->
    Entries = maps:to_list(Kept),
    Named = [W || {_, E} <- Entries, W <- [workload(E)], W =/= none],
    lists:all(
        fun
            ({K, {Seq, Want}}) ->
                is_map_key(K, Classes) andalso is_integer(Seq) andalso Seq > 0 andalso
                    case Want of
                        free -> true;
                        {Kind, _} -> lists:member(Kind, [bound, release, reclaim]);
                        _ -> false
                    end;
            (_) ->
                false
        end,
        Entries
    ) andalso length(Named) =:= length(lists:usort(Named));
well_formed(_Kept, _Classes) ->
    false.

-doc """
The table to keep, when it differs from what was kept, then one tell for
each slot whose row has not applied its entry and was not yet told it.
""".
-spec plan(model()) -> {[term()], model()}.
plan(#{table := Table, kept := Kept, rows := Rows, told := Told0} = M) ->
    Due = [
        {K, {Inc, N, Seq}, Want}
     || {K, {Seq, Want}} <- lists:sort(maps:to_list(Table)),
        #{K := #{inc := Inc, n := N, applied := Applied}} <- [Rows],
        Applied < Seq,
        maps:get(K, Told0, none) =/= {Inc, N, Seq}
    ],
    Told = lists:foldl(fun({K, Mark, _}, Acc) -> Acc#{K => Mark} end, Told0, Due),
    {
        [{keep, Table} || Table =/= Kept] ++
            [{tell, K, Seq, Want} || {K, {_, _, Seq}, Want} <- Due],
        M#{kept := Table, told := Told}
    }.

-doc "No condition of its own, and a wait while a row has an entry to apply.".
-spec report(model()) -> #{conditions := map(), wake := chryso_wake:wake()}.
report(#{table := Table, rows := Rows}) ->
    Waiting = [
        K
     || K := {Seq, _} <- Table, #{K := #{applied := Applied}} <- [Rows], Applied < Seq
    ],
    Wake =
        case Waiting of
            [] -> chryso_wake:converged();
            [_ | _] -> chryso_wake:wait()
        end,
    #{conditions => #{}, wake => Wake}.

-doc "Always `idle`: a tell has no answer but the unit's next row.".
-spec phase(model()) -> chryso_reconciler:phase().
phase(_M) -> idle.

-doc "The table column of an input.".
-spec kind(term()) -> chryso_reconciler:kind().
kind({observed, _}) -> observed;
kind({tick, _}) -> tick;
kind({admitted, _}) -> intent;
kind(_) -> recall.

-doc "Every allowed `{Phase, Kind, Phase}` move.".
-spec transitions() ->
    [{chryso_reconciler:phase(), chryso_reconciler:kind(), chryso_reconciler:phase()}].
transitions() ->
    [{idle, K, idle} || K <- [observed, tick, intent, recall]].

-doc "`decide/2` on the summary of the table and the rows.".
-spec admit(term(), model()) -> {ok, term(), [term()]} | {error, atom()}.
admit(Intent, M) ->
    case decide(Intent, summary(M)) of
        {ok, Reply, none} -> {ok, Reply, []};
        {ok, Reply, Change} -> {ok, Reply, [{admitted, Change}]};
        {error, Why} -> {error, Why}
    end.

-doc """
What an admission may count on: owners from the table, and each slot's phase
through `specs/fleet`'s `counted`. An entry no row has applied counts as what
it asks for, and a slot with no row has a phase only while it must drain.
""".
-spec summary(model()) -> summary().
summary(#{classes := Classes, table := Table, rows := Rows} = M) ->
    #{budgets := Budgets, now := Now, poison := Poison, poison_budget := Max} = M,
    #{
        classes => Classes,
        owners => #{W => K || K := E <- Table, W <- [workload(E)], W =/= none},
        phases =>
            #{
                K => P
             || K := E <- Table, P <- [counted(E, maps:get(K, Rows, none))], P =/= none
            },
        budgets => Budgets,
        now => Now,
        poison => Poison,
        poison_budget => Max
    }.

counted({_Seq, {release, _}}, none) -> draining;
counted(_Entry, none) -> none;
counted({Seq, _Want}, #{applied := Seq, phase := Phase}) -> Phase;
counted({_Seq, {bound, _}}, _Row) -> starting;
counted({_Seq, {release, _}}, #{phase := quarantined}) -> quarantined;
counted({_Seq, {release, _}}, _Row) -> draining;
counted({_Seq, {reclaim, _}}, _Row) -> quarantined;
counted({_Seq, free}, _Row) -> none.

-doc "The table as it stands.".
-spec table(model()) -> table().
table(#{table := Table}) -> Table.

-doc "The table the last `{keep, _}` held.".
-spec kept(model()) -> table().
kept(#{kept := Kept}) -> Kept.

-doc "The rows of the last reading.".
-spec rows(model()) -> #{non_neg_integer() => chryso_slot_unit:row()}.
rows(#{rows := Rows}) -> Rows.

-doc "Quarantines counted against each workload since this admitter started.".
-spec tally(model()) -> #{term() => pos_integer()}.
tally(#{poison := Poison}) -> Poison.
