-module(chryso_pool_sup).
-moduledoc """
The pool, `rest_for_one`, 3 restarts in 10 s. A crash restarts what
follows it:

1. `chryso_pool_port`, the one owner of `/dev/chrysopool`.
2. `chryso_slot_status`, each slot's newest published row and view.
3. `chryso_slot_tree_sup`, one tree per slot (`chryso_slot_tree`) holding
   that slot's processes: its lifecycle and its liveness controller.
4. `chryso_pool_fleet`, the admitter (`chryso_pool_admit`): which workload
   each slot is for, kept in its table and told to the slot's lifecycle.
5. `chryso_dispatch`, which routes work to the slots whose rows are ready.
6. `chryso_slot_keeper`, which starts and watches the trees' controllers.
7. `chryso_pool_operator`, which keeps one controller per slot through the
   keeper and reports a hung slot to that slot's lifecycle.
8. `chryso_metrics_sup`, which keeps `chryso_metrics`, the sampler (B6.11),
   and keeps its crashes out of this supervisor's intensity.

The status process and the slot trees come right after the port, so no
crash of the fleet, the dispatcher, the keeper or the operator reaches a
slot's processes, and a slot's own crashes are its tree's, never this
supervisor's (W48). The status process is ahead of the trees: a row is
never published to a process younger than its writer. The four after the
trees keep the order they had.

Each tree's lifecycle (`chryso_slot_unit`) commits, starts and stops its
own slot once the admitter told it what the slot is for. The admitter's
table is kept (`{chryso_slots, table}`), so a restarted admitter recalls it
and tells nobody whose row already applied its entry: a fleet or dispatcher
crash moves no slot's generation. The order of the four after the trees is
not a restart dependency: routes, views and rows come from the status
process. Laws T1 to T10 and Q5 in `prop_pool_restart`.
""".
-behaviour(supervisor).

-export([start_link/1, init/1]).

%% What a request journal holds after its work reserve (15 entries, reserve
%% 2), and the settled requests each ledger remembers.
-define(SLOT_MAX, 13).
-define(KEEP, 64).

-doc "Start the pool from a validated `Config`.".
-spec start_link(Config :: chryso_slots:config()) -> supervisor:startlink_ret().
start_link(Config) ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, Config).

-doc false.
-spec init(chryso_slots:config()) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init(#{device := Device, layout := Layout} = Config) ->
    Flags = #{strategy => rest_for_one, intensity => 3, period => 10},
    Slots = chryso_slots:slots(Config),
    Children = [
        #{
            id => chryso_pool_port,
            start =>
                {chryso_pool_port, start_link, [
                    Device, Layout, #{scan_ms => maps:get(scan_ms, Config)}
                ]},
            shutdown => 2000
        },
        #{
            id => chryso_slot_status,
            start =>
                {chryso_slot_status, start_link, [#{K => chryso_slots:life(K) || K <- Slots}]},
            shutdown => 2000
        },
        #{
            id => chryso_slot_tree_sup,
            start =>
                {chryso_slot_tree_sup, start_link, [
                    #{K => chryso_slots:life_child(Config, K) || K <- Slots}
                ]},
            type => supervisor,
            shutdown => infinity
        },
        #{
            id => chryso_pool_fleet,
            start =>
                {chryso_pool_fleet, start_link, [chryso_slots:admit_spec(Config)]},
            shutdown => 2000
        },
        #{
            id => chryso_dispatch,
            start => {chryso_dispatch, start_link, [dispatch(Config)]},
            shutdown => 2000
        },
        #{
            id => chryso_slot_keeper,
            start =>
                {chryso_slot_keeper, start_link, [
                    #{K => chryso_slots:live_child(Config, K) || K <- Slots}
                ]},
            shutdown => 2000
        },
        #{
            id => chryso_pool_operator,
            start =>
                {chryso_controller, start_link, [
                    chryso_pool_operator, chryso_slots:operator_spec(Config)
                ]},
            shutdown => 2000
        },
        #{
            id => chryso_metrics_sup,
            start => {chryso_metrics_sup, start_link, [metrics(Config)]},
            type => supervisor,
            shutdown => infinity
        }
    ],
    {ok, {Flags, Children}}.

%% The dispatcher's config: the pool's settings, the journal's bound and
%% the routes' source.
-spec dispatch(chryso_slots:config()) -> chryso_dispatch:config().
dispatch(#{layout := #{classes := Classes}, dispatch := Settings}) ->
    #{
        burst := Burst,
        window := Window,
        max_pending := Max,
        drain_ms := Drain,
        routes_ms := RoutesMs
    } = Settings,
    #{
        slot_max => ?SLOT_MAX,
        keep => ?KEEP,
        burst => Burst,
        window => Window,
        max_pending => Max,
        drain_ms => Drain,
        routes_ms => RoutesMs,
        routes => fun() -> chryso_slots:ready_routes(Classes) end
    }.

-spec metrics(chryso_slots:config()) -> chryso_metrics:config().
metrics(#{layout := #{classes := Classes}, metrics := #{period_ms := Period, ring := Ring}}) ->
    #{period_ms => Period, ring => Ring, classes => Classes}.
