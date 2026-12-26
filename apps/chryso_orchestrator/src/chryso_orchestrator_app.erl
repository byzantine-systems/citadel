-module(chryso_orchestrator_app).
-moduledoc """
Reads the application environment, validates it, and starts the tree. A bad
value fails startup with `{bad_config, Key, Value}` instead of crashing the
controller later.

Every default is in `?DEFAULTS` and nowhere else. The pool's tree takes the
whole config from here and falls back to nothing.

The pool starts only with `pool = on`. Its keys are validated either way, so
a typo is caught before the pool is switched on. `pool_layout` is
`{Small, Large, ChildBase}`: the counts of each class and Root's child id of
slot 0 (`interfaces/system_abi.zig`). A tick period is at least 10 ms, or 0
where the tick can be off, and no millisecond setting passes 2^32 - 1, which
a timer takes. Two rules span keys, with the pool on:

- `round_ms * hang_rounds` exceeds twice the largest class period
  (`class_period_us`), so a worker waiting for its next period is never
  judged hung. It fails naming `round_ms`
- `round_deadline_ms` is below `round_ms`, so a bump is settled before the
  next round. It fails naming `round_deadline_ms`

Laws (`prop_config`): the defaults validate, a config with exactly one bad
key fails naming that key, a key the defaults do not name fails as
`{unknown_config, Key}` (W28), both rules hold at their boundaries, every
key reaches the tree and none is optional. A config document from Nix is
decoded by `chryso_orch_config` and checked here at build time
(`orch-release.escript`).
""".
-behaviour(application).

-export([start/2, stop/1, config/0, validate/1]).
-export_type([settings/0]).

-define(IS_POS(V), (is_integer(V) andalso V > 0)).
-define(IS_NON_NEG(V), (is_integer(V) andalso V >= 0)).

-define(DEFAULTS, #{
    device => chryso_root_files,
    drivers => [0, 1, 2, 3],
    scan_ms => 250,
    deadline_ms => 1000,
    backoff_ms => {100, 1600},
    settle_ms => 500,
    floor => 1,
    pool => none,
    pool_device => chryso_pool_files,
    pool_layout => {12, 4, 6},
    %% A worker is hung after three silent rounds, about 30 s: a busy one on a
    %% throttled host was seen silent for 22 s (FINDINGS W26).
    round_ms => 10000,
    round_deadline_ms => 500,
    hang_rounds => 3,
    grace_rounds => 1,
    pool_resync_ms => 1000,
    pool_scan_ms => 250,
    start_deadline_ms => 2000,
    pool_drain_deadline_ms => 30000,
    pool_settle_deadline_ms => 5000,
    pool_poison_budget => 2,
    %% Slots that may drain or stop at once: a count (0 freezes, infinity
    %% for no cap) and a share of the pool, the smaller winning.
    pool_disruption_count => 1,
    pool_disruption_percent => 100,
    %% How often the dispatcher reads completion windows and the ready routes.
    pool_completions_ms => 20,
    pool_routes_ms => 250,
    %% Admission: a burst of requests, refilled once per window.
    pool_dispatch_burst => 64,
    pool_dispatch_window_ms => 1000,
    %% Submits the dispatcher holds unanswered before it answers busy.
    pool_max_pending => 256,
    %% The metrics sampler's period (0 for off) and ring (chryso_metrics).
    pool_metrics_ms => 1000,
    pool_metrics_ring => 256,
    slot_backoff_ms => {100, 5000},
    slot_budget => 5,
    slot_window_ms => 60000,
    degraded_percent => 25,
    class_period_us => 4000
}).
-define(DRIVER_KEYS, [device, drivers, scan_ms, deadline_ms, backoff_ms, settle_ms, floor]).
%% The fastest a periodic read may run.
-define(TICK_FLOOR_MS, 10).
%% The largest wait: a timer takes it, and it is chryso_backoff's cap.
-define(MS_LIMIT, 16#FFFFFFFF).
%% Root's child ids end below 63 (Microkit's channel and child id limit).
-define(CHILD_LIMIT, 63).

-doc "A validated configuration: Root's device module, the drivers' config and the pool's.".
-type settings() :: #{
    device := module(),
    controller := chryso_lifecycle_ctl:config(),
    pool := none | chryso_slots:config()
}.

-doc false.
-spec start(application:start_type(), term()) -> supervisor:startlink_ret().
start(_Type, _Args) ->
    case validate(config()) of
        {ok, #{device := Device, controller := Config, pool := Pool}} ->
            chryso_orchestrator_sup:start_link(Device, Config, Pool);
        {error, _} = Error ->
            Error
    end.

-doc false.
-spec stop(term()) -> ok.
stop(_State) ->
    _ = [persistent_term:erase(Key) || {Key, _} <- persistent_term:get(), owned(Key)],
    ok.

%% The terms the tree writes: the drivers' wants, each slot's want, the
%% admitter's table and the dispatcher's handle.
-spec owned(term()) -> boolean().
owned({chryso_orchestrator, wants}) -> true;
owned({chryso_slots, want, _K}) -> true;
owned({chryso_slots, table}) -> true;
owned({chryso_dispatch, handle}) -> true;
owned(_Key) -> false.

-doc """
The defaults, overridden by the whole application environment, so a key the
defaults do not name reaches `validate/1` and is refused there (W28). Not yet
validated.
""".
-spec config() -> #{atom() => term()}.
config() ->
    maps:merge(?DEFAULTS, maps:from_list(application:get_all_env(chryso_orchestrator))).

-doc """
Check every key, in a fixed order, and report the first bad one. A key the
defaults do not name is refused first, as `{unknown_config, Key}`: a
misspelled key would otherwise boot on its default.
""".
-spec validate(#{atom() => term()}) ->
    {ok, settings()} | {error, {bad_config, atom(), term()} | {unknown_config, term()}}.
validate(Config) ->
    case lists:sort(maps:keys(maps:without(maps:keys(?DEFAULTS), Config))) of
        [] -> validate_known(Config);
        [Unknown | _] -> {error, {unknown_config, Unknown}}
    end.

-spec validate_known(#{atom() => term()}) ->
    {ok, settings()} | {error, {bad_config, atom(), term()}}.
validate_known(Config) ->
    Bad = [
        {K, V}
     || K <:- lists:sort(maps:keys(?DEFAULTS)),
        V <- [maps:get(K, Config, missing)],
        not valid(K, V)
    ],
    case Bad of
        [] ->
            {Device, Controller} = maps:take(device, maps:with(?DRIVER_KEYS, Config)),
            case pool(Config) of
                {ok, Pool} -> {ok, #{device => Device, controller => Controller, pool => Pool}};
                {error, _} = Error -> Error
            end;
        [{K, V} | _] ->
            {error, {bad_config, K, V}}
    end.

%% The pool's config from keys already valid one by one, or the cross-key
%% rule's failure.
-spec pool(#{atom() => term()}) -> {ok, none | chryso_slots:config()} | {error, term()}.
pool(#{pool := none}) ->
    {ok, none};
pool(#{pool := on} = C) ->
    #{round_ms := Round, hang_rounds := Hang, class_period_us := Period} = C,
    case Round * Hang * 1000 > 2 * Period of
        false ->
            {error, {bad_config, round_ms, Round}};
        true ->
            case maps:get(round_deadline_ms, C) of
                Deadline when Deadline >= Round ->
                    {error, {bad_config, round_deadline_ms, Deadline}};
                _ ->
                    {ok, pool_config(C)}
            end
    end.

-spec pool_config(#{atom() => term()}) -> chryso_slots:config().
pool_config(#{round_ms := Round, hang_rounds := Hang} = C) ->
    {Small, Large, Base} = maps:get(pool_layout, C),
    {First, Cap} = maps:get(slot_backoff_ms, C),
    #{
        device => maps:get(pool_device, C),
        layout => #{
            classes => lists:duplicate(Small, 0) ++ lists:duplicate(Large, 1),
            child_base => Base
        },
        round_ms => Round,
        round_deadline_ms => maps:get(round_deadline_ms, C),
        hang_rounds => Hang,
        grace_rounds => maps:get(grace_rounds, C),
        resync_ms => maps:get(pool_resync_ms, C),
        scan_ms => maps:get(pool_scan_ms, C),
        start_deadline_ms => maps:get(start_deadline_ms, C),
        drain_deadline_ms => maps:get(pool_drain_deadline_ms, C),
        settle_deadline_ms => maps:get(pool_settle_deadline_ms, C),
        poison_budget => maps:get(pool_poison_budget, C),
        disruption => [
            #{limit => count_limit(maps:get(pool_disruption_count, C)), window => always},
            #{limit => {percent, maps:get(pool_disruption_percent, C)}, window => always}
        ],
        dispatch => #{
            burst => maps:get(pool_dispatch_burst, C),
            window => maps:get(pool_dispatch_window_ms, C),
            max_pending => maps:get(pool_max_pending, C),
            drain_ms => maps:get(pool_completions_ms, C),
            routes_ms => maps:get(pool_routes_ms, C)
        },
        metrics => #{
            period_ms => maps:get(pool_metrics_ms, C),
            ring => maps:get(pool_metrics_ring, C)
        },
        backoff => #{
            first_ms => First,
            cap_ms => Cap,
            jitter => full,
            clear_ms => maps:get(slot_window_ms, C),
            budget => maps:get(slot_budget, C),
            window_ms => maps:get(slot_window_ms, C),
            reset_on_success => false,
            seed => 0
        },
        degraded_percent => maps:get(degraded_percent, C)
    }.

-spec count_limit(non_neg_integer() | infinity) -> chryso_budget:limit().
count_limit(infinity) -> unlimited;
count_limit(N) -> {count, N}.

-spec valid(atom(), term()) -> boolean().
valid(device, V) when is_atom(V) ->
    V =/= missing;
valid(drivers, [_ | _] = V) ->
    lists:all(fun(D) -> ?IS_NON_NEG(D) end, V) andalso length(V) =:= length(lists:usort(V));
%% The largest wait is a chryso_backoff cap, at most 2^32 - 1 ms.
valid(backoff_ms, {First, Largest}) when ?IS_POS(First), ?IS_POS(Largest) ->
    First =< Largest andalso Largest =< ?MS_LIMIT;
valid(deadline_ms, V) when ?IS_POS(V) ->
    V =< ?MS_LIMIT;
%% A tick with no off value: no faster than 10 ms.
valid(K, V) when
    (K =:= scan_ms orelse K =:= round_ms orelse K =:= pool_resync_ms orelse
        K =:= pool_completions_ms),
    is_integer(V)
->
    V >= ?TICK_FLOOR_MS andalso V =< ?MS_LIMIT;
valid(pool_routes_ms, V) when is_integer(V) ->
    V >= ?TICK_FLOOR_MS andalso V =< 60000;
valid(K, V) when
    (K =:= pool_dispatch_burst orelse K =:= pool_dispatch_window_ms), is_integer(V)
->
    V >= 1 andalso V =< 16#FFFFFFFF;
valid(pool_max_pending, V) when is_integer(V) ->
    V >= 1 andalso V =< 65536;
valid(pool_disruption_count, V) ->
    V =:= infinity orelse (?IS_NON_NEG(V) andalso V =< 16#FFFFFFFFFFFFFFFF);
valid(pool_disruption_percent, V) when is_integer(V) ->
    V >= 0 andalso V =< 100;
valid(settle_ms, V) when ?IS_NON_NEG(V) ->
    V =< ?MS_LIMIT;
valid(floor, V) when ?IS_NON_NEG(V) ->
    true;
valid(pool, V) ->
    V =:= none orelse V =:= on;
valid(pool_device, V) when is_atom(V) ->
    V =/= missing;
valid(pool_layout, {Small, Large, Base}) when
    ?IS_NON_NEG(Small), ?IS_NON_NEG(Large), ?IS_NON_NEG(Base)
->
    Small + Large > 0 andalso Base + Small + Large =< ?CHILD_LIMIT;
valid(slot_backoff_ms, {First, Cap}) when ?IS_POS(First), ?IS_POS(Cap) ->
    First =< Cap andalso Cap =< ?MS_LIMIT;
valid(slot_budget, V) ->
    V =:= infinity orelse ?IS_POS(V);
valid(pool_poison_budget, V) ->
    V =:= infinity orelse ?IS_POS(V);
valid(hang_rounds, V) when is_integer(V) ->
    V >= 2;
valid(grace_rounds, V) when ?IS_NON_NEG(V) ->
    true;
%% The port's scan tick: 0 for none, else no faster than 10 ms.
valid(pool_scan_ms, V) when is_integer(V) ->
    V =:= 0 orelse (V >= ?TICK_FLOOR_MS andalso V =< 60000);
%% The sampler's period: 0 for off, else no faster than 10 ms. The ring
%% holds at most 65536 reads.
valid(pool_metrics_ms, V) when is_integer(V) ->
    V =:= 0 orelse (V >= ?TICK_FLOOR_MS andalso V =< 60000);
valid(pool_metrics_ring, V) when is_integer(V) ->
    V >= 1 andalso V =< 65536;
valid(degraded_percent, V) when is_integer(V) ->
    V >= 0 andalso V =< 100;
valid(K, V) when
    (K =:= round_deadline_ms orelse K =:= start_deadline_ms orelse K =:= slot_window_ms orelse
        K =:= pool_drain_deadline_ms orelse K =:= pool_settle_deadline_ms),
    ?IS_POS(V)
->
    V =< ?MS_LIMIT;
valid(class_period_us, V) when ?IS_POS(V) ->
    true;
valid(_Key, _Value) ->
    false.
