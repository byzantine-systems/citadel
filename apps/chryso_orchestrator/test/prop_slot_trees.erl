-module(prop_slot_trees).
-moduledoc """
`chryso_slot_tree_sup` alone, nothing asking it for a tree, over layouts in
which some slots' lifecycles refuse to start.

- **B1 trees at start**: when `start_link/1` returns, exactly the slots
  whose lifecycle starts have a tree, each running that one lifecycle.
- **B2 a refusal is local**: the supervisor starts whatever refuses, and a
  later request for a tree that is there names it and starts nothing.

| Planted defect | Caught by |
|---|---|
| trees started only on request | prop_every_slot_has_its_tree_at_start (B1) |
| a tree's refusal failing the supervisor's start | prop_every_slot_has_its_tree_at_start (B2) |
| a tree started without its lifecycle | prop_every_slot_has_its_tree_at_start (B1) |
""".
-include_lib("proper/include/proper.hrl").

-export([prop_every_slot_has_its_tree_at_start/0, refuse/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(SLOTS, [0, 1, 2, 3, 4, 5]).

prop_every_slot_has_its_tree_at_start() ->
    ?FORALL(
        Kinds,
        kinds(),
        begin
            Good = lists:sort([K || K := starts <- Kinds]),
            Started = chryso_slot_tree_sup:start_link(#{K => life(Kind) || K := Kind <- Kinds}),
            try
                Trees = [K || K <- ?SLOTS, is_pid(whereis(chryso_slots:tree(K)))],
                Under = lists:sort(slot_trees:trees()),
                Named = lists:sort([whereis(chryso_slots:tree(K)) || K <- Trees]),
                Lives = length(slot_trees:lifecycles()),
                Again = [K || K <- Good, not names(Started, K)],
                %% Read here: the test below is evaluated after the stop.
                Added = lists:sort(slot_trees:trees()) -- Under,
                ?WHENFAIL(
                    io:format("started ~0p~ntrees ~0p of ~0p~nlives ~0p~nagain ~0p, ~0p~n", [
                        Started, Trees, Good, Lives, Again, Added
                    ]),
                    aggregate(
                        [{refusing, maps:size(Kinds) - length(Good)}],
                        is_tuple(Started) andalso element(1, Started) =:= ok andalso
                            Trees =:= Good andalso Under =:= Named andalso
                            Lives =:= length(Good) andalso Again =:= [] andalso Added =:= []
                    )
                )
            after
                stop(Started)
            end
        end
    ).

%% A second request for slot `K`'s tree names the one that is there.
names({ok, Sup}, K) ->
    supervisor:start_child(Sup, [K]) =:= {error, {already_started, whereis(chryso_slots:tree(K))}};
names(_Refused, _K) ->
    false.

%% At least one slot, a refusing lifecycle one time in four.
kinds() ->
    ?LET(
        Slots,
        non_empty(list(elements(?SLOTS))),
        ?LET(
            Drawn,
            vector(length(lists:usort(Slots)), frequency([{3, starts}, {1, refuses}])),
            maps:from_list(lists:zip(lists:usort(Slots), Drawn))
        )
    ).

life(starts) ->
    #{id => life, start => {gen_event, start_link, []}, restart => permanent};
life(refuses) ->
    #{id => life, start => {?MODULE, refuse, []}, restart => permanent}.

refuse() ->
    {error, refused}.

stop({ok, Sup}) ->
    unlink(Sup),
    Ref = monitor(process, Sup),
    exit(Sup, shutdown),
    receive
        {'DOWN', Ref, process, Sup, _} -> ok
    end;
stop(_Refused) ->
    ok.
