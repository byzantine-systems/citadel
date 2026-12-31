-module(prop_config).
-moduledoc """
Laws of `chryso_orchestrator_app:validate/1`: the defaults validate (with
the pool off and on), a config with exactly one bad key fails naming that
key, and with the pool on, rounds too short for the class period fail
naming `round_ms` while rounds just long enough pass, and a round deadline
not below its round fails naming `round_deadline_ms`. A millisecond setting
it accepts is one a timer takes, up to 2^32 - 1.

The defaults live in one table. Two laws hold that over the pool's tree,
which is each child's start arguments as `chryso_pool_sup:init/1` builds
them. No child is handed the whole config, which would carry every key
whether or not anything read it.

- every key reaches the tree: another valid value for any one key changes
  it. `class_period_us` is the exception, since it decides only the round rule
- no key is optional: the pool's config without any one key builds no tree
- slot names: every slot of a valid layout has its own name and its own
  tree name, and an index no layout reaches has neither (`chryso_slots:name/1`
  and `tree/1` raise)

| Planted defect | Caught by |
|---|---|
| `backoff_ms` accepted with `First > Largest` | prop_one_bad_key_is_named |
| `backoff_ms` accepted with a largest wait past 2^32 - 1 | prop_one_bad_key_is_named |
| a pool layout whose last child passes Microkit's id limit accepted | prop_one_bad_key_is_named |
| the cross-key rule with `>=` for `>` | prop_rounds_outlast_the_class_period |
| `validate/1` ignoring a key the defaults do not name (W28) | prop_unknown_key_refused |
| `config/0` reading only the defaults' keys from the environment (W28) | unknown_env_key_fails_startup_validation |
| a tick period of 1 ms accepted | prop_one_bad_key_is_named |
| a round deadline equal to its round accepted | prop_a_round_outlasts_its_deadline |
| the dispatcher's burst a constant in `chryso_pool_sup` | prop_every_key_reaches_the_tree |
| the disruption budget a constant in `chryso_slots` | prop_every_key_reaches_the_tree |
| a fallback for `poison_budget` left in `chryso_slots:admit_spec/1` | prop_no_key_is_optional |
| `chryso_slots:name/1` naming any integer | prop_only_a_slot_has_a_name |
| `chryso_slots:name/1` stopping one slot short of the id limit | prop_only_a_slot_has_a_name |
| a tick with no off value given no ceiling | prop_an_accepted_wait_can_be_armed |
| a deadline given no ceiling | prop_an_accepted_wait_can_be_armed |
| the ceiling one millisecond low | prop_an_accepted_wait_can_be_armed |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_defaults_validate/0,
    prop_one_bad_key_is_named/0,
    prop_rounds_outlast_the_class_period/0,
    prop_a_round_outlasts_its_deadline/0,
    prop_unknown_key_refused/0,
    prop_every_key_reaches_the_tree/0,
    prop_no_key_is_optional/0,
    prop_only_a_slot_has_a_name/0,
    prop_an_accepted_wait_can_be_armed/0
]).
-include_lib("eunit/include/eunit.hrl").
-compile([nowarn_missing_spec, nowarn_missing_doc]).

%% Enough draws that each of some thirty keys is all but surely one of them.
-define(KEY_RUNS, 600).

prop_only_a_slot_has_a_name() ->
    ?FORALL(
        {Layout, Outside},
        {layout(), oneof([neg_integer(), ?LET(N, non_neg_integer(), 63 + N), 1 bsl 64])},
        begin
            Config = (chryso_orchestrator_app:config())#{pool := on, pool_layout := Layout},
            {ok, #{pool := Pool}} = chryso_orchestrator_app:validate(Config),
            Slots = chryso_slots:slots(Pool),
            Names = [N || K <- Slots, N <- [chryso_slots:name(K), chryso_slots:tree(K)]],
            Refused = raises:outcome(fun() -> chryso_slots:name(Outside) end),
            NoTree = raises:outcome(fun() -> chryso_slots:tree(Outside) end),
            collect(
                {slots, (length(Slots) + 15) div 16 * 16},
                conjunction([
                    {one_each, equals(2 * length(Slots), length(lists:usort(Names)))},
                    {outside, equals({raised, function_clause}, Refused)},
                    {no_tree, equals({raised, function_clause}, NoTree)}
                ])
            )
        end
    ).

%% A valid layout, as often as not one that ends at the last child id.
layout() ->
    ?LET(
        Base,
        oneof([0, range(0, 62)]),
        ?LET(
            Slots,
            oneof([63 - Base, range(1, 63 - Base)]),
            ?LET(Small, range(0, Slots), {Small, Slots - Small, Base})
        )
    ).

prop_defaults_validate() ->
    ?FORALL(
        _,
        integer(),
        begin
            Config = chryso_orchestrator_app:config(),
            {ok, #{pool := none}} = chryso_orchestrator_app:validate(Config),
            {ok, #{pool := #{layout := #{classes := Classes}}}} =
                chryso_orchestrator_app:validate(Config#{pool := on}),
            length(Classes) =:= 16
        end
    ).

%% With the pool on: Round * Hang * 1000 against twice the class period, at
%% the boundary and on either side of it.
prop_rounds_outlast_the_class_period() ->
    ?FORALL(
        {Round, Hang, Delta},
        {integer(10, 60), integer(2, 6), integer(-1, 1)},
        begin
            %% The period that puts Round * Hang * 1000 exactly at 2 * Period
            %% plus Delta * 2 microseconds.
            Period = (Round * Hang * 1000 - Delta * 2) div 2,
            Config = (chryso_orchestrator_app:config())#{
                pool := on,
                round_ms := Round,
                round_deadline_ms := 1,
                hang_rounds := Hang,
                class_period_us := Period
            },
            Want = Round * Hang * 1000 > 2 * Period,
            Got = chryso_orchestrator_app:validate(Config),
            collect(
                Want,
                case Want of
                    true -> element(1, Got) =:= ok;
                    false -> Got =:= {error, {bad_config, round_ms, Round}}
                end
            )
        end
    ).

%% With the pool on, a bump's deadline must end before its round does: one
%% below the round passes, the round itself and one past it fail.
prop_a_round_outlasts_its_deadline() ->
    ?FORALL(
        {Round, Delta},
        {integer(10, 20000), integer(-1, 1)},
        begin
            Deadline = Round + Delta,
            Config = (chryso_orchestrator_app:config())#{
                pool := on, round_ms := Round, round_deadline_ms := Deadline
            },
            Got = chryso_orchestrator_app:validate(Config),
            collect(
                Delta,
                case Deadline < Round of
                    true -> element(1, Got) =:= ok;
                    false -> Got =:= {error, {bad_config, round_deadline_ms, Deadline}}
                end
            )
        end
    ).

%% Another valid value for one key changes what the tree is started with,
%% so no key is read and then dropped for a constant.
prop_every_key_reaches_the_tree() ->
    numtests(
        ?KEY_RUNS,
        ?FORALL(
            {Key, Other},
            ?LET(K, elements(keys() -- [pool, class_period_us]), {K, elements(others(K))}),
            begin
                Base = (chryso_orchestrator_app:config())#{pool := on},
                aggregate(
                    [Key],
                    ?WHENFAIL(
                        io:format("~p => ~p left the tree as it was~n", [Key, Other]),
                        maps:get(Key, Base) =/= Other andalso
                            tree(Base) =/= tree(Base#{Key := Other})
                    )
                )
            end
        )
    ).

%% The pool's config without one key builds no tree: nothing falls back to
%% a default kept outside the table.
prop_no_key_is_optional() ->
    {ok, #{pool := Pool}} = chryso_orchestrator_app:validate(
        (chryso_orchestrator_app:config())#{pool := on}
    ),
    Paths =
        [[K] || K <- maps:keys(Pool)] ++
            [[dispatch, K] || K <- maps:keys(maps:get(dispatch, Pool))] ++
            [[metrics, K] || K <- maps:keys(maps:get(metrics, Pool))],
    numtests(
        ?KEY_RUNS,
        ?FORALL(
            Path,
            elements(Paths),
            aggregate(
                [Path],
                ?WHENFAIL(
                    io:format("the tree was built without ~p~n", [Path]),
                    case raises:outcome(fun() -> pool_tree(without(Path, Pool)) end) of
                        {raised, _} -> true;
                        {returned, _} -> false
                    end
                )
            )
        )
    ).

without([K], Map) -> maps:remove(K, Map);
without([K | Rest], Map) -> Map#{K := without(Rest, maps:get(K, Map))}.

tree(Config) ->
    {ok, #{device := Device, controller := Controller, pool := Pool}} =
        chryso_orchestrator_app:validate(Config),
    {Device, Controller, pool_tree(Pool)}.

pool_tree(Pool) ->
    {ok, {_Flags, Children}} = chryso_pool_sup:init(Pool),
    [{Id, Start} || #{id := Id, start := Start} <- Children].

prop_one_bad_key_is_named() ->
    ?FORALL(
        {Key, Bad},
        ?LET(K, elements(keys()), {K, bad(K)}),
        begin
            Config = (chryso_orchestrator_app:config())#{Key := Bad},
            aggregate(
                [Key],
                chryso_orchestrator_app:validate(Config) =:= {error, {bad_config, Key, Bad}}
            )
        end
    ).

%% W47: a wait the config accepts is one `erlang:start_timer/3` takes, and
%% the largest, 2^32 - 1 ms, is accepted wherever no smaller cap applies.
prop_an_accepted_wait_can_be_armed() ->
    numtests(?KEY_RUNS, an_accepted_wait_can_be_armed()).

an_accepted_wait_can_be_armed() ->
    ?FORALL(
        {Key, Ms},
        {elements(waits()), wait()},
        begin
            Config = (chryso_orchestrator_app:config())#{Key := Ms},
            Accepted = element(1, chryso_orchestrator_app:validate(Config)) =:= ok,
            Largest = Ms =:= 16#FFFFFFFF andalso lists:member(Key, uncapped()),
            ?WHENFAIL(
                io:format("~p = ~p accepted ~p armable ~p~n", [Key, Ms, Accepted, armable(Ms)]),
                aggregate(
                    [{accepted, Accepted}],
                    (not Accepted orelse armable(Ms)) andalso (not Largest orelse Accepted)
                )
            )
        end
    ).

armable(Ms) ->
    Armed = raises:outcome(fun() -> erlang:cancel_timer(erlang:start_timer(Ms, self(), wait)) end),
    element(1, Armed) =:= returned.

%% Mostly past what a timer takes, and around each power of two below it.
wait() ->
    frequency([
        {1, integer(10, 60000)},
        {1, 16#FFFFFFFF},
        {1, 16#100000000},
        {1, ?LET({N, D}, {integer(31, 43), integer(-2, 2)}, (1 bsl N) + D)},
        {3, ?LET({N, D}, {integer(44, 70), integer(-2, 2)}, (1 bsl N) + D)}
    ]).

%% Keys whose only ceiling is the timer's.
uncapped() ->
    waits() -- [round_deadline_ms, pool_scan_ms, pool_routes_ms, pool_metrics_ms].

waits() ->
    [
        scan_ms,
        deadline_ms,
        settle_ms,
        round_ms,
        round_deadline_ms,
        start_deadline_ms,
        slot_window_ms,
        pool_resync_ms,
        pool_scan_ms,
        pool_completions_ms,
        pool_routes_ms,
        pool_metrics_ms,
        pool_dispatch_window_ms,
        pool_drain_deadline_ms,
        pool_settle_deadline_ms
    ].

%% W28: a key the defaults do not name is refused before any value is
%% checked, even beside a bad value, so a misspelled key never boots on its
%% default. The unknown keys are a fixed list of plausible typos: a law must
%% not mint atoms from generated text.
prop_unknown_key_refused() ->
    ?FORALL(
        {Unknown, Value, Bad},
        {elements(typos()), oneof([integer(), atom(), list(integer())]), elements([none | keys()])},
        begin
            Base = chryso_orchestrator_app:config(),
            Config =
                case Bad of
                    none -> Base#{Unknown => Value};
                    K -> Base#{Unknown => Value, K := not_a_valid_value}
                end,
            equals(chryso_orchestrator_app:validate(Config), {error, {unknown_config, Unknown}})
        end
    ).

typos() ->
    [pool_scan_msec, scanms, poolscan_ms, drivers_list, pool_layouts, slot_budgets, deadline].

%% W28 end to end: a key set in the application environment reaches the
%% validation the application's start runs.
unknown_env_key_fails_startup_validation_test() ->
    ok = application:set_env(chryso_orchestrator, pool_scan_msec, 100),
    Got = chryso_orchestrator_app:validate(chryso_orchestrator_app:config()),
    ok = application:unset_env(chryso_orchestrator, pool_scan_msec),
    ?assertEqual({error, {unknown_config, pool_scan_msec}}, Got).

known_env_key_overrides_its_default_test() ->
    ok = application:set_env(chryso_orchestrator, pool_scan_ms, 100),
    Config = chryso_orchestrator_app:config(),
    ok = application:unset_env(chryso_orchestrator, pool_scan_ms),
    ?assertMatch(#{pool_scan_ms := 100}, Config).

keys() ->
    [
        device,
        drivers,
        scan_ms,
        deadline_ms,
        backoff_ms,
        settle_ms,
        floor,
        pool,
        pool_device,
        pool_layout,
        round_ms,
        round_deadline_ms,
        hang_rounds,
        grace_rounds,
        pool_resync_ms,
        pool_scan_ms,
        start_deadline_ms,
        pool_drain_deadline_ms,
        pool_settle_deadline_ms,
        pool_poison_budget,
        pool_completions_ms,
        pool_routes_ms,
        pool_dispatch_burst,
        pool_dispatch_window_ms,
        pool_max_pending,
        pool_disruption_count,
        pool_disruption_percent,
        pool_metrics_ms,
        pool_metrics_ring,
        slot_backoff_ms,
        slot_budget,
        slot_window_ms,
        degraded_percent,
        class_period_us
    ].

%% A value outside the key's domain, at a boundary where one exists.
bad(device) ->
    elements([missing, 42, "chryso_root_files"]);
bad(drivers) ->
    elements([[], [1, 1], [-1], not_a_list]);
bad(backoff_ms) ->
    ?LET(
        {A, B},
        {integer(2, 10), integer(1, 1)},
        elements([{A, B}, {0, 5}, 100, {1, 16#100000000}])
    );
bad(deadline_ms) ->
    elements([0, -1, 16#100000000, ten]);
%% A tick with no off value: nothing below 10 ms or past 2^32 - 1.
bad(K) when
    K =:= scan_ms;
    K =:= round_ms;
    K =:= pool_resync_ms;
    K =:= pool_completions_ms
->
    elements([0, -1, 1, 9, 16#100000000, ten]);
bad(pool_routes_ms) ->
    elements([0, 1, 9, 60001, often]);
bad(K) when K =:= pool_dispatch_burst; K =:= pool_dispatch_window_ms ->
    elements([0, -1, 16#100000000, many]);
bad(pool_max_pending) ->
    elements([0, -1, 65537, many]);
bad(pool_disruption_count) ->
    elements([-1, 16#10000000000000000, one]);
bad(pool_disruption_percent) ->
    elements([-1, 101, half]);
bad(settle_ms) ->
    elements([-1, 16#100000000, half]);
bad(floor) ->
    elements([-1, half]);
bad(pool) ->
    elements([off, true, "on"]);
bad(pool_device) ->
    elements([missing, 7, "chryso_pool_files"]);
bad(pool_layout) ->
    elements([{0, 0, 6}, {-1, 4, 6}, {12, 4, 48}, {12, 4}, layout]);
bad(slot_backoff_ms) ->
    elements([{5, 4}, {0, 5}, {1, 16#100000000}, 100]);
bad(slot_budget) ->
    elements([0, -1, many]);
bad(pool_poison_budget) ->
    elements([0, -1, many]);
bad(hang_rounds) ->
    elements([1, 0, three]);
bad(grace_rounds) ->
    elements([-1, none]);
%% 0 is the tick off; anything else below 10 ms or past a minute is out.
bad(pool_scan_ms) ->
    elements([-1, 1, 9, 60001, quick]);
%% The sampler: 0 is off, else 10 ms to a minute; the ring 1 to 65536.
bad(pool_metrics_ms) ->
    elements([-1, 1, 9, 60001, often]);
bad(pool_metrics_ring) ->
    elements([0, -1, 65537, big]);
bad(degraded_percent) ->
    elements([-1, 101, half]);
bad(K) when
    K =:= round_deadline_ms;
    K =:= start_deadline_ms;
    K =:= pool_drain_deadline_ms;
    K =:= pool_settle_deadline_ms;
    K =:= slot_window_ms
->
    elements([0, -1, 16#100000000, ten]);
bad(class_period_us) ->
    elements([0, -1, ten]).

%% Valid values other than the default, one per part of a compound key.
others(device) -> [chryso_fake_root];
others(drivers) -> [[0, 1], [3, 2, 1, 0]];
others(scan_ms) -> [10, 300];
others(deadline_ms) -> [1500];
others(backoff_ms) -> [{200, 1600}, {100, 3200}];
others(settle_ms) -> [0, 600];
others(floor) -> [0, 2];
others(pool_device) -> [chryso_fake_pool];
others(pool_layout) -> [{11, 4, 6}, {12, 3, 6}, {12, 4, 5}];
others(round_ms) -> [9000];
others(round_deadline_ms) -> [400];
others(hang_rounds) -> [4];
others(grace_rounds) -> [0, 2];
others(pool_resync_ms) -> [10, 900];
others(pool_scan_ms) -> [0, 300];
others(start_deadline_ms) -> [2500];
others(pool_drain_deadline_ms) -> [31000];
others(pool_settle_deadline_ms) -> [6000];
others(pool_poison_budget) -> [3, infinity];
others(pool_completions_ms) -> [10, 30];
others(pool_routes_ms) -> [10, 300];
others(pool_dispatch_burst) -> [1, 32];
others(pool_dispatch_window_ms) -> [1, 2000];
others(pool_max_pending) -> [1, 128];
others(pool_disruption_count) -> [0, 2, infinity];
others(pool_disruption_percent) -> [0, 50];
others(pool_metrics_ms) -> [0, 2000];
others(pool_metrics_ring) -> [1, 128];
others(slot_backoff_ms) -> [{200, 5000}, {100, 6000}];
others(slot_budget) -> [6, infinity];
others(slot_window_ms) -> [50000];
others(degraded_percent) -> [0, 30].
