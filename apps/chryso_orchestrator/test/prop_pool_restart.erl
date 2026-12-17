-module(prop_pool_restart).
-moduledoc """
What a crash under `chryso_pool_sup` touches. A run kills up to three
processes (the supervisor's intensity) of a pool with three ready slots.

- **R1**: a liveness crash (slot controller, `chryso_slot_sup`, keeper,
  operator, sampler) keeps the port, fleet, dispatcher and every slot's
  generation.
- **R2**: a dispatcher crash keeps the port, fleet and every generation.
- **R3**: a fleet crash keeps the port and readies every slot at a newer
  generation.

| Planted defect | Caught by |
|---|---|
| the keeper and operator ahead of the fleet | prop_a_crash_touches_only_what_follows_it (R1) |
| the dispatcher ahead of the fleet | prop_a_crash_touches_only_what_follows_it (R2) |
| a restarted fleet not adopting its slots | prop_a_crash_touches_only_what_follows_it (R3) |
""".
-include_lib("proper/include/proper.hrl").

-export([prop_a_crash_touches_only_what_follows_it/0, prop_every_victim_is_reached/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).
-define(SLOTS, [0, 1, 2]).
-define(LIVENESS, [chryso_slot_sup, chryso_slot_keeper, chryso_pool_operator, chryso_metrics_sup]).

prop_a_crash_touches_only_what_follows_it() ->
    proper:numtests(
        25,
        ?FORALL(
            Victims,
            victims(),
            begin
                Wrong = run(Victims),
                ?WHENFAIL(
                    io:format("victims ~0p~nwrong ~0p~n", [Victims, Wrong]),
                    aggregate([side(V) || V <- Victims], Wrong =:= [])
                )
            end
        )
    ).

prop_every_victim_is_reached() ->
    proper:numtests(
        1,
        ?FORALL(
            Runs,
            vector(200, victims()),
            begin
                Seen = lists:usort(lists:append([reached(R) || R <- Runs])),
                Want = lists:usort(
                    [liveness_after_fleet, chryso_pool_fleet, chryso_dispatch] ++
                        ?LIVENESS ++ [{slot, K} || K <- ?SLOTS]
                ),
                ?WHENFAIL(io:format("missing ~0p~n", [Want -- Seen]), Want -- Seen =:= [])
            end
        )
    ).

%% --- generators -------------------------------------------------------------------

victims() ->
    ?LET(N, range(1, 3), vector(N, victim())).

victim() ->
    frequency([
        {4, elements(?LIVENESS)},
        {3, {slot, elements(?SLOTS)}},
        {2, chryso_pool_fleet},
        {1, chryso_dispatch}
    ]).

side({slot, _}) -> liveness;
side(chryso_pool_fleet) -> fleet;
side(chryso_dispatch) -> dispatch;
side(_) -> liveness.

reached(Victims) ->
    Sides = [side(V) || V <- Victims],
    After = lists:dropwhile(fun(S) -> S =/= fleet end, Sides),
    [liveness_after_fleet || lists:member(liveness, After)] ++ Victims.

%% --- the run ----------------------------------------------------------------------

%% Every kill after which the pool differs from what its law allows, in order.
run(Victims) ->
    Pids = setup(),
    Wrong = [W || {I, V} <- lists:enumerate(Victims), W <- crash(I, V)],
    cleanup(Pids),
    Wrong.

crash(I, Victim) ->
    Before = seen(),
    Old = pid(Victim),
    kill(Old),
    Back = until(fun() -> is_pid(pid(Victim)) andalso pid(Victim) =/= Old end),
    Settled = until(fun() -> settled(side(Victim), Before) end),
    timer:sleep(100),
    case {Back, Settled, judge(side(Victim), Before, seen())} of
        {ok, ok, []} -> [];
        {B, S, Diff} -> [{I, Victim, B, S, Diff}]
    end.

%% Liveness is whole again, and after a fleet crash every slot was adopted.
settled(Side, #{slots := Slots}) ->
    lists:all(fun(K) -> is_pid(pid({slot, K})) end, ?SLOTS) andalso
        lists:all(fun is_pid/1, [pid(C) || C <- ?LIVENESS]) andalso
        lists:all(
            fun({K, _, G}) ->
                phase(K) =:= ready andalso (Side =/= fleet orelse gen(K) > G)
            end,
            Slots
        ).

judge(liveness, Before, After) ->
    differ([port, fleet, dispatch, slots], Before, After);
judge(dispatch, Before, After) ->
    differ([port, fleet, slots], Before, After);
judge(fleet, #{slots := Was} = Before, #{slots := Now} = After) ->
    Older = [
        {K, P, G}
     || {{K, _, G0}, {K, P, G}} <- lists:zip(Was, Now), P =/= ready orelse G =< G0
    ],
    differ([port], Before, After) ++ [{slots, Was, Now} || Older =/= []].

differ(Keys, Before, After) ->
    [
        {K, maps:get(K, Before), maps:get(K, After)}
     || K <- Keys, maps:get(K, Before) =/= maps:get(K, After)
    ].

seen() ->
    #{
        port => pid(chryso_pool_port),
        fleet => pid(chryso_pool_fleet),
        dispatch => pid(chryso_dispatch),
        slots => [{K, phase(K), gen(K)} || K <- ?SLOTS]
    }.

pid({slot, K}) -> whereis(chryso_slots:name(K));
pid(Name) -> whereis(Name).

phase(K) ->
    case fleet() of
        #{K := #{phase := P}} -> P;
        _ -> unknown
    end.

gen(K) ->
    case fleet() of
        #{K := #{gen := G}} -> G;
        _ -> unknown
    end.

%% The fleet may be between incarnations.
fleet() ->
    case whereis(chryso_pool_fleet) of
        undefined -> #{};
        _ -> chryso_slots:fleet()
    end.

setup() ->
    persistent_term:put({pool_root_bridge, child_base}, 6),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    {ok, _} = application:ensure_all_started(telemetry),
    {ok, Root} = chryso_root_port:start_link(pool_root_bridge),
    {ok, Pool} = chryso_pool_sup:start_link(config()),
    [unlink(P) || P <- [Root, Pool]],
    ok = until(fun chryso_fake_pool:held/0),
    [ok = chryso_fake_pool:stop_row(K) || K <- ?SLOTS],
    [{assigned, _} = chryso_slots:assign(Ref, Class) || {Ref, Class} <- [{7, 0}, {8, 0}, {9, 1}]],
    ok = until(fun() -> lists:all(fun(K) -> phase(K) =:= ready end, ?SLOTS) end),
    ok = until(fun() -> lists:all(fun(K) -> is_pid(pid({slot, K})) end, ?SLOTS) end),
    [Root, Pool].

cleanup([Root, Pool]) ->
    Ref = monitor(process, Pool),
    exit(Pool, shutdown),
    receive
        {'DOWN', Ref, process, Pool, _} -> ok
    end,
    kill(Root),
    ok = chryso_fake_pool:stop().

config() ->
    #{
        device => chryso_fake_pool,
        layout => ?LAYOUT,
        start_deadline_ms => 2000,
        settle_deadline_ms => 300,
        resync_ms => 20,
        round_ms => 40,
        round_deadline_ms => 30,
        hang_rounds => 3,
        grace_rounds => 0,
        degraded_percent => 50,
        backoff => #{
            first_ms => 20,
            cap_ms => 200,
            jitter => equal,
            clear_ms => infinity,
            budget => 5,
            window_ms => 60000,
            reset_on_success => false,
            seed => 1
        }
    }.

kill(P) ->
    Ref = monitor(process, P),
    exit(P, kill),
    receive
        {'DOWN', Ref, process, P, _} -> ok
    end.

until(F) -> until(F, 600).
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
