-module(prop_pool_restart).
-moduledoc """
What a crash under `chryso_pool_sup` touches. A run kills processes of a
pool with three ready slots, at most two of the supervisor's own children
(its intensity is three).

- **R1**: a liveness crash (slot controller, `chryso_slot_sup`, keeper,
  operator, sampler) keeps the port, fleet, dispatcher and every slot's
  generation.
- **R2**: a dispatcher crash keeps the port, fleet and every generation.
- **R3**: a fleet crash keeps the port and readies every slot at a newer
  generation.

- **I1**: an `ok` answer carries its own request's result, whatever a
  dispatcher that ended left in the journal (`one_request_per_id` in
  `specs/pool`).
- **I2**: every request made after the last dispatcher crash is served.

| Planted defect | Caught by |
|---|---|
| request ids starting again in each dispatcher | prop_an_answer_is_its_own_request (I1) |
| the keeper and operator ahead of the fleet | prop_a_crash_touches_only_what_follows_it (R1) |
| the dispatcher ahead of the fleet | prop_a_crash_touches_only_what_follows_it (R2) |
| a restarted fleet not adopting its slots | prop_a_crash_touches_only_what_follows_it (R3) |
""".
-include_lib("proper/include/proper.hrl").

-export([prop_a_crash_touches_only_what_follows_it/0, prop_every_victim_is_reached/0]).
-export([prop_an_answer_is_its_own_request/0]).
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

prop_an_answer_is_its_own_request() ->
    proper:numtests(
        25,
        ?FORALL(
            Cmds,
            requests(),
            begin
                Wrong = serve(Cmds),
                ?WHENFAIL(
                    io:format("commands ~0p~nwrong ~0p~n", [Cmds, Wrong]),
                    aggregate(Cmds, Wrong =:= [])
                )
            end
        )
    ).

%% --- generators -------------------------------------------------------------------

%% An echo while the workers wake on a publish, one while they sleep through
%% it, and a dispatcher crash.
requests() ->
    ?LET(
        N,
        range(2, 8),
        ?LET(Cmds, vector(N, frequency([{3, awake}, {3, asleep}, {2, restart}])), capped(Cmds, 2))
    ).

%% At most `Left` restarts, one short of the supervisor's intensity.
capped([], _Left) -> [];
capped([restart | Rest], 0) -> capped(Rest, 0);
capped([restart | Rest], Left) -> [restart | capped(Rest, Left - 1)];
capped([Cmd | Rest], Left) -> [Cmd | capped(Rest, Left)].

%% At most two of the supervisor's own children, one short of its intensity.
victims() ->
    ?LET(N, range(1, 3), ?LET(Vs, vector(N, victim()), spared(Vs, 2))).

spared([], _Left) -> [];
spared([{slot, _} = V | Rest], Left) -> [V | spared(Rest, Left)];
spared([_ | Rest], 0) -> spared(Rest, 0);
spared([V | Rest], Left) -> [V | spared(Rest, Left - 1)].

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
    try
        ok = setup(),
        [W || {I, V} <- lists:enumerate(Victims), W <- crash(I, V)]
    after
        cleanup()
    end.

crash(I, Victim) ->
    Before = seen(),
    Old = pid(Victim),
    kill(Old),
    Back = until(fun() -> is_pid(pid(Victim)) andalso pid(Victim) =/= Old end),
    Settled = until(fun() -> settled(side(Victim), Before) end),
    _ = absorbed(),
    case {Back, Settled, judge(side(Victim), Before, seen())} of
        {ok, ok, []} -> [];
        {B, S, Diff} -> [{I, Victim, B, S, Diff}]
    end.

%% Every echo whose answer its law forbids, in order.
serve(Cmds) ->
    try
        ok = setup(),
        served(Cmds)
    after
        cleanup()
    end.

served(Cmds) ->
    ok = until(fun routed/0),
    Self = self(),
    Callers = lists:foldl(
        fun
            ({_I, restart}, Acc) ->
                Old = pid(chryso_dispatch),
                kill(Old),
                ok = until(fun() ->
                    is_pid(pid(chryso_dispatch)) andalso pid(chryso_dispatch) =/= Old
                end),
                ok = until(fun routed/0),
                [{C, P, old} || {C, P, _} <- Acc];
            ({I, Wake}, Acc) ->
                Mode =
                    case Wake of
                        awake -> normal;
                        asleep -> quiet
                    end,
                [ok = chryso_fake_pool:wake_mode(K, Mode) || K <- [0, 1]],
                Payload = integer_to_binary(I),
                Request = #{workload => 1, payload => Payload},
                Fed = fed(),
                C = spawn(fun() ->
                    Self ! {answer, self(), chryso_dispatch:submit(0, Request, 10000)}
                end),
                _ = until(fun() -> fed() > Fed end),
                [{C, Payload, last} | Acc]
        end,
        [],
        lists:enumerate(Cmds)
    ),
    [ok = chryso_fake_pool:wake_mode(K, normal) || K <- [0, 1]],
    lists:foreach(
        fun(K) ->
            {Server, Hint} = chryso_pool_port:hint_request(K, gen(K)),
            _ = gen_server:call(Server, Hint)
        end,
        [0, 1]
    ),
    [
        {P, When, A}
     || {C, P, When} <- lists:reverse(Callers),
        A <- [
            receive
                {answer, C, Got} -> Got
            after 5000 -> no_answer
            end
        ],
        not allowed(When, P, A)
    ].

%% The dispatcher holds a route to every slot.
routed() ->
    lists:any(
        fun
            ({{routes, R}, _}) -> length(R) =:= length(?SLOTS);
            (_) -> false
        end,
        chryso_dispatch:decisions()
    ).

allowed(_When, P, {ok, P}) -> true;
allowed(old, _P, {error, down}) -> true;
allowed(_When, _P, _A) -> false.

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
    lists:foreach(
        fun({Ref, Class}) -> {assigned, _} = chryso_slots:assign(Ref, Class) end,
        [{7, 0}, {8, 0}, {9, 1}]
    ),
    ok = until(fun() -> lists:all(fun(K) -> phase(K) =:= ready end, ?SLOTS) end),
    ok = until(fun() -> lists:all(fun(K) -> is_pid(pid({slot, K})) end, ?SLOTS) end).

%% The fleet has absorbed a read taken from here on, so what a crash made
%% it do shows. `down` when it is not there to ask.
absorbed() ->
    case raises:outcome(fun() -> chryso_controller:scan(chryso_pool_fleet, 2000) end) of
        {returned, ok} -> ok;
        _ -> down
    end.

%% The submits the dispatcher has taken from its mailbox.
fed() ->
    #{core := #{offered := N}} = chryso_dispatch:stats(),
    N.

%% By name, so a setup that raised part way is cleaned up as well. The
%% dispatcher's handle goes too: the application's `stop/1` never runs here.
cleanup() ->
    _ = [
        begin
            Ref = monitor(process, Pool),
            exit(Pool, shutdown),
            receive
                {'DOWN', Ref, process, Pool, _} -> ok
            end
        end
     || Pool <- [whereis(chryso_pool_sup)], is_pid(Pool)
    ],
    _ = [kill(Root) || Root <- [whereis(chryso_root_port)], is_pid(Root)],
    _ = persistent_term:erase({chryso_dispatch, handle}),
    ok = chryso_fake_pool:stop().

config() ->
    #{dispatch := Dispatch} = Base = pool_test_config:base({2, 1, 6}),
    Base#{
        start_deadline_ms => 2000,
        settle_deadline_ms => 300,
        resync_ms => 20,
        %% Slow rounds: a busy machine must not make a worker look hung here.
        round_ms => 2000,
        round_deadline_ms => 1500,
        hang_rounds => 3,
        grace_rounds => 0,
        degraded_percent => 50,
        dispatch => Dispatch#{routes_ms := 20, drain_ms := 10},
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
