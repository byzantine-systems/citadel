-module(chryso_pool_fleet_tests).
-moduledoc """
`chryso_pool_fleet` over the fake pool (`slot_split_rig`), a lifecycle per
slot: what its start and its `admit/1` wait for, and that each wait ends.

- **Heard at start**: when `start_link/2` returns, the admitter has read a
  row from every slot that applied its entry, so the first assign is placed.
- **A start ends**: with no lifecycle running it returns after `heard_ms`,
  logs the slots missing, and hears them when they come.
- **Fresh**: an admission is decided on rows read after the call, by an
  admitter that reads at no other time.
- **Visible**: when an admission returns, its slot's published row has
  applied it; with the lifecycle held it returns after 2 s all the same.
- The reply is the admitter's, and a refusal waits for nothing.

| Planted defect | Caught by |
|---|---|
| a start that waits for nobody | the_first_assign_is_placed, a_start_ends_unheard |
| a start that waits for a row, not for its entry applied | the_first_assign_is_placed |
| a wait that gives up 20 s late | a_start_ends_unheard, a_held_lifecycle_delays_no_answer_past_the_bound |
| an intent with no read before it | an_admission_reads_first, an_admission_is_visible |
| an admission that returns before its row | an_admission_is_visible, a_held_lifecycle_delays_no_answer_past_the_bound |
| an admission that waits ten times its bound | a_held_lifecycle_delays_no_answer_past_the_bound |
| a refusal that waits | a_refusal_waits_for_nothing |
""".
-include_lib("eunit/include/eunit.hrl").
-export([log/2]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-import(slot_split_rig, [until/1, row/1, kill/1, table/0]).

-define(HEARD_MS, 2000).

setup() ->
    Pids = slot_split_rig:start(),
    [slot_split_rig:unit(K, 1) || K <- [0, 1, 2]],
    Pids.

fleet_test_() ->
    {foreach, fun setup/0, fun slot_split_rig:stop/1, [
        fun the_first_assign_is_placed/1,
        fun an_admission_reads_first/1,
        fun an_admission_is_visible/1,
        fun a_held_lifecycle_delays_no_answer_past_the_bound/1,
        fun a_restarted_admitter_hears_at_once/1,
        fun a_refusal_waits_for_nothing/1
    ]}.

%% No settling between the start and the questions: the start did it.
the_first_assign_is_placed(_) ->
    _ = slot_split_rig:fleet(?HEARD_MS),
    Model = chryso_controller:model(chryso_pool_fleet, 5000),
    Applied = [A || #{applied := A} <- maps:values(chryso_pool_admit:rows(Model))],
    Table = chryso_pool_admit:table(Model),
    Large = chryso_pool_fleet:admit({assign, 5, 1}),
    Small = chryso_pool_fleet:admit({assign, 7, 0}),
    [
        ?_assertEqual(#{0 => {1, free}, 1 => {1, free}, 2 => {1, free}}, Table),
        ?_assertEqual([1, 1, 1], Applied),
        ?_assertEqual({assigned, 2}, Large),
        ?_assertEqual({assigned, 0}, Small)
    ].

%% The admitter reads at its start and when asked, never by its own clock.
%% The release needs the slot's ready row: an admitter deciding on its last
%% reading, taken before the slot started, refuses it `not_ready`.
an_admission_reads_first(_) ->
    Spec = chryso_slots:admit_spec(slot_split_rig:config()),
    _ = slot_split_rig:fleet(Spec#{resync_ms := 600000}, ?HEARD_MS),
    Assigned = chryso_pool_fleet:admit({assign, 7, 0}),
    ok = until(fun() -> chryso_slot_status:routes() =/= [] end),
    Released = chryso_pool_fleet:admit({release, 7}),
    [
        ?_assertEqual({assigned, 0}, Assigned),
        ?_assertEqual({released, 0}, Released),
        ?_assertMatch(#{applied := 3, phase := draining}, row(0))
    ].

%% Slot 0's lifecycle is held for 150 ms. The admission waits for it, and
%% its row shows the owner the moment the call returns.
an_admission_is_visible(_) ->
    _ = slot_split_rig:fleet(?HEARD_MS),
    Holder = hold(chryso_slots:life(0)),
    {ok, _} = timer:send_after(150, Holder, release),
    {Micros, Assigned} = timer:tc(fun() -> chryso_pool_fleet:admit({assign, 7, 0}) end),
    Row = row(0),
    ok = until(fun() -> chryso_slot_status:routes() =/= [] end),
    Released = chryso_pool_fleet:admit({release, 7}),
    After = {maps:get(phase, row(0)), chryso_slot_status:routes()},
    [
        ?_assertEqual({assigned, 0}, Assigned),
        ?_assertMatch(M when M >= 100000, Micros),
        ?_assertMatch(#{applied := 2, owner := 7}, Row),
        ?_assertEqual({released, 0}, Released),
        ?_assertEqual({draining, []}, After)
    ].

%% The lifecycle is held past the bound: the answer comes at the bound, and
%% the lifecycle applies it once it runs.
a_held_lifecycle_delays_no_answer_past_the_bound(_) ->
    _ = slot_split_rig:fleet(?HEARD_MS),
    Holder = hold(chryso_slots:life(0)),
    {Micros, Assigned} = timer:tc(fun() -> chryso_pool_fleet:admit({assign, 7, 0}) end),
    Held = row(0),
    Holder ! release,
    Applied = until(fun() ->
        case row(0) of
            #{applied := 2, owner := 7} -> true;
            _ -> false
        end
    end),
    [
        ?_assertEqual({assigned, 0}, Assigned),
        ?_assertMatch(M when M >= 2000000, Micros),
        ?_assertMatch(M when M < 4000000, Micros),
        ?_assertMatch(#{applied := 1, owner := none}, Held),
        ?_assertEqual(ok, Applied)
    ].

%% A killed admitter's successor recalls its table, finds every row applied
%% and waits for nothing more (Q5: it tells nobody).
a_restarted_admitter_hears_at_once(_) ->
    _ = slot_split_rig:fleet(?HEARD_MS),
    {assigned, 0} = chryso_pool_fleet:admit({assign, 9, 0}),
    ok = until(fun() -> chryso_slot_status:routes() =/= [] end),
    Before = {table(), [maps:remove(n, row(K)) || K <- [0, 1, 2]]},
    kill(whereis(chryso_pool_fleet)),
    {Micros, _} = timer:tc(fun() -> slot_split_rig:fleet(?HEARD_MS) end),
    Recalled = table(),
    Again = chryso_pool_fleet:admit({assign, 9, 0}),
    After = {table(), [maps:remove(n, row(K)) || K <- [0, 1, 2]]},
    [
        ?_assertEqual(element(1, Before), Recalled),
        ?_assertMatch(M when M < 1000000, Micros),
        ?_assertEqual({assigned, 0}, Again),
        ?_assertEqual(Before, After)
    ].

a_refusal_waits_for_nothing(_) ->
    _ = slot_split_rig:fleet(?HEARD_MS),
    {Micros, Replies} = timer:tc(fun() ->
        [
            chryso_pool_fleet:admit(I)
         || I <- [{release, 99}, {reclaim, 0}, {pardon, 9}, {assign, 1, 7}, nonsense]
        ]
    end),
    [
        ?_assertEqual(
            [
                {error, unknown_workload},
                {error, not_quarantined},
                pardoned,
                {error, no_slot},
                {error, bad_intent}
            ],
            Replies
        ),
        ?_assertMatch(M when M < 1000000, Micros)
    ].

%% No lifecycle runs: the start gives up at its bound, says who is missing,
%% and the admitter hears the lifecycles when they start.
a_start_ends_unheard_test_() ->
    {setup, fun slot_split_rig:start/0, fun slot_split_rig:stop/1, fun(_) ->
        ok = logger:add_handler(?MODULE, ?MODULE, #{level => warning, config => #{to => self()}}),
        {Micros, Fleet} = timer:tc(fun() -> slot_split_rig:fleet(150) end),
        ok = logger:remove_handler(?MODULE),
        Missing =
            receive
                {unheard, Slots} -> Slots
            after 0 -> none
            end,
        [slot_split_rig:unit(K, 1) || K <- [0, 1, 2]],
        Heard = until(fun() -> chryso_pool_fleet:admit({assign, 7, 0}) =:= {assigned, 0} end),
        [
            ?_assert(is_pid(Fleet)),
            ?_assertMatch(M when M >= 150000, Micros),
            ?_assertMatch(M when M < 2000000, Micros),
            ?_assertEqual([0, 1, 2], Missing),
            ?_assertEqual(ok, Heard)
        ]
    end}.

%% The handler: the start's warning, sent to the test.
log(#{msg := {report, #{what := fleet_unheard, slots := Slots}}}, #{config := #{to := To}}) ->
    To ! {unheard, Slots},
    ok;
log(_Event, _Config) ->
    ok.

%% Suspend the process registered as `Name` until this holder is told
%% `release`. The one process that suspends is the one that may resume.
hold(Name) ->
    Self = self(),
    Pid = whereis(Name),
    Holder = spawn(fun() ->
        true = erlang:suspend_process(Pid),
        Self ! {held, self()},
        receive
            release -> true = erlang:resume_process(Pid)
        end
    end),
    receive
        {held, Holder} -> Holder
    end.
