-module(prop_pool_admit).
-moduledoc """
`chryso_pool_admit:decide/2` against `chryso_slot_fleet:admit/2` (law S1),
and what its table blames from the rows it reads (law B1).

A run drives a fleet of four slots (classes 0, 0, 1, 1) through a simulated
Root: slots adopted at the first snapshot, intents, commands answered,
faults, quarantines, drains and the clock. In every state it reaches, every
intent of a fixed menu gets the same reply and the same change from both.

The summary is folded here from the slots' own phases and owners. The
poison tally is this suite's own count of the quarantines it saw, never the
fleet's. The fleet is the oracle, so a defect in it shows in
`prop_slot_fleet`, not here.

- **B1** over any kept table and any readings, a workload's tally rises by
  the rows that show a unit quarantined owning it, on a slot kept for it, at
  a number above every one that slot showed (`specs/fleet`'s
  `blamed_its_own`, W62). The rows are arbitrary, not only those units send.

| Planted defect | Caught by |
|---|---|
| a new number blamed on whatever the slot is kept for | prop_a_blame_is_its_rows_owner |
| a quarantined row blamed whoever owns it | prop_a_blame_is_its_rows_owner |
| a number read again blamed again | prop_a_blame_is_its_rows_owner |
| a quarantined row's new number never blamed | prop_a_blame_is_its_rows_owner |
| only draining slots counted as disrupting | prop_the_summary_suffices |
| the highest free slot taken | prop_the_summary_suffices |
| the poison tally never read | prop_the_summary_suffices |
| an assign on another class answered as a repeat | prop_the_summary_suffices |
| the budget's window read at time 0 | prop_the_summary_suffices |
| a slot of unknown phase taken as free | prop_an_unknown_slot_is_left_alone |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_the_summary_suffices/0,
    prop_every_answer_is_reached/0,
    prop_an_unknown_slot_is_left_alone/0,
    prop_a_blame_is_its_rows_owner/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(CLASSES, #{0 => 0, 1 => 0, 2 => 1, 3 => 1}).
-define(SLOTS, [0, 1, 2, 3]).
-define(WORKLOADS, [a, b, c, d, e]).
%% The answers a run can meet, each a class of the menu's outcomes.
-define(ANSWERS, [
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
    unknown_slot,
    bad_intent
]).

prop_the_summary_suffices() ->
    numtests(
        300,
        ?FORALL(
            {Settings, Rows, Actions},
            {settings(), rows(), actions()},
            begin
                {Wrong, Seen} = drive(Settings, Rows, Actions),
                ?WHENFAIL(
                    io:format("{intent, fleet, admit, phases}~n~0p~n", [Wrong]),
                    aggregate(Seen, Wrong =:= [])
                )
            end
        )
    ).

%% One batch from the run's own seed: every answer turns up in it.
prop_every_answer_is_reached() ->
    numtests(
        1,
        ?FORALL(
            Cases,
            vector(150, {settings(), rows(), resize(40, actions())}),
            begin
                Seen = lists:usort(
                    lists:append([element(2, drive(S, R, A)) || {S, R, A} <- Cases])
                ),
                ?WHENFAIL(
                    io:format("missing ~0p~n", [?ANSWERS -- Seen]), ?ANSWERS -- Seen =:= []
                )
            end
        )
    ).

%% Forgetting some slots' phases never lets an intent touch one of them.
prop_an_unknown_slot_is_left_alone() ->
    ?FORALL(
        {Settings, Rows, Actions, Forgotten},
        {settings(), rows(), actions(), non_empty(list(elements(?SLOTS)))},
        begin
            #{fleet := M} = W = run(start(Settings, Rows), Actions),
            Known = maps:without(Forgotten, phases(M)),
            Summary = (summary(W))#{phases := Known},
            Touched = [
                {I, Change}
             || I <- menu(),
                {ok, _, Change} <- [chryso_pool_admit:decide(I, Summary)],
                {K, _} <- [slot_of(Change)],
                lists:member(K, Forgotten)
            ],
            ?WHENFAIL(io:format("touched ~0p~n", [Touched]), Touched =:= [])
        end
    ).

%% B1, from scratch: the suite keeps its own highest number per slot and
%% reads the table before each reading.
prop_a_blame_is_its_rows_owner() ->
    numtests(
        500,
        ?FORALL(
            {Kept, Readings},
            {kept(), readings()},
            begin
                {ok, A0} = chryso_pool_admit:init(#{
                    classes => maps:values(?CLASSES),
                    budgets => [#{limit => unlimited, window => always}],
                    poison_budget => infinity
                }),
                {Wrong, Classes, _, _} = lists:foldl(
                    fun blames/2, {[], [], #{}, admitter_step({recalled, Kept}, A0)}, Readings
                ),
                ?WHENFAIL(
                    io:format("~0p~n", [Wrong]),
                    aggregate(lists:usort(Classes), Wrong =:= [])
                )
            end
        )
    ).

blames(Reading, {Wrong, Classes, Seen, A0}) ->
    Table = chryso_pool_admit:table(A0),
    A = admitter_step({observed, #{rows => Reading}}, A0),
    New = #{K => Row || K := #{quarantines := Q} = Row <- Reading, Q > maps:get(K, Seen, 0)},
    Earned = lists:foldl(
        fun(X, Acc) -> Acc#{X => maps:get(X, Acc, 0) + 1} end,
        #{},
        [
            X
         || K := #{phase := quarantined, owner := X} <- New,
            X =/= none,
            #{K := {_, {_, X1}}} <- [Table],
            X1 =:= X
        ]
    ),
    Was = chryso_pool_admit:tally(A0),
    Rose =
        #{
            X => N - maps:get(X, Was, 0)
         || X := N <- chryso_pool_admit:tally(A), N > maps:get(X, Was, 0)
        },
    {
        Wrong ++ [{Reading, Table, Rose, Earned} || Rose =/= Earned],
        [blame_class(maps:get(K, Table, none), Row) || _ := #{slot := K} = Row <- New] ++ Classes,
        maps:merge(Seen, #{K => Q || K := #{quarantines := Q} <- New}),
        A
    }.

blame_class({_, {_, X}}, #{phase := quarantined, owner := X}) -> its_owner;
blame_class({_, {_, _}}, #{phase := quarantined}) -> another_owner;
blame_class({_, {_, _}}, #{}) -> not_quarantined;
blame_class(_, #{}) -> no_workload_kept.

admitter_step(Input, A0) ->
    {_Wake, _Effects, A} = chryso_reconciler:step(chryso_pool_admit, Input, A0),
    A.

slot_of({bind, K, W}) -> {K, W};
slot_of({release, K, W}) -> {K, W};
slot_of({reclaim, K}) -> {K, none};
slot_of(_) -> none.

%% --- generators -------------------------------------------------------------------

settings() ->
    {
        oneof([unlimited, {count, 1}, {count, 2}, {percent, 50}, zero]),
        oneof([always, {0, 300}, {200, 100000}]),
        oneof([1, 2, infinity])
    }.

%% What Root shows at the first snapshot, and the workload each identity
%% names there.
rows() ->
    [
        frequency([
            {3, {unset, 0, none}},
            {2, ?LET({G, W}, {range(1, 3), elements(?WORKLOADS)}, {live, G, W})},
            {1, ?LET({G, W}, {range(1, 3), elements(?WORKLOADS)}, {quarantined, G, W})}
        ])
     || _ <- ?SLOTS
    ].

kept() ->
    ?LET(
        Entries,
        [oneof([none, {range(1, 3), want()}]) || _ <- ?SLOTS],
        #{K => E || {K, E} <- lists:zip(?SLOTS, Entries), E =/= none}
    ).

want() ->
    oneof([free | [{Kind, X} || Kind <- [bound, release, reclaim], X <- ?WORKLOADS]]).

%% Each reading newer than the last, of any slots, each row of any shape.
readings() ->
    ?LET(
        Rounds,
        list([oneof([none, unit_row()]) || _ <- ?SLOTS]),
        [
            #{K => R#{slot => K, n => N} || {K, R} <- lists:zip(?SLOTS, Rows), R =/= none}
         || {N, Rows} <- lists:enumerate(Rounds)
        ]
    ).

unit_row() ->
    ?LET(
        {Phase, Owner, Names, Applied, Q},
        {
            frequency([
                {3, quarantined}
                | [{1, P} || P <- [unassigned, starting, backoff, ready, draining, stopping]]
            ]),
            oneof([none | ?WORKLOADS]),
            oneof([none | ?WORKLOADS]),
            range(0, 3),
            range(0, 4)
        },
        #{
            inc => 1,
            told => true,
            applied => Applied,
            phase => Phase,
            owner => Owner,
            gen => 1,
            names => Names,
            quarantines => Q
        }
    ).

%% Long runs, since a slot takes four answers from an assign to ready.
actions() ->
    ?SIZED(Size, resize(Size * 3, list(action()))).

action() ->
    frequency([
        {12, {answer, elements(?SLOTS)}},
        {4, {intent, {assign, elements(?WORKLOADS), range(0, 1)}}},
        {2, {intent, {release, elements(?WORKLOADS)}}},
        {1, {intent, {reclaim, elements(?SLOTS)}}},
        {1, {intent, {pardon, elements(?WORKLOADS)}}},
        {2, {drained, elements(?SLOTS)}},
        {1, {crash, elements(?SLOTS)}},
        {2, {quarantine, elements(?SLOTS)}},
        {2, {tick, oneof([1, 50, 500])}}
    ]).

%% Every intent worth asking in any state.
menu() ->
    [{assign, W, C} || W <- [fresh | ?WORKLOADS], C <- [0, 1, 7]] ++
        [{release, W} || W <- [fresh | ?WORKLOADS]] ++
        [{reclaim, K} || K <- [4 | ?SLOTS]] ++
        [{pardon, W} || W <- ?WORKLOADS] ++
        [nonsense, {assign, a}].

%% --- the comparison ---------------------------------------------------------------

%% The first state where the two differ, and the answers met.
drive(Settings, Rows, Actions) ->
    W0 = start(Settings, Rows),
    {Wrong, Seen, _} = lists:foldl(
        fun
            (A, {[], Seen, W}) ->
                W1 = act(A, W),
                {compare(W1), answers(W1) ++ Seen, W1};
            (_, Found) ->
                Found
        end,
        {compare(W0), answers(W0), W0},
        Actions
    ),
    {Wrong, Seen}.

compare(#{fleet := M} = W) ->
    S = summary(W),
    [
        {I, Fleet, Admit, phases(M)}
     || I <- menu(),
        Fleet <- [change(I, chryso_slot_fleet:admit(I, M))],
        Admit <- [chryso_pool_admit:decide(I, S)],
        Fleet =/= Admit
    ].

%% The fleet's events as the change they make.
change(_I, {ok, Reply, []}) -> {ok, Reply, none};
change(_I, {ok, Reply, [{to, K, {assign, W}}]}) -> {ok, Reply, {bind, K, W}};
change({release, W}, {ok, Reply, [{to, K, release}]}) -> {ok, Reply, {release, K, W}};
change(_I, {ok, Reply, [{to, K, reclaim}]}) -> {ok, Reply, {reclaim, K}};
change(_I, {ok, Reply, [{pardon, W}]}) -> {ok, Reply, {pardon, W}};
change(_I, {error, Why}) -> {error, Why}.

answers(#{fleet := M}) ->
    lists:usort([answer(chryso_slot_fleet:admit(I, M)) || I <- menu()]).

answer({ok, {assigned, _}, []}) -> repeated;
answer({ok, {Kind, _}, _}) -> Kind;
answer({ok, pardoned, _}) -> pardoned;
answer({error, Why}) -> Why.

summary(#{fleet := M, now := Now, tally := Tally, settings := {Limit, Window, Poison}}) ->
    {ok, Budgets} = chryso_budget:new([#{limit => Limit, window => Window}]),
    #{
        classes => ?CLASSES,
        owners =>
            #{
                W => K
             || K := L <- chryso_slot_fleet:slots(M), W <- [chryso_slot_life:owner(L)], W =/= none
            },
        phases => phases(M),
        budgets => Budgets,
        now => Now,
        poison => Tally,
        poison_budget => Poison
    }.

phases(M) ->
    #{K => chryso_slot_life:phase(L) || K := L <- chryso_slot_fleet:slots(M)}.

%% --- the simulated pool -----------------------------------------------------------

start({Limit, Window, Poison} = Settings, Rows) ->
    {ok, M} = chryso_slot_fleet:init(#{
        classes => [maps:get(K, ?CLASSES) || K <- ?SLOTS],
        budgets => [#{limit => Limit, window => Window}],
        poison_budget => Poison,
        life => #{
            start_deadline_ms => 400,
            drain_deadline_ms => 30000,
            settle_deadline_ms => 5000,
            command_ms => 30,
            backoff => #{
                first_ms => 10,
                cap_ms => 40,
                jitter => none,
                clear_ms => infinity,
                budget => 3,
                window_ms => 100000,
                reset_on_success => false,
                seed => 7
            }
        }
    }),
    Named = lists:zip(?SLOTS, Rows),
    W = #{
        fleet => M,
        now => 0,
        seq => 1,
        tally => #{},
        settings => Settings,
        rows => #{K => {State, G} || {K, {State, G, _}} <- Named}
    },
    Facts = [
        (fact(K, W))#{
            identity =>
                case Workload of
                    none -> none;
                    _ -> #{generation => G, workload => Workload}
                end
        }
     || {K, {_, G, Workload}} <- Named
    ],
    feed({observed, #{slots => Facts, fence => fence(W)}}, W).

run(W, Actions) ->
    lists:foldl(fun act/2, W, Actions).

act({intent, I}, #{fleet := M} = W) ->
    case chryso_slot_fleet:admit(I, M) of
        {ok, _, Events} -> pardoned(I, lists:foldl(fun feed/2, W, Events));
        {error, _} -> W
    end;
act({tick, Dt}, #{now := Now} = W) ->
    feed({tick, Now + Dt}, W#{now := Now + Dt});
act({drained, K}, #{fleet := M} = W) ->
    G = chryso_slot_life:generation(chryso_slot_fleet:life(K, M)),
    case chryso_slot_fleet:admit({drain_complete, K, G}, M) of
        {ok, _, Events} -> lists:foldl(fun feed/2, W, Events);
        {error, _} -> W
    end;
act({crash, K}, W) ->
    root_moves(K, stopped, W);
act({quarantine, K}, W) ->
    root_moves(K, quarantined, W);
act({answer, K}, #{fleet := M, rows := Rows} = W) ->
    case chryso_slot_life:out(chryso_slot_fleet:life(K, M)) of
        none ->
            look(K, W);
        {commit, Ref, G} ->
            look(K, feed({to, K, {committed, Ref, crc(K, G)}}, W));
        {start, Ref, G} ->
            look(K, feed({to, K, {root_reply, Ref, acted}}, W#{rows := Rows#{K := {live, G}}}));
        {Kind, Ref, G} when Kind =:= stop; Kind =:= reclaim ->
            look(K, feed({to, K, {root_reply, Ref, acted}}, W#{rows := Rows#{K := {stopped, G}}}));
        {_Notice, Ref, _} ->
            look(K, feed({to, K, {answered, Ref}}, W))
    end.

%% Root stops or quarantines a live incarnation, and the fleet sees it.
root_moves(K, State, #{rows := Rows} = W) ->
    case Rows of
        #{K := {live, G}} -> look(K, W#{rows := Rows#{K := {State, G}}});
        #{} -> W
    end.

look(K, W) ->
    feed({observed, #{slots => [fact(K, W)], fence => fence(W)}}, W).

fact(K, #{rows := Rows}) ->
    #{K := {State, G}} = Rows,
    #{
        slot => K,
        root => #{state => State, slot_generation => G},
        worker =>
            case State of
                live ->
                    #{
                        generation => G,
                        phase => ready,
                        identity_crc => crc(K, G),
                        reason => none,
                        progress => 0,
                        heartbeat_ticks => 0,
                        round_echo => 0
                    };
                _ ->
                    dormant
            end
    }.

crc(K, G) -> 1000 * (K + 1) + G.

fence(#{seq := Seq}) -> #{root_generation => 1, seq => Seq}.

pardoned({pardon, X}, #{tally := T} = W) -> W#{tally := maps:remove(X, T)};
pardoned(_, W) -> W.

%% One input as the engine takes it, and this suite's own quarantine count.
feed(Input, #{fleet := M0, tally := T, seq := Seq} = W) ->
    M1 =
        case Input of
            {observed, Obs} -> chryso_slot_fleet:observe(Obs, M0);
            _ -> chryso_slot_fleet:event(Input, M0)
        end,
    {_, M2} = chryso_slot_fleet:plan(M1),
    Was = phases(M0),
    Hit = [
        chryso_slot_life:owner(L)
     || K := L <- chryso_slot_fleet:slots(M2),
        chryso_slot_life:phase(L) =:= quarantined,
        maps:get(K, Was) =/= quarantined
    ],
    W#{
        fleet := M2,
        seq := Seq + 1,
        tally := lists:foldl(fun(X, Acc) -> Acc#{X => maps:get(X, Acc, 0) + 1} end, T, Hit)
    }.
