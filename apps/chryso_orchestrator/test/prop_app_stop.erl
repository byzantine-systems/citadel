-module(prop_app_stop).
-moduledoc """
The law of `chryso_orchestrator_app:stop/1`, over the running tree on
`chryso_fake_root` and `chryso_fake_pool`.

- A1 (stop): once the tree is down and `stop/1` has run, no persistent term
  the application wrote is left, and no term from before the start is taken.

The oracle is the key set before the start, and a key is the application's
when one of its modules tags it, so the law names no key. (`logger` and
`telemetry` write terms of their own while the tree runs.)

Planted defects, each applied to a copy of the tree:

| Defect | Killed by |
|---|---|
| only the driver wants erased | prop_stop_leaves_the_terms_as_it_found_them |
| the slots' wants left behind | prop_stop_leaves_the_terms_as_it_found_them |
| the dispatcher's handle left behind | prop_stop_leaves_the_terms_as_it_found_them |
| every persistent term erased | prop_stop_leaves_the_terms_as_it_found_them |
""".

-include_lib("proper/include/proper.hrl").

-export([prop_stop_leaves_the_terms_as_it_found_them/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(RUNS, 25).
-define(LAYOUT, {2, 1, 6}).
-define(SLOTS, [0, 1, 2]).
-define(CHILDREN, [0, 1, 2, 3]).
-define(DRIVERS, #{
    drivers => ?CHILDREN,
    scan_ms => 600000,
    deadline_ms => 30,
    backoff_ms => {10, 40},
    settle_ms => 0,
    floor => 0
}).
-define(FOREIGN, {?MODULE, foreign}).

prop_stop_leaves_the_terms_as_it_found_them() ->
    numtests(
        ?RUNS,
        ?FORALL(
            {Slots, Children},
            {list(elements(?SLOTS)), list(elements(?CHILDREN))},
            begin
                ok = cleanup(),
                ok = persistent_term:put(?FOREIGN, kept),
                Before = keys(),
                {Wanted, Written, After} =
                    try
                        ok = start(),
                        _ = [chryso_orchestrator:want(C) || C <- Children],
                        Ok = [K || K <- lists:usort(Slots), want(K) =:= ok],
                        New = keys() -- Before,
                        ok = stop_tree(),
                        ok = chryso_orchestrator_app:stop([]),
                        {Ok, New, keys()}
                    after
                        cleanup()
                    end,
                ?WHENFAIL(
                    io:format("written ~p~n", [Written]),
                    collect(
                        {written, length(Written)},
                        conjunction([
                            {wrote,
                                length(lists:filter(fun mine/1, Written)) >= 1 + length(Wanted)},
                            {left_behind, equals([], [K || K <- After -- Before, mine(K)])},
                            {taken, equals([], Before -- After)}
                        ])
                    )
                )
            end
        )
    ).

%% Loads the application first: a fresh VM has not, and has no module list.
mine(Key) when is_tuple(Key), tuple_size(Key) > 0 ->
    _ = application:load(chryso_orchestrator),
    {ok, Modules} = application:get_key(chryso_orchestrator, modules),
    lists:member(element(1, Key), Modules);
mine(_Key) ->
    false.

keys() ->
    lists:sort([Key || {Key, _} <- persistent_term:get()]).

start() ->
    {ok, _} = chryso_fake_root:start(),
    {ok, _} = chryso_fake_pool:start(maps:get(layout, pool())),
    {ok, _} = application:ensure_all_started(telemetry),
    ok = pool_test_config:own(?SLOTS),
    ok = chryso_fake_pool:hold_commits(),
    {ok, Sup} = chryso_orchestrator_sup:start_link(chryso_fake_root, ?DRIVERS, pool()),
    unlink(Sup),
    ok = chryso_root_port:sync(1000),
    _ = chryso_orchestrator:scan(),
    until(fun() -> lists:all(fun(K) -> is_pid(whereis(chryso_slots:name(K))) end, ?SLOTS) end, 500).

%% A slot's controller registers after the tree's start returns.
until(_Registered, 0) ->
    timeout;
until(Registered, Tries) ->
    case Registered() of
        true ->
            ok;
        false ->
            timer:sleep(10),
            until(Registered, Tries - 1)
    end.

pool() ->
    pool_test_config:base(?LAYOUT).

want(K) ->
    ok = chryso_fake_pool:want(K, 4, 28),
    chryso_slots:want(K, 4, 28).

stop_tree() ->
    case whereis(chryso_orchestrator_sup) of
        undefined ->
            ok;
        Sup ->
            Ref = monitor(process, Sup),
            exit(Sup, shutdown),
            receive
                {'DOWN', Ref, process, Sup, _} -> ok
            end
    end.

%% Whatever a run left, a raised one included: no tree, no fake and none of
%% the application's terms, so each case starts from none.
cleanup() ->
    ok = stop_tree(),
    _ = [persistent_term:erase(Key) || Key <- keys(), Key =:= ?FOREIGN orelse mine(Key)],
    ok = chryso_fake_pool:stop(),
    case whereis(chryso_fake_root) of
        undefined -> ok;
        _ -> chryso_fake_root:stop()
    end.
