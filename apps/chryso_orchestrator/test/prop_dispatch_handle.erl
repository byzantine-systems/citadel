-module(prop_dispatch_handle).
-moduledoc """
The dispatcher's caller handle across restarts. A run mixes submits,
submits holding an earlier incarnation's handle, and restarts. Slot 1 is
routed and never committed, so an admitted submit waits.

- **H1**: `pending` is the submits this incarnation admitted and has not
  answered.
- **H2**: a submit on an earlier handle moves no count and answers
  `{error, down}`, or `{busy, pending}` if that incarnation died full.
- **H3**: past the bound a submit answers `{busy, pending}`, and a restart
  answers every waiting caller `{error, down}`.

| Planted defect | Caught by |
|---|---|
| a spanning submit served by the new incarnation | prop_pending_counts_what_is_owed (H2) |
| a spanning submit's place given back on the new counter | prop_pending_counts_what_is_owed (H1) |
| a place not given back when the bound refuses | prop_pending_counts_what_is_owed (H1) |
""".
-include_lib("proper/include/proper.hrl").

-export([prop_pending_counts_what_is_owed/0, prop_every_case_is_reached/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).
-define(MAX, 3).
-define(REQUEST, #{workload => 1, payload => <<>>}).

prop_pending_counts_what_is_owed() ->
    ?FORALL(
        Cmds,
        commands(),
        begin
            Wrong = run(Cmds),
            ?WHENFAIL(
                io:format("commands ~0p~nwrong ~0p~n", [Cmds, Wrong]),
                aggregate(reached(Cmds), Wrong =:= [])
            )
        end
    ).

prop_every_case_is_reached() ->
    proper:numtests(
        1,
        ?FORALL(
            Runs,
            vector(100, commands()),
            begin
                Seen = lists:usort(lists:append([reached(R) || R <- Runs])),
                Want = [
                    bound, restart_with_waiting, spanning, spanning_full, spanning_with_waiting
                ],
                ?WHENFAIL(io:format("missing ~0p~n", [Want -- Seen]), Want -- Seen =:= [])
            end
        )
    ).

%% --- generators -------------------------------------------------------------------

commands() ->
    ?LET(N, range(0, 12), vector(N, command())).

command() ->
    frequency([{5, fresh}, {3, {spanning, range(0, 3)}}, {2, restart}]).

%% The classes a run reaches, from the model alone. `Olds` is what each
%% dead incarnation left waiting, newest first.
reached(Cmds) ->
    {Seen, _} = lists:foldl(
        fun
            (fresh, {Acc, {Olds, Out}}) when Out >= ?MAX ->
                {[bound | Acc], {Olds, Out}};
            (fresh, {Acc, {Olds, Out}}) ->
                {Acc, {Olds, Out + 1}};
            ({spanning, _}, {Acc, {[], Out}}) ->
                {Acc, {[], Out}};
            ({spanning, N}, {Acc, {Olds, Out}}) ->
                Full = [spanning_full || old(N, Olds) >= ?MAX],
                Waiting = [spanning_with_waiting || Out > 0],
                {[spanning | Full ++ Waiting ++ Acc], {Olds, Out}};
            (restart, {Acc, {Olds, 0}}) ->
                {Acc, {[0 | Olds], 0}};
            (restart, {Acc, {Olds, Out}}) ->
                {[restart_with_waiting | Acc], {[Out | Olds], 0}}
        end,
        {[], {[], 0}},
        Cmds
    ),
    lists:usort(Seen).

old(N, Olds) ->
    lists:nth(1 + N rem length(Olds), Olds).

%% --- the run ----------------------------------------------------------------------

%% Every command whose answer or count differs from the model's, in order.
run(Cmds) ->
    {ok, _} = application:ensure_all_started(telemetry),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    try
        {ok, Port} = chryso_pool_port:start_link(chryso_fake_pool, ?LAYOUT),
        unlink(Port),
        ok = until(fun chryso_fake_pool:held/0),
        S0 = #{dispatcher => dispatcher(), olds => [], waiting => [], wrong => []},
        #{dispatcher := D, waiting := Waiting, wrong := Wrong} = lists:foldl(
            fun({I, Cmd}, S) -> step(I, Cmd, S) end, S0, lists:enumerate(Cmds)
        ),
        kill(D),
        lists:reverse(Wrong) ++ [{left, A} || A <- answers(Waiting), A =/= {error, down}]
    after
        %% A run that raised leaves no name behind for the next one.
        _ = [
            kill(P)
         || Name <- [chryso_dispatch, chryso_pool_port], P <- [whereis(Name)], is_pid(P)
        ],
        ok = chryso_fake_pool:stop()
    end.

step(I, fresh, #{waiting := Waiting} = S) when length(Waiting) >= ?MAX ->
    Got = chryso_dispatch:submit(0, ?REQUEST, 1000),
    check(I, fresh, {Got, pending()}, {{busy, pending}, length(Waiting)}, S);
step(I, fresh, #{waiting := Waiting} = S) ->
    Self = self(),
    Caller = spawn(fun() -> Self ! {answer, self(), chryso_dispatch:submit(0, ?REQUEST, 30000)} end),
    Counted = until(fun() -> pending() =:= length(Waiting) + 1 end),
    check(I, fresh, Counted, ok, S#{waiting := [Caller | Waiting]});
step(_I, {spanning, _}, #{olds := []} = S) ->
    S;
step(I, {spanning, N}, #{olds := Olds, waiting := Waiting} = S) ->
    {Old, Left} = old(N, Olds),
    Got = chryso_dispatch:submit(Old, 0, ?REQUEST, 500),
    Want =
        case Left >= ?MAX of
            true -> {busy, pending};
            false -> {error, down}
        end,
    check(I, spanning, {Got, pending()}, {Want, length(Waiting)}, S);
step(I, restart, #{dispatcher := D, olds := Olds, waiting := Waiting} = S) ->
    Old = chryso_dispatch:handle(),
    kill(D),
    Left = lists:usort(answers(Waiting)),
    D1 = dispatcher(),
    check(
        I,
        restart,
        {Left -- [{error, down}], pending()},
        {[], 0},
        S#{dispatcher := D1, olds := [{Old, length(Waiting)} | Olds], waiting := []}
    ).

check(_I, _Cmd, Want, Want, S) -> S;
check(I, Cmd, Got, Want, #{wrong := Wrong} = S) -> S#{wrong := [{I, Cmd, Got, Want} | Wrong]}.

pending() ->
    maps:get(pending, chryso_dispatch:stats()).

answers(Callers) ->
    [
        receive
            {answer, C, A} -> A
        after 3000 -> no_answer
        end
     || C <- Callers
    ].

%% Slot 1 is routed and never committed: an admitted submit stays queued.
dispatcher() ->
    {ok, D} = chryso_dispatch:start_link(#{
        slot_max => 13,
        keep => 8,
        burst => 64,
        window => 1000,
        max_pending => ?MAX,
        drain_ms => 10,
        routes_ms => 20,
        routes => fun() -> [#{slot => 1, class => 0, generation => 2}] end
    }),
    unlink(D),
    %% Routed once the slot's journal head is read.
    ok = until(fun() ->
        lists:any(
            fun
                ({{routes, [_ | _]}, _}) -> true;
                (_) -> false
            end,
            chryso_dispatch:decisions()
        )
    end),
    D.

kill(P) ->
    Ref = monitor(process, P),
    exit(P, kill),
    receive
        {'DOWN', Ref, process, P, _} -> ok
    end.

until(F) -> until(F, 300).
until(_F, 0) ->
    timeout;
until(F, N) ->
    case F() of
        true ->
            ok;
        _ ->
            timer:sleep(5),
            until(F, N - 1)
    end.
