-module(pool_rig).
-moduledoc """
The whole pool (`chryso_pool_sup`) over the fake device and
`pool_root_bridge`, with fast ticks, for the suites that crash it or let its
trees come and go: two small slots and a large one, Root holding each
stopped, nothing assigned. Nothing is linked to the caller.
""".

-export([start/0, stop/0, config/0, phase/1, kill/1, until/1]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).
-define(SLOTS, [0, 1, 2]).

start() ->
    persistent_term:put({pool_root_bridge, child_base}, 6),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    {ok, _} = application:ensure_all_started(telemetry),
    {ok, Root} = chryso_root_port:start_link(pool_root_bridge),
    {ok, Pool} = chryso_pool_sup:start_link(config()),
    [unlink(P) || P <- [Root, Pool]],
    ok = until(fun chryso_fake_pool:held/0),
    [ok = chryso_fake_pool:stop_row(K) || K <- ?SLOTS],
    ok.

%% By name, so a start that raised part way is cleaned up as well. The
%% dispatcher's handle and the admitter's table go too: the application's
%% `stop/1` never runs here.
stop() ->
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
    ok = pool_test_config:forget(),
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

%% The phase slot `K` last published.
phase(K) ->
    case chryso_slots:fleet() of
        #{K := #{phase := P}} -> P;
        _ -> unknown
    end.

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
