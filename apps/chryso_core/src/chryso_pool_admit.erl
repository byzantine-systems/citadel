-module(chryso_pool_admit).
-moduledoc """
Which workload each slot is for, decided from a summary of the pool: who
owns what, each slot's phase, the disruption budgets and the poison tally.
`decide/2` reads nothing else, so whoever holds those facts can admit.

- **S1**: on the summary of any fleet, `decide/2` answers as
  `chryso_slot_fleet:admit/2` does, with the same reply and the same change
  (`prop_pool_admit`).

A slot whose phase is not known is never free and never reclaimed.
""".

-export([decide/2]).
-export_type([summary/0, intent/0, change/0]).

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
