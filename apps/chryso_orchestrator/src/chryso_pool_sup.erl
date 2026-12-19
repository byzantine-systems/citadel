-module(chryso_pool_sup).
-moduledoc """
The pool, `rest_for_one`. A child restarts with those before it only when
it cannot run on from their new incarnation:

1. `chryso_pool_port`, the one owner of `/dev/chrysopool`.
2. `chryso_pool_fleet`, the slot lifecycle (`chryso_slot_fleet`): which
   workload runs where, committed and started through the ports.
3. `chryso_dispatch`, which routes work to the slots the lifecycle has
   ready.
4. `chryso_slot_sup`, the slot liveness controllers.
5. `chryso_slot_keeper`, which starts and watches them.
6. `chryso_pool_operator`, which keeps one controller per slot through the
   keeper and reports a hung slot to the fleet by name.
7. `chryso_metrics_sup`, which keeps `chryso_metrics`, the sampler (B6.11),
   and keeps its crashes out of this supervisor's intensity.

Liveness follows the lifecycle: a restarted fleet adopts every slot by STOP
and a newer generation, so a liveness crash must not restart it. In return
a fleet or dispatcher crash restarts liveness, whose windows read `unknown`
until a round closes. A port crash restarts everything. Laws R1 to R3 in
`prop_pool_restart`.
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
            id => chryso_pool_fleet,
            start =>
                {chryso_controller, start_link, [
                    chryso_pool_fleet, chryso_slots:fleet_spec(Config)
                ]},
            shutdown => 2000
        },
        #{
            id => chryso_dispatch,
            start => {chryso_dispatch, start_link, [dispatch(Config)]},
            shutdown => 2000
        },
        #{
            id => chryso_slot_sup,
            start => {chryso_slot_sup, start_link, [Config]},
            type => supervisor,
            shutdown => infinity
        },
        #{
            id => chryso_slot_keeper,
            start => {chryso_slot_keeper, start_link, [chryso_slots:slots(Config)]},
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
