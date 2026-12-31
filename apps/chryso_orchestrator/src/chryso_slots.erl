-module(chryso_slots).
-moduledoc """
The pool's API, and the specs its controllers run from. Each slot has one
liveness controller (`chryso_slot_live` on `chryso_controller`, through
`chryso_slot_adapter`) registered as `name(K)`, started by
`chryso_slot_keeper` in the slot's tree, `tree(K)`. The pool operator
(`chryso_pool_set` through `chryso_operator_adapter`) is registered as
`chryso_pool_operator` and keeps one controller running per slot.

A slot's lifecycle (`chryso_slot_unit` on the engine) is registered as
`life(K)` in the same tree. The admitter (`chryso_pool_fleet`) says which
workload each slot is for: `assign/2`, `release/1`, `reclaim/1` and
`pardon/1` are its admissions. `fleet/0` and `ready_routes/1` read what the
lifecycles published to `chryso_slot_status`.

`deployed(K, G)` is the one readiness predicate: slot `K` is deployed at
generation `G` when its `ready` condition is true at `G` (initialized at `G`
and live). Everything that routes work to a slot asks this, never a phase.

Calls time out after 5 seconds. A slot whose controller is down answers
`unknown` to `status/0` and `describe/1`, and `false` to `deployed/2`. A
slot index is below 63 (`slot()`), and any other raises.
""".

-export([live_child/2, slot_spec/2, operator_spec/1, name/1, tree/1, slots/1]).
-export([unit_spec/3, admit_spec/1, life/1, life_child/2, table/0]).
-export([status/0, describe/1, want/3, revive/1, deployed/2]).
-export([assign/2, release/1, reclaim/1, pardon/1, fleet/0, fleet_replay/0, ready_routes/1]).
-export_type([config/0, fleet_config/0, slot/0]).

-define(OPERATOR, chryso_pool_operator).
%% How long one START, STOP or commit may take before its outcome is
%% settled by the next snapshot.
-define(COMMAND_MS, 2000).
-define(TIMEOUT, 5000).
-define(READ_DEADLINE_MS, 2000).
-define(RING, 64).
%% Root's child ids end below 63, so a slot index does too.
-define(SLOT_LIMIT, 63).

-doc "A slot index. Root's child ids end below 63, so no layout reaches it.".
-type slot() :: 0..62.

-doc """
The pool's config: its device and layout, the liveness rounds (period, bump
deadline, rounds to hang, grace), how often each controller re-reads, how
long a start may take, the operator's backoff, and the hung share that marks
the pool degraded.
""".
-type config() :: #{
    device := module(),
    layout := chryso_pool_page:layout(),
    round_ms := pos_integer(),
    round_deadline_ms := pos_integer(),
    hang_rounds := pos_integer(),
    grace_rounds := non_neg_integer(),
    resync_ms := pos_integer(),
    %% The pool port's scan tick (chryso_pool_port), 0 for none.
    scan_ms := non_neg_integer(),
    %% The dispatcher's admission, bound and read periods (chryso_dispatch).
    dispatch := #{
        burst := pos_integer(),
        window := pos_integer(),
        max_pending := pos_integer(),
        drain_ms := pos_integer(),
        routes_ms := pos_integer()
    },
    %% The metrics sampler's period and ring (chryso_metrics).
    metrics := #{period_ms := non_neg_integer(), ring := pos_integer()},
    %% The slot lifecycle's disruption budgets (chryso_budget).
    disruption := [chryso_budget:budget()],
    %% How long a release's drain may take before the slot is fenced.
    drain_deadline_ms := pos_integer(),
    %% How long a faulted slot waits for the dispatcher's settle.
    settle_deadline_ms := pos_integer(),
    %% Quarantines of one workload's slots before it is refused.
    poison_budget := pos_integer() | infinity,
    start_deadline_ms := pos_integer(),
    backoff := chryso_backoff:config(),
    degraded_percent := 0..100
}.

-doc "The part of the pool's config the slot lifecycle reads.".
-type fleet_config() :: #{
    layout := chryso_pool_page:layout(),
    start_deadline_ms := pos_integer(),
    backoff := chryso_backoff:config(),
    resync_ms := pos_integer(),
    disruption := [chryso_budget:budget()],
    drain_deadline_ms := pos_integer(),
    settle_deadline_ms := pos_integer(),
    poison_budget := pos_integer() | infinity,
    atom() => term()
}.

-doc "Slot `K`'s controller as a child of its tree: `temporary`, since the operator restarts it.".
-spec live_child(Config :: config(), K :: slot()) -> supervisor:child_spec().
live_child(Config, K) ->
    #{
        id => live,
        start => {chryso_controller, start_link, [name(K), slot_spec(Config, K)]},
        restart => temporary,
        shutdown => 2000
    }.

-doc """
Slot `K`'s lifecycle as a child of its tree: `transient`, restarted after
a crash at a fresh incarnation (`chryso_slot_tree:start_life/2`), and
`significant`, so its `normal` end, a vacated slot, ends the tree.
""".
-spec life_child(Config :: config(), K :: slot()) -> supervisor:child_spec().
life_child(Config, K) ->
    #{
        id => life,
        start => {chryso_slot_tree, start_life, [K, unit_spec(Config, K, 0)]},
        restart => transient,
        significant => true,
        shutdown => 2000
    }.

-doc "The engine spec of slot `K`'s controller. Its want is kept per slot.".
-spec slot_spec(Config :: config(), K :: slot()) -> chryso_controller:spec().
slot_spec(Config, K) ->
    #{round_ms := Round, round_deadline_ms := D, resync_ms := Resync} = Config,
    #{
        mod => chryso_slot_live,
        params => #{
            slot => K,
            round_ms => Round,
            deadline_ms => D,
            hang_rounds => maps:get(hang_rounds, Config),
            grace_rounds => maps:get(grace_rounds, Config)
        },
        adapter => chryso_slot_adapter,
        adapter_params => #{slot => K},
        resync_ms => Resync,
        read_deadline_ms => ?READ_DEADLINE_MS,
        ring => ?RING,
        intent_key => {?MODULE, want, K}
    }.

-doc "The engine spec of the pool operator.".
-spec operator_spec(Config :: config()) -> chryso_controller:spec().
operator_spec(Config) ->
    #{
        mod => chryso_pool_set,
        params => #{
            slots => slots(Config),
            backoff => maps:get(backoff, Config),
            start_deadline_ms => maps:get(start_deadline_ms, Config),
            degraded_percent => maps:get(degraded_percent, Config)
        },
        adapter => chryso_operator_adapter,
        adapter_params => #{},
        resync_ms => maps:get(resync_ms, Config),
        read_deadline_ms => ?READ_DEADLINE_MS,
        ring => ?RING,
        intent_key => none
    }.

-doc """
The engine spec of slot `K`'s lifecycle (`chryso_slot_unit`), registered as
`life(K)`. `Inc` numbers this incarnation: a restarted lifecycle takes a
higher one, so its rows outrank the dead one's.
""".
-spec unit_spec(Config :: fleet_config(), K :: slot(), Inc :: non_neg_integer()) ->
    chryso_controller:spec().
unit_spec(#{layout := #{classes := Classes, child_base := Base}} = Config, K, Inc) ->
    #{
        mod => chryso_slot_unit,
        params => #{slot => K, inc => Inc, life => life_config(Config)},
        adapter => chryso_slot_unit_adapter,
        adapter_params => #{slot => K, class => lists:nth(K + 1, Classes), child_base => Base},
        resync_ms => maps:get(resync_ms, Config),
        read_deadline_ms => ?READ_DEADLINE_MS,
        ring => ?RING,
        intent_key => none
    }.

-doc """
The engine spec of the pool's admitter (`chryso_pool_admit`). Its table is
kept under this module's `table` key, so an admitter restart recalls it.
""".
-spec admit_spec(Config :: fleet_config()) -> chryso_controller:spec().
admit_spec(#{layout := #{classes := Classes}} = Config) ->
    #{
        mod => chryso_pool_admit,
        params => #{
            classes => Classes,
            budgets => maps:get(disruption, Config),
            poison_budget => maps:get(poison_budget, Config)
        },
        adapter => chryso_pool_admit_adapter,
        adapter_params => #{},
        resync_ms => maps:get(resync_ms, Config),
        read_deadline_ms => ?READ_DEADLINE_MS,
        ring => ?RING,
        intent_key => {?MODULE, table}
    }.

-spec life_config(fleet_config()) -> chryso_slot_life:config().
life_config(Config) ->
    #{
        start_deadline_ms => maps:get(start_deadline_ms, Config),
        drain_deadline_ms => maps:get(drain_deadline_ms, Config),
        settle_deadline_ms => maps:get(settle_deadline_ms, Config),
        command_ms => ?COMMAND_MS,
        backoff => maps:get(backoff, Config)
    }.

-doc """
Place workload `Ref` (a 64-bit reference the worker sees) on the lowest
unassigned slot of `Class`: `{assigned, K}`, or `{error, no_slot | conflict
| poisoned}`, the last once `Ref`'s slots were quarantined the poison
budget's times (`pardon/1` lifts it).
The slot is ready only once Root runs it and its worker reports the
identity committed for it (`fleet/0` shows when). An admission answers once
its slot's published row shows it, or after 2 s (`chryso_pool_fleet`).
""".
-spec assign(Ref :: non_neg_integer(), Class :: non_neg_integer()) ->
    {assigned, non_neg_integer()} | {error, atom()}.
assign(Ref, Class) ->
    chryso_pool_fleet:admit({assign, Ref, Class}).

-doc "Release workload `Ref`'s slot to draining, within the disruption budget.".
-spec release(Ref :: non_neg_integer()) -> {released, non_neg_integer()} | {error, atom()}.
release(Ref) ->
    chryso_pool_fleet:admit({release, Ref}).

-doc """
Return quarantined slot `K` to unassigned: RECLAIM_SLOT goes to Root, and
the slot is unassigned once Root's row shows it stopped.
""".
-spec reclaim(K :: non_neg_integer()) -> {reclaimed, non_neg_integer()} | {error, atom()}.
reclaim(K) ->
    chryso_pool_fleet:admit({reclaim, K}).

-doc "Clear workload `Ref`'s quarantine tally, so it may be assigned again.".
-spec pardon(Ref :: non_neg_integer()) -> pardoned | {error, atom()}.
pardon(Ref) ->
    chryso_pool_fleet:admit({pardon, Ref}).

-doc """
The lifecycle view of every slot that published one, or `unknown` when the
status process is down. A slot whose lifecycle is down is left out.
""".
-spec fleet() -> #{non_neg_integer() => map()} | unknown.
fleet() ->
    case chryso_slot_status:views() of
        unknown -> unknown;
        Views -> #{K => Life || K := #{life := Life} <- Views}
    end.

-doc """
Refold the admitter's decision log and that of every lifecycle whose
published row is not `vacated` through their pure steps: `match`, or the
first that differs with its name. A vacated slot has no lifecycle, and its
log went with it. Exits when the admitter is down; a lifecycle that is down
under a row not vacated answers `{Name, down}`.
""".
-spec fleet_replay() -> match | {atom(), term()}.
fleet_replay() ->
    case chryso_slot_status:rows() of
        unknown ->
            {chryso_slot_status, unknown};
        Rows ->
            case chryso_controller:replay(chryso_pool_fleet, ?TIMEOUT) of
                match -> replays([K || K := #{vacated := false} <- maps:iterator(Rows, ordered)]);
                Differs -> {chryso_pool_fleet, Differs}
            end
    end.

-spec replays([slot()]) -> match | {atom(), term()}.
replays([]) ->
    match;
replays([K | Rest]) ->
    case chryso_controller:ask(life(K), replay, ?TIMEOUT) of
        {reply, match} ->
            replays(Rest);
        {reply, Differs} ->
            {life(K), Differs};
        unknown ->
            %% It may have vacated since the rows were read.
            case chryso_slot_status:rows() of
                #{K := #{vacated := true}} -> replays(Rest);
                _ -> {life(K), down}
            end
    end.

-doc """
The admitter's kept table (`chryso_pool_admit:table()`), as its last keep
left it: empty before the first. What `chryso_slot_keeper` reads to tell
which slots are wanted.
""".
-spec table() -> chryso_pool_admit:table().
table() ->
    case persistent_term:get({?MODULE, table}, none) of
        none -> #{};
        Table -> Table
    end.

-doc """
The slots whose published row is ready, as `chryso_route` routes them, given
each slot's class: none when the status process is down.
""".
-spec ready_routes(Classes :: [non_neg_integer()]) -> [chryso_route:route()].
ready_routes(Classes) ->
    case chryso_slot_status:routes() of
        unknown ->
            [];
        Routes ->
            lists:sort([
                #{slot => K, class => lists:nth(K + 1, Classes), generation => G}
             || {K, G} <- Routes, G > 0
            ])
    end.

-doc """
The registered name of slot `K`'s controller. Root's child ids end below
63, so no layout reaches that index, and no other integer has a name.
""".
-spec name(K :: slot()) -> atom().
name(K) ->
    named(<<"chryso_slot_">>, K).

-doc "The registered name of slot `K`'s tree (`chryso_slot_tree`), for the slots `name/1` names.".
-spec tree(K :: slot()) -> atom().
tree(K) ->
    named(<<"chryso_slot_tree_">>, K).

-doc "The registered name of slot `K`'s lifecycle (`chryso_slot_unit` on the engine).".
-spec life(K :: slot()) -> atom().
life(K) ->
    named(<<"chryso_slot_life_">>, K).

-spec named(binary(), slot()) -> atom().
named(Prefix, K) when is_integer(K), K >= 0, K < ?SLOT_LIMIT ->
    binary_to_atom(<<Prefix/binary, (integer_to_binary(K))/binary>>).

-doc "The pool's slots, slot 0 first.".
-spec slots(Config :: config()) -> [slot()].
slots(#{layout := #{classes := Classes}}) ->
    lists:seq(0, length(Classes) - 1).

-doc "Each slot's report (`unknown` when its controller is down), and the operator's.".
-spec status() -> #{slots := #{non_neg_integer() => map() | unknown}, operator := map() | unknown}.
status() ->
    Operator = report(?OPERATOR),
    Slots =
        case Operator of
            #{conditions := Conds} -> [K || K <- maps:keys(Conds), is_integer(K)];
            unknown -> []
        end,
    #{slots => #{K => describe(K) || K <- lists:sort(Slots)}, operator => Operator}.

-doc "Slot `K`'s report: its conditions and its wake, or `unknown`.".
-spec describe(K :: slot()) -> map() | unknown.
describe(K) ->
    report(name(K)).

-doc """
Want slot `K` to serve generation `G` with identity CRC `Crc`: the
controller's reply, or its refusal (`stale`, `conflict`, `bad_intent`).
""".
-spec want(K :: slot(), G :: pos_integer(), Crc :: non_neg_integer()) ->
    ok | {error, atom()}.
want(K, G, Crc) ->
    chryso_controller:intent(name(K), {want, #{generation => G, identity_crc => Crc}}, ?TIMEOUT).

-doc "Lift slot `K`'s quarantine and backoff.".
-spec revive(K :: non_neg_integer()) -> ok | {error, atom()}.
revive(K) ->
    chryso_controller:intent(?OPERATOR, {revive, K}, ?TIMEOUT).

-doc "Whether slot `K` is deployed at generation `G`.".
-spec deployed(K :: slot(), G :: pos_integer()) -> boolean().
deployed(K, G) ->
    case describe(K) of
        #{conditions := #{K := Conds}} ->
            case chryso_cond:get(ready, Conds) of
                #{status := true, observed_generation := G} -> true;
                _ -> false
            end;
        _ ->
            false
    end.

-spec report(atom()) -> map() | unknown.
report(Name) ->
    case chryso_controller:ask(Name, report, ?TIMEOUT) of
        {reply, Report} -> Report;
        unknown -> unknown
    end.
