-module(chryso_slot_keeper_tests).
-moduledoc """
How `chryso_slot_keeper` tells a vacated slot from a crashed one, over real
slot trees whose lifecycle is a stub that publishes what it is told and ends
as it is told. A controller goes down with `shutdown` either way.

| Planted defect | Caught by |
|---|---|
| a vacated end counted as a crash | a_vacate_is_no_crash |
| a vacated row judged by what the keeper had seen (W80) | a_vacate_before_the_watch_is_no_crash |
| any vacated row taken as this tree's | an_old_vacated_row_excuses_no_crash |
| a slot whose row does not say `vacated` forgiven | a_controller_that_dies_alone_is_a_crash |
| `wanted` without the admitter's table | an_entry_past_the_row_wants_the_slot |
| `wanted` without Root's row | a_live_row_wants_the_slot |
| a slot with no row not wanted | a_slot_with_no_row_is_wanted |
""".
-include_lib("eunit/include/eunit.hrl").
-export([stub/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(K, 0).
-define(LAYOUT, #{classes => [0], child_base => 6}).

setup() ->
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    {ok, Port} = chryso_pool_port:start_link(chryso_fake_pool, ?LAYOUT),
    ok = slot_split_rig:until(fun chryso_fake_pool:held/0),
    ok = chryso_fake_pool:stop_row(?K),
    {ok, Status} = chryso_slot_status:start_link(#{?K => chryso_slots:life(?K)}),
    Life = #{
        id => life,
        start => {?MODULE, stub, []},
        restart => transient,
        significant => true
    },
    {ok, Trees} = chryso_slot_tree_sup:start_link(#{?K => Life}),
    {ok, Keeper} = chryso_slot_keeper:start_link(#{
        ?K => #{
            id => live,
            start => {gen_event, start_link, [{local, chryso_slots:name(?K)}]},
            restart => temporary
        }
    }),
    Pids = [Keeper, Trees, Status, Port],
    [unlink(P) || P <- Pids],
    Pids.

cleanup(Pids) ->
    [
        begin
            Ref = monitor(process, P),
            exit(P, shutdown),
            receive
                {'DOWN', Ref, process, P, _} -> ok
            after 1000 -> slot_split_rig:kill(P)
            end
        end
     || P <- Pids
    ],
    ok = pool_test_config:forget(),
    chryso_fake_pool:stop().

keeper_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun a_vacate_is_no_crash/1,
        fun a_vacate_before_the_watch_is_no_crash/1,
        fun an_old_vacated_row_excuses_no_crash/1,
        fun a_tree_that_goes_is_a_crash/1,
        fun a_controller_that_dies_alone_is_a_crash/1,
        fun a_slot_with_no_row_is_wanted/1,
        fun an_entry_past_the_row_wants_the_slot/1,
        fun a_live_row_wants_the_slot/1,
        fun nobody_to_ask_is_unknown/1
    ]}.

a_vacate_is_no_crash(_) ->
    started = start(),
    ok = vacate(1),
    [?_assertEqual({[], #{}, []}, read())].

%% As at boot: the tree is there first, and its last row is out before the
%% keeper watches.
a_vacate_before_the_watch_is_no_crash(_) ->
    publish(1, true),
    started = start(),
    chryso_slots:life(?K) ! finish,
    ok = gone(),
    [?_assertEqual({[], #{}, []}, read())].

%% The slot vacated once; its next lifecycle publishes nothing before the
%% tree is killed. The old row still says `vacated`.
an_old_vacated_row_excuses_no_crash(_) ->
    started = start(),
    ok = vacate(1),
    started = start(),
    ok = tree_killed(),
    [?_assertMatch({[], #{?K := [_]}, []}, read())].

a_tree_that_goes_is_a_crash(_) ->
    started = start(),
    publish(1, false),
    ok = tree_killed(),
    [?_assertMatch({[], #{?K := [_]}, [?K]}, read())].

%% Its tree, its lifecycle and that lifecycle's row are all still there.
a_controller_that_dies_alone_is_a_crash(_) ->
    started = start(),
    publish(1, false),
    slot_split_rig:kill(whereis(chryso_slots:name(?K))),
    ok = slot_split_rig:until(fun() -> element(1, read()) =:= [] end),
    [?_assertMatch({[], #{?K := [_]}, [?K]}, read())].

a_slot_with_no_row_is_wanted(_) ->
    [?_assertEqual({[], #{}, [?K]}, read())].

an_entry_past_the_row_wants_the_slot(_) ->
    started = start(),
    ok = vacate(1),
    Before = read(),
    persistent_term:put({chryso_slots, table}, #{?K => {2, {bound, 7}}}),
    [?_assertEqual({[], #{}, []}, Before), ?_assertEqual({[], #{}, [?K]}, read())].

a_live_row_wants_the_slot(_) ->
    started = start(),
    ok = vacate(1),
    {Port, Commit} = chryso_pool_port:commit_request(?K, 5, 99),
    ok = gen_server:call(Port, Commit),
    ok = chryso_fake_pool:start(?K, 5),
    [?_assertEqual({[], #{}, [?K]}, read())].

%% No status process, then no port with a vacated slot to ask it about.
nobody_to_ask_is_unknown([_Keeper, _Trees, Status, Port]) ->
    started = start(),
    ok = vacate(1),
    slot_split_rig:kill(Port),
    NoPort = read(),
    slot_split_rig:kill(Status),
    [
        ?_assertEqual({[], #{}, unknown}, NoPort),
        ?_assertEqual({[], #{}, unknown}, read())
    ].

%% --- the slot -----------------------------------------------------------------------

start() ->
    {Keeper, Request} = chryso_slot_keeper:start_request(?K),
    {Started, _Inc} = gen_server:call(Keeper, Request),
    Started.

read() ->
    {Keeper, Request} = chryso_slot_keeper:read_request(),
    #{children := Children, windows := Windows, wanted := Wanted} = gen_server:call(
        Keeper, Request
    ),
    {Children, Windows, Wanted}.

%% The stub's last row says `vacated`, it ends `normal`, and the keeper has
%% seen the controller go with the tree.
vacate(N) ->
    publish(N, true),
    chryso_slots:life(?K) ! finish,
    gone().

tree_killed() ->
    slot_split_rig:kill(whereis(chryso_slots:tree(?K))),
    gone().

gone() ->
    slot_split_rig:until(fun() ->
        whereis(chryso_slots:tree(?K)) =:= undefined andalso element(1, read()) =:= []
    end).

publish(N, Vacated) ->
    Row = #{
        slot => ?K,
        inc => erlang:unique_integer([monotonic, positive]),
        n => N,
        told => true,
        applied => 1,
        phase => unassigned,
        owner => none,
        gen => 0,
        names => none,
        quarantines => 0,
        vacated => Vacated
    },
    chryso_slots:life(?K) ! {publish, self(), Row},
    receive
        {published, Row} -> ok
    end.

%% A lifecycle that only does as it is told.
stub() ->
    proc_lib:start_link(erlang, apply, [
        fun() ->
            true = register(chryso_slots:life(?K), self()),
            proc_lib:init_ack({ok, self()}),
            stub_loop()
        end,
        []
    ]).

stub_loop() ->
    receive
        {publish, From, Row} ->
            {Server, Msg} = chryso_slot_status:publication(?K, Row, #{}),
            ok = gen_server:cast(Server, Msg),
            _ = chryso_slot_status:rows(),
            From ! {published, Row},
            stub_loop();
        finish ->
            ok
    end.
