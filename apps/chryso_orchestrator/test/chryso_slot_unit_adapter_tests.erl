-module(chryso_slot_unit_adapter_tests).
-moduledoc """
One slot's lifecycle as a process: `chryso_slot_unit` on the engine through
`chryso_slot_unit_adapter`, over the fake pool (`slot_split_rig`). It is
told by hand, as the admitter would tell it.

| Planted defect | Caught by |
|---|---|
| the commit's CRC computed without the slot's class | a_told_unit_brings_its_slot_ready |
| the adapter dropping a commit's answer | a_told_unit_brings_its_slot_ready |
| a publish performed as a request | effects_go_to_their_servers, and the fixture's setup (no row) |
| a lost read fed as an unreadable one | a_lost_or_refused_read_feeds_nothing |
| `stale` classed as acted | answers_are_classed |
| an outcome wrapped for the fleet (`{to, K, _}`) | answers_are_classed |
| the unit's spec taking the first slot's class | a_told_unit_brings_its_slot_ready |

A wrapped Root reply passes the process tests: the slot comes ready from
Root's row, whatever the reply.
""".
-include_lib("eunit/include/eunit.hrl").
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-import(slot_split_rig, [until/1, row/1, view/1, kill/1]).

-define(A, chryso_slot_unit_adapter).
%% Slot 2 is the layout's one slot of class 1: a CRC without the class is wrong there.
-define(K, 2).
-define(PARAMS, #{slot => 1, class => 1, child_base => 6}).
-define(FENCE, #{root_generation => 1, seq => 2}).

setup() ->
    Pids = slot_split_rig:start(),
    _ = slot_split_rig:unit(?K, 1),
    ok = until(fun() -> row(?K) =/= none end),
    Pids.

unit_test_() ->
    {foreach, fun setup/0, fun slot_split_rig:stop/1, [
        fun an_untold_unit_publishes_and_commands_nothing/1,
        fun a_told_unit_brings_its_slot_ready/1,
        fun an_untold_unit_leaves_a_live_worker_alone/1,
        fun a_restarted_unit_outranks_the_dead_one/1
    ]}.

life() -> chryso_slots:life(?K).

%% Ten resyncs untold: rows go out, and no command does (Q4).
an_untold_unit_publishes_and_commands_nothing(_) ->
    #{n := N0} = row(?K),
    Later = until(fun() -> maps:get(n, row(?K)) >= N0 + 10 end),
    #{decided := Decided} = chryso_controller:snapshot(life(), 5000),
    [
        ?_assertEqual(ok, Later),
        ?_assertMatch(#{slot := ?K, inc := 1, told := false, phase := unassigned}, row(?K)),
        ?_assertMatch(#{told := false, life := #{phase := unassigned}}, view(?K)),
        ?_assertEqual(0, Decided),
        ?_assertEqual([], chryso_slot_status:routes())
    ].

%% Told as the admitter tells: committed, started, ready at its generation.
a_told_unit_brings_its_slot_ready(_) ->
    ok = chryso_controller:event(life(), {tell, 1, {bound, 7}}),
    Ready = until(fun() -> chryso_slot_status:routes() =/= [] end),
    G =
        case chryso_slot_status:routes() of
            [{?K, G0}] -> G0;
            _ -> none
        end,
    [
        ?_assertEqual(ok, Ready),
        ?_assert(is_integer(G)),
        ?_assertMatch(#{told := true, applied := 1, owner := 7, phase := ready, gen := G}, row(?K)),
        ?_assertMatch(#{life := #{phase := ready, owner := 7, gen := G}}, view(?K)),
        ?_assertEqual(match, chryso_controller:replay(life(), 5000))
    ].

%% A worker Root runs that this unit never started, under an identity
%% somebody committed: nothing before the tell, and told `free` its next
%% command is the STOP.
an_untold_unit_leaves_a_live_worker_alone(_) ->
    {Port, Commit} = chryso_pool_port:commit_request(?K, 5, 99),
    ok = gen_server:call(Port, Commit, 2000),
    ok = chryso_fake_pool:start(?K, 5),
    Seen = until(fun() -> root_state(?K) =:= live end),
    #{n := N0} = row(?K),
    ok = until(fun() -> maps:get(n, row(?K)) >= N0 + 10 end),
    Untold = root_state(?K),
    Named = row(?K),
    ok = chryso_controller:event(life(), {tell, 1, free}),
    Stopped = until(fun() -> root_state(?K) =:= stopped end),
    [
        ?_assertEqual(ok, Seen),
        ?_assertEqual(live, Untold),
        ?_assertMatch(#{names := 99, told := false}, Named),
        ?_assertEqual(ok, Stopped),
        ?_assertMatch(#{applied := 1, phase := unassigned, owner := none}, row(?K))
    ].

root_state(K) ->
    case view(K) of
        #{life := #{root := #{state := State}}} -> State;
        _ -> unknown
    end.

%% A lifecycle restarted at a higher incarnation: its first row replaces the
%% dead one's, and it is untold again.
a_restarted_unit_outranks_the_dead_one(_) ->
    ok = chryso_controller:event(life(), {tell, 1, {bound, 7}}),
    Ready = until(fun() -> chryso_slot_status:routes() =/= [] end),
    kill(whereis(life())),
    Gone = until(fun() -> row(?K) =:= none end),
    _ = slot_split_rig:unit(?K, 2),
    Back = until(fun() -> row(?K) =/= none end),
    [
        ?_assertEqual(ok, Ready),
        ?_assertEqual(ok, Gone),
        ?_assertEqual(ok, Back),
        ?_assertMatch(#{inc := 2, told := false, applied := 0, names := 7}, row(?K))
    ].

%% --- the callbacks alone --------------------------------------------------------------

a_lost_or_refused_read_feeds_nothing_test_() ->
    Read = #{root => unknown, worker => unknown, identity => none, fence => none},
    [
        ?_assertEqual([], ?A:observation(lost, 3, 0, ?PARAMS)),
        ?_assertEqual([], ?A:observation({reply, {refused, bad_request}}, 3, 0, ?PARAMS)),
        ?_assertEqual([{observed, Read#{read => 3}}], ?A:observation({reply, Read}, 3, 0, ?PARAMS))
    ].

answers_are_classed_test_() ->
    Start = {start, 1, r, 4, ?FENCE},
    Commit = {commit, 1, r, 4, 9},
    Crc = chryso_pool_identity:crc(1, 1, 4, 9),
    [
        ?_assertEqual([{root_reply, r, acted}], ?A:outcome(Start, {ok, ok}, 0, ?PARAMS)),
        ?_assertEqual([{root_reply, r, acted}], ?A:outcome(Start, {ok, already_done}, 0, ?PARAMS)),
        ?_assertEqual([{root_reply, r, retry}], ?A:outcome(Start, {ok, stale}, 0, ?PARAMS)),
        ?_assertEqual([{root_reply, r, retry}], ?A:outcome(Start, {ok, rate_limited}, 0, ?PARAMS)),
        ?_assertEqual(
            [{root_reply, r, {refused, refused}}], ?A:outcome(Start, {ok, refused}, 0, ?PARAMS)
        ),
        ?_assertEqual([], ?A:outcome(Start, {error, lost}, 0, ?PARAMS)),
        ?_assertEqual([{committed, r, Crc}], ?A:outcome(Commit, ok, 0, ?PARAMS)),
        ?_assertEqual(
            [{commit_refused, r, not_stopped}],
            ?A:outcome(Commit, {refused, not_stopped}, 0, ?PARAMS)
        ),
        ?_assertEqual([{answered, r}], ?A:outcome({settle, 1, r, 4}, ok, 0, ?PARAMS)),
        ?_assertEqual([{deadline, r}], ?A:deadline(Start, 0, ?PARAMS))
    ].

effects_go_to_their_servers_test_() ->
    Row = #{
        slot => 1,
        inc => 1,
        n => 1,
        phase => ready,
        gen => 4,
        told => true,
        applied => 1,
        owner => 7,
        names => 7,
        quarantines => 0,
        vacated => false
    },
    [
        ?_assertEqual(
            {notify, chryso_slot_status, {publish, self(), 1, Row, #{}}},
            ?A:perform({publish, 1, Row, #{}}, #{}, ?PARAMS)
        ),
        ?_assertMatch(
            {request, r, {chryso_dispatch, {drain, 1, 4}}},
            ?A:perform({drain, 1, r, 4}, #{}, ?PARAMS)
        ),
        ?_assertEqual(
            {request, r, chryso_pool_port:commit_request(1, 4, 9)},
            ?A:perform({commit, 1, r, 4, 9}, #{}, ?PARAMS)
        ),
        ?_assertEqual(
            {request, r, chryso_root_port:slot_command_request(r, stop, 7, ?FENCE, 4, 99)},
            ?A:perform({stop, 1, r, 4, ?FENCE}, #{r => 99}, ?PARAMS)
        )
    ].
