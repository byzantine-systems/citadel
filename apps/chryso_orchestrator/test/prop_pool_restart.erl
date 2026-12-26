-module(prop_pool_restart).
-moduledoc """
What a crash under `chryso_pool_sup` renews and what it keeps, over a pool
with three ready slots. The pool's own children start in the order `?OWN`
gives; a slot's tree, its lifecycle and its liveness controller hang under
the third.

- **T1**: a liveness controller's crash renews it alone, and four in a row
  leave its tree standing. A slot tree's end renews that tree, its
  lifecycle and its controller alone.
- **T2**: a lifecycle's crash renews it alone, at a higher incarnation; its
  slot comes back ready at a newer generation and no other generation moves.
- **T3**: four lifecycle crashes of one slot within 10 s end that slot's
  tree alone, the operator brings it back, and the pool stays up.
- **T4**: a dispatcher crash keeps the port, the status process, every
  slot's processes, the fleet and every generation.
- **T5**: a fleet crash keeps the port, the status process, every slot's
  processes and every generation.
- **T6**: a keeper, operator or sampler supervisor crash keeps everything
  started before it and every generation.
- **T7**: a port crash renews everything, a status crash everything but
  the port, a slot tree supervisor crash everything after the status.
- **T8**: four crashes of the pool's own children within 10 s stop the pool
  with reason `shutdown`, and every process under it. Three do not.
- **T9**: a killed supervisor costs the pool one restart and no slot a
  crash, even while the children it left still hold their names (S47).
- **T10**: no crash changes the admitter's table.
- **Q5**: a crash sends no tell to a lifecycle it does not renew: every
  such lifecycle's row had applied its entry. Seen by tracing, since a tell
  at the applied number changes nothing a row shows.

- **I1**: an `ok` answer carries its own request's result, whatever a
  dispatcher that ended left in the journal (`one_request_per_id` in
  `specs/pool`).
- **I2**: every request made after the last dispatcher crash is served.

A supervisor counts restarts by the second, so T8 claims a stop only for
kills spanning under 10 s and none between 10 and 11 s.

| Planted defect | Caught by |
|---|---|
| request ids starting again in each dispatcher | prop_an_answer_is_its_own_request (I1) |
| the slot trees after the dispatcher (W48) | prop_a_crash_touches_only_what_follows_it (T4) |
| the slot trees after the fleet | prop_a_crash_touches_only_what_follows_it (T5) |
| the keeper and operator ahead of the fleet | prop_a_crash_touches_only_what_follows_it (T6) |
| the dispatcher ahead of the fleet | prop_a_crash_touches_only_what_follows_it (T4) |
| the admitter's table not recalled | prop_a_crash_touches_only_what_follows_it (T10) |
| a restarted admitter that tells every unit once | prop_a_crash_touches_only_what_follows_it, prop_each_own_child_renews_what_follows_it (Q5) |
| slot trees `transient` under their supervisor | prop_a_crash_touches_only_what_follows_it (T1) |
| the liveness controller `permanent` in its tree | prop_a_liveness_loop_keeps_its_tree (T1) |
| the lifecycle `temporary` in its tree | prop_a_crash_touches_only_what_follows_it (T2) |
| the lifecycle restarted at its old incarnation | prop_a_crash_touches_only_what_follows_it (T2) |
| a lifecycle that commits at the generation it saw | prop_a_crash_touches_only_what_follows_it (T2) |
| a slot tree's intensity 4 | prop_a_lifecycle_loop_ends_its_tree_alone (T3) |
| the status process after the slot trees | prop_each_own_child_renews_what_follows_it (T7) |
| a lifecycle that plans before it is told | not here: the kept table names the same owner, so its early STOP is the one the tell leads to. `chryso_slot_unit_adapter_tests:an_untold_unit_leaves_a_live_worker_alone` and `prop_slot_unit` (Q4) |
| the pool's intensity 4 | prop_the_fourth_crash_stops_the_pool (T8) |
| the pool's intensity 2 | prop_the_fourth_crash_stops_the_pool (T8) |
| `chryso_metrics_sup` not reaping | prop_a_killed_supervisor_costs_one_restart (T9) |
| `chryso_slot_tree_sup` not reaping | prop_a_killed_supervisor_costs_one_restart (T9) |
""".
-include_lib("proper/include/proper.hrl").

-export([prop_a_crash_touches_only_what_follows_it/0, prop_every_victim_is_reached/0]).
-export([prop_each_own_child_renews_what_follows_it/0]).
-export([prop_a_liveness_loop_keeps_its_tree/0, prop_the_fourth_crash_stops_the_pool/0]).
-export([prop_a_lifecycle_loop_ends_its_tree_alone/0]).
-export([prop_a_killed_supervisor_costs_one_restart/0]).
-export([prop_an_answer_is_its_own_request/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).
-define(SLOTS, [0, 1, 2]).
%% The pool supervisor's children, in start order.
-define(OWN, [
    chryso_pool_port,
    chryso_slot_status,
    chryso_slot_tree_sup,
    chryso_pool_fleet,
    chryso_dispatch,
    chryso_slot_keeper,
    chryso_pool_operator,
    chryso_metrics_sup
]).
%% The window of the pool's intensity and of a slot tree's.
-define(WINDOW_MS, 10000).
%% A tell as a lifecycle receives it, as a match pattern.
-define(TELL, {'$gen_cast', {event, {tell, '_', '_'}}}).

prop_a_crash_touches_only_what_follows_it() ->
    proper:numtests(
        25,
        ?FORALL(
            Victims,
            victims(),
            begin
                {_Span, Wrong} = run(Victims),
                ?WHENFAIL(
                    io:format("victims ~0p~nwrong ~0p~n", [Victims, Wrong]),
                    aggregate([side(V) || V <- Victims], Wrong =:= [])
                )
            end
        )
    ).

%% T4 to T7 once for each of the pool's own children, whatever the draw above
%% reached.
prop_each_own_child_renews_what_follows_it() ->
    proper:numtests(
        1,
        ?FORALL(
            Slot,
            elements(?SLOTS),
            conjunction([
                {side(V), equals([], element(2, run([V])))}
             || V <- ?OWN ++ [{tree, Slot}, {slot, Slot}, {life, Slot}]
            ])
        )
    ).

prop_every_victim_is_reached() ->
    proper:numtests(
        1,
        ?FORALL(
            Runs,
            vector(200, victims()),
            begin
                Seen = lists:usort(lists:append([reached(R) || R <- Runs])),
                Want = lists:usort([after_newer | [side(V) || V <- watched(), V =/= sampler(V)]]),
                ?WHENFAIL(io:format("missing ~0p~n", [Want -- Seen]), Want -- Seen =:= [])
            end
        )
    ).

%% Four kills of one controller, which a tree that restarted it itself would
%% not outlast.
prop_a_liveness_loop_keeps_its_tree() ->
    proper:numtests(
        4,
        ?FORALL(
            K,
            elements(?SLOTS),
            begin
                {Span, Wrong} = run(lists:duplicate(4, {slot, K})),
                ?WHENFAIL(
                    io:format("slot ~0p~nwrong ~0p~n", [K, Wrong]),
                    aggregate([{in_window, Span < ?WINDOW_MS}], Wrong =:= [])
                )
            end
        )
    ).

%% Four kills of one lifecycle: the first three renew it alone, the fourth
%% ends its tree, which the operator brings back with both its processes.
prop_a_lifecycle_loop_ends_its_tree_alone() ->
    proper:numtests(
        3,
        ?FORALL(
            K,
            elements(?SLOTS),
            begin
                {Span, Wrong} = run(lists:duplicate(3, {life, K}) ++ [{last_life, K}]),
                ?WHENFAIL(
                    io:format("slot ~0p~nspan ~0p ms~nwrong ~0p~n", [K, Span, Wrong]),
                    aggregate(
                        [{in_window, Span < ?WINDOW_MS}],
                        Span >= ?WINDOW_MS orelse Wrong =:= []
                    )
                )
            end
        )
    ).

prop_the_fourth_crash_stops_the_pool() ->
    proper:numtests(
        8,
        ?FORALL(
            Victims,
            ?LET(N, elements([3, 4]), vector(N, elements(?OWN))),
            begin
                {Span, Outcome, Left} = spent(Victims),
                Claim =
                    case length(Victims) of
                        3 -> up;
                        4 when Span < ?WINDOW_MS -> {down, shutdown};
                        4 when Span > ?WINDOW_MS + 1000 -> up;
                        4 -> Outcome
                    end,
                ?WHENFAIL(
                    io:format(
                        "victims ~0p~nspan ~0p ms~noutcome ~0p, claimed ~0p~nleft ~0p~n",
                        [Victims, Span, Outcome, Claim, Left]
                    ),
                    aggregate(
                        [{length(Victims), Outcome}],
                        Outcome =:= Claim andalso Left =:= []
                    )
                )
            end
        )
    ).

prop_a_killed_supervisor_costs_one_restart() ->
    proper:numtests(
        6,
        ?FORALL(
            Victim,
            elements([chryso_metrics_sup, chryso_slot_tree_sup]),
            begin
                Wrong = orphaned(Victim),
                ?WHENFAIL(
                    io:format("victim ~0p~nwrong ~0p~n", [Victim, Wrong]),
                    aggregate([Victim], Wrong =:= [])
                )
            end
        )
    ).

prop_an_answer_is_its_own_request() ->
    proper:numtests(
        25,
        ?FORALL(
            Cmds,
            requests(),
            begin
                Wrong = serve(Cmds),
                ?WHENFAIL(
                    io:format("commands ~0p~nwrong ~0p~n", [Cmds, Wrong]),
                    aggregate(Cmds, Wrong =:= [])
                )
            end
        )
    ).

%% --- generators -------------------------------------------------------------------

%% An echo while the workers wake on a publish, one while they sleep through
%% it, and a dispatcher crash.
requests() ->
    ?LET(
        N,
        range(2, 8),
        ?LET(Cmds, vector(N, frequency([{3, awake}, {3, asleep}, {2, restart}])), capped(Cmds, 2))
    ).

%% At most `Left` restarts, one short of the supervisor's intensity.
capped([], _Left) -> [];
capped([restart | Rest], 0) -> capped(Rest, 0);
capped([restart | Rest], Left) -> [restart | capped(Rest, Left - 1)];
capped([Cmd | Rest], Left) -> [Cmd | capped(Rest, Left)].

%% At most two of the supervisor's own children, one short of its intensity.
victims() ->
    ?LET(N, range(1, 3), ?LET(Vs, vector(N, victim()), spared(Vs, 2))).

spared([], _Left) -> [];
spared([{_, _} = V | Rest], Left) -> [V | spared(Rest, Left)];
spared([_ | Rest], 0) -> spared(Rest, 0);
spared([V | Rest], Left) -> [V | spared(Rest, Left - 1)].

victim() ->
    frequency([
        {5, elements(?OWN)},
        {3, {slot, elements(?SLOTS)}},
        {2, {life, elements(?SLOTS)}},
        {2, {tree, elements(?SLOTS)}}
    ]).

side({Kind, _}) -> Kind;
side(Own) -> Own.

%% The sampler is watched and never a victim: its crashes are
%% `chryso_slots_tests`'.
sampler(V) when V =:= chryso_metrics; V =:= chryso_metrics_retrying -> V;
sampler(_) -> none.

%% `after_newer`: a victim that keeps every lifecycle, struck after one
%% that renewed some.
reached(Victims) ->
    After = lists:dropwhile(fun(V) -> newer(V) =:= [] end, Victims),
    [after_newer || lists:any(fun(V) -> newer(V) =:= [] end, After)] ++
        [side(V) || V <- Victims].

%% --- the laws' table --------------------------------------------------------------

%% What a kill of `Victim` renews: itself and what it holds and, for one of
%% the pool's own children, everything started after it.
renewed({slot, K}) ->
    [{slot, K}];
renewed({life, K}) ->
    [{life, K}];
%% The kill that spends the tree's intensity.
renewed({last_life, K}) ->
    renewed({tree, K});
renewed({tree, K}) ->
    [{tree, K}, {life, K}, {slot, K}];
renewed(Own) ->
    After = lists:dropwhile(fun(N) -> N =/= Own end, ?OWN),
    After ++
        [
            N
         || lists:member(chryso_metrics_sup, After), N <- [chryso_metrics_retrying, chryso_metrics]
        ] ++
        [
            V
         || lists:member(chryso_slot_tree_sup, After),
            K <- ?SLOTS,
            V <- [{tree, K}, {life, K}, {slot, K}]
        ].

%% The slots a kill readies at a newer generation: those whose lifecycle
%% it renews.
newer(Victim) ->
    Renewed = renewed(Victim),
    [K || K <- ?SLOTS, lists:member({life, K}, Renewed)].

watched() ->
    ?OWN ++
        [chryso_metrics_retrying, chryso_metrics] ++
        [V || K <- ?SLOTS, V <- [{tree, K}, {life, K}, {slot, K}]].

%% --- the run ----------------------------------------------------------------------

%% The time the kills took, and every kill after which the pool differs
%% from what its law allows, in order.
run(Victims) ->
    try
        ok = setup(),
        T0 = now_ms(),
        Wrong = [W || {I, V} <- lists:enumerate(Victims), W <- crash(I, V)],
        {now_ms() - T0, Wrong}
    after
        cleanup()
    end.

crash(I, Victim) ->
    Before = seen(),
    case maps:get(struck(Victim), Before) of
        Old when is_pid(Old) ->
            Heard = hear(Victim, Before),
            kill(Old),
            Settled = until(fun() -> settled(Victim, Before, seen()) end),
            _ = absorbed(),
            Told = told(Heard),
            case {Settled, judge(Victim, Before, seen()) ++ Told} of
                {ok, []} -> [];
                {S, Diff} -> [{I, Victim, S, Diff}]
            end;
        Missing ->
            [{I, Victim, missing, Missing}]
    end.

%% Q5: trace the tells that reach the lifecycles a kill of `Victim` keeps,
%% and nothing else they receive.
hear(Victim, Before) ->
    Renewed = renewed(Victim),
    _ = erlang:trace_pattern('receive', [{['_', '_', ?TELL], [], []}], []),
    [
        {K, P}
     || K <- ?SLOTS,
        not lists:member({life, K}, Renewed),
        P <- [maps:get({life, K}, Before)],
        is_pid(P),
        erlang:trace(P, true, ['receive']) =:= 1
    ].

%% Every tell a heard lifecycle got, once its trace is delivered; tracing is
%% off and the pattern back to every message when this returns.
told(Heard) ->
    Told = [
        {told, K, Tell}
     || {K, P} <- Heard,
        Tell <- begin
            _ = is_process_alive(P) andalso erlang:trace(P, false, ['receive']),
            Ref = erlang:trace_delivered(P),
            receive
                {trace_delivered, P, Ref} -> ok
            after 1000 -> ok
            end,
            tells(P)
        end
    ],
    _ = erlang:trace_pattern('receive', true, []),
    Told.

tells(P) ->
    receive
        {trace, P, 'receive', {'$gen_cast', {event, Tell}}} -> [Tell | tells(P)]
    after 0 -> []
    end.

%% The kills' span, whether the pool is `up` or `{down, Why}`, and what a
%% pool that went down left registered.
spent(Victims) ->
    try
        ok = setup(),
        Ref = monitor(process, whereis(chryso_pool_sup)),
        T0 = now_ms(),
        {Last, Struck} = lists:foldl(
            fun
                (V, {_, up}) -> strike(V, Ref);
                (_, Ended) -> Ended
            end,
            {T0, up},
            Victims
        ),
        Outcome =
            case Struck of
                up -> down(Ref, 300);
                Ended -> Ended
            end,
        Left =
            case Outcome of
                {down, _} ->
                    _ = until(fun() -> registered_under() =:= [] end),
                    registered_under();
                _ ->
                    []
            end,
        {Last - T0, Outcome, Left}
    after
        cleanup()
    end.

%% One kill, then the pool down or every one of its children running again.
strike(Victim, Ref) ->
    Before = seen(),
    case maps:get(Victim, Before) of
        Old when is_pid(Old) ->
            kill(Old),
            At = now_ms(),
            {At, restarted(Victim, Before, Ref, 600)};
        Missing ->
            {now_ms(), {missing, Victim, Missing}}
    end.

restarted(_Victim, _Before, _Ref, 0) ->
    timeout;
restarted(Victim, Before, Ref, N) ->
    Now = seen(),
    Back =
        lists:all(fun(V) -> is_pid(maps:get(V, Now)) end, ?OWN) andalso
            lists:all(
                fun(V) -> maps:get(V, Now) =/= maps:get(V, Before) end,
                [V || V <- renewed(Victim), lists:member(V, ?OWN)]
            ),
    case {down(Ref, 10), Back} of
        {{down, Why}, _} -> {down, Why};
        {up, true} -> up;
        {up, false} -> restarted(Victim, Before, Ref, N - 1)
    end.

down(Ref, Ms) ->
    receive
        {'DOWN', Ref, process, _, Why} -> {down, Why}
    after Ms -> up
    end.

registered_under() ->
    [V || V <- watched(), is_pid(pid(V))].

%% One kill of a supervisor whose children cannot end: they are suspended,
%% so they hold their names until someone kills them.
orphaned(Victim) ->
    try
        ok = setup(),
        ok = sup_reports:watch(),
        Held = [pid(V) || V <- holds(Victim)],
        try
            _ = [true = erlang:suspend_process(P) || P <- Held],
            _ = sup_reports:taken(chryso_pool_sup),
            Wrong = crash(1, Victim),
            Cost = sup_reports:taken(chryso_pool_sup),
            Wrong ++
                [{cost, Cost} || Cost =/= [child_terminated]] ++
                [{left, P} || P <- Held, is_process_alive(P)] ++
                [{charged, K} || K <- charged()]
        after
            _ = [kill(P) || P <- Held, is_process_alive(P)]
        end
    after
        _ = sup_reports:unwatch(),
        cleanup()
    end.

holds(chryso_metrics_sup) -> [chryso_metrics_retrying];
holds(chryso_slot_tree_sup) -> [{tree, K} || K <- ?SLOTS].

%% The process a victim's kill strikes.
struck({last_life, K}) -> {life, K};
struck(Victim) -> Victim.

%% The slots the keeper holds a crash for, or `unknown` when it is down.
charged() ->
    case whereis(chryso_slot_keeper) of
        undefined ->
            [unknown];
        Keeper ->
            Asked = gen_server:send_request(Keeper, read),
            case gen_server:receive_response(Asked, 5000) of
                {reply, #{windows := Windows}} -> [K || K := [_ | _] <- Windows];
                _ -> [unknown]
            end
    end.

%% Every echo whose answer its law forbids, in order.
serve(Cmds) ->
    try
        ok = setup(),
        served(Cmds)
    after
        cleanup()
    end.

served(Cmds) ->
    ok = until(fun routed/0),
    Self = self(),
    Callers = lists:foldl(
        fun
            ({_I, restart}, Acc) ->
                Old = pid(chryso_dispatch),
                kill(Old),
                ok = until(fun() ->
                    is_pid(pid(chryso_dispatch)) andalso pid(chryso_dispatch) =/= Old
                end),
                ok = until(fun routed/0),
                [{C, P, old} || {C, P, _} <- Acc];
            ({I, Wake}, Acc) ->
                Mode =
                    case Wake of
                        awake -> normal;
                        asleep -> quiet
                    end,
                [ok = chryso_fake_pool:wake_mode(K, Mode) || K <- [0, 1]],
                Payload = integer_to_binary(I),
                Request = #{workload => 1, payload => Payload},
                Fed = fed(),
                C = spawn(fun() ->
                    Self ! {answer, self(), chryso_dispatch:submit(0, Request, 10000)}
                end),
                _ = until(fun() -> fed() > Fed end),
                [{C, Payload, last} | Acc]
        end,
        [],
        lists:enumerate(Cmds)
    ),
    [ok = chryso_fake_pool:wake_mode(K, normal) || K <- [0, 1]],
    lists:foreach(
        fun(K) ->
            {Server, Hint} = chryso_pool_port:hint_request(K, gen(K)),
            _ = gen_server:call(Server, Hint)
        end,
        [0, 1]
    ),
    [
        {P, When, A}
     || {C, P, When} <- lists:reverse(Callers),
        A <- [
            receive
                {answer, C, Got} -> Got
            after 5000 -> no_answer
            end
        ],
        not allowed(When, P, A)
    ].

%% The dispatcher holds a route to every slot.
routed() ->
    lists:any(
        fun
            ({{routes, R}, _}) -> length(R) =:= length(?SLOTS);
            (_) -> false
        end,
        chryso_dispatch:decisions()
    ).

allowed(_When, P, {ok, P}) -> true;
allowed(old, _P, {error, down}) -> true;
allowed(_When, _P, _A) -> false.

%% Every watched process runs, what the kill renews is new, the admitter
%% answers, and every slot is ready, at a newer generation where its
%% lifecycle was renewed.
settled(Victim, Before, Now) ->
    lists:all(fun(V) -> is_pid(maps:get(V, Now)) end, watched()) andalso
        stale(Victim, Before, Now) =:= [] andalso
        lists:all(fun is_integer/1, maps:values(maps:get(incs, Now))) andalso
        is_map(maps:get(table, Now)) andalso
        generations(newer(Victim), Before, Now) =:= [] andalso
        lists:all(fun({_, P, _}) -> P =:= ready end, maps:get(slots, Now)).

judge(Victim, Before, After) ->
    Renewed = renewed(Victim),
    [
        {kept, V, maps:get(V, Before), maps:get(V, After)}
     || V <- watched(), not lists:member(V, Renewed), maps:get(V, Before) =/= maps:get(V, After)
    ] ++ stale(Victim, Before, After) ++ generations(newer(Victim), Before, After) ++
        incarnations(Renewed, Before, After) ++ tables(Before, After).

tables(#{table := Was}, #{table := Now}) ->
    [{table, Was, Now} || Was =/= Now].

%% A renewed lifecycle's rows outrank the ones it published before, and a
%% kept lifecycle's incarnation is the one it had.
incarnations(Renewed, #{incs := Was}, #{incs := Now}) ->
    [
        {incarnation, K, maps:get(K, Was), maps:get(K, Now)}
     || K <- ?SLOTS,
        not ranked(lists:member({life, K}, Renewed), maps:get(K, Was), maps:get(K, Now))
    ].

ranked(true, Was, Now) -> is_integer(Was) andalso is_integer(Now) andalso Now > Was;
ranked(false, Was, Now) -> Was =:= Now.

stale(Victim, Before, After) ->
    [
        {renewed, V, maps:get(V, After)}
     || V <- renewed(Victim),
        not is_pid(maps:get(V, After)) orelse maps:get(V, After) =:= maps:get(V, Before)
    ].

%% A slot in `Newer` is ready above the generation it had; any other is as
%% it was.
generations(Newer, #{slots := Was}, #{slots := Now}) ->
    Moved = [
        {K, P, G}
     || {{K, P0, G0}, {K, P, G}} <- lists:zip(Was, Now),
        not moved(lists:member(K, Newer), {P0, G0}, {P, G})
    ],
    [{slots, Newer, Was, Now} || Moved =/= []].

moved(true, {_, G0}, {P, G}) -> P =:= ready andalso is_integer(G) andalso G > G0;
moved(false, Was, Now) -> Was =:= Now.

%% One observation: every watched name resolved once, each slot's view and
%% the admitter's table.
seen() ->
    Fleet = fleet(),
    Rows = rows(),
    Pids = #{V => pid(V) || V <- watched()},
    Pids#{
        table => table(),
        incs =>
            #{
                K =>
                    case Rows of
                        #{K := #{inc := Inc}} -> Inc;
                        _ -> none
                    end
             || K <- ?SLOTS
            },
        slots => [
            case Fleet of
                #{K := #{phase := P, gen := G}} -> {K, P, G};
                _ -> {K, unknown, unknown}
            end
         || K <- ?SLOTS
        ]
    }.

pid({slot, K}) -> whereis(chryso_slots:name(K));
pid({life, K}) -> whereis(chryso_slots:life(K));
pid({tree, K}) -> whereis(chryso_slots:tree(K));
pid(Name) -> whereis(Name).

phase(K) ->
    case fleet() of
        #{K := #{phase := P}} -> P;
        _ -> unknown
    end.

gen(K) ->
    case fleet() of
        #{K := #{gen := G}} -> G;
        _ -> unknown
    end.

%% Each slot's published row; none while the status process is away.
rows() ->
    case chryso_slot_status:rows() of
        Rows when is_map(Rows) -> Rows;
        unknown -> #{}
    end.

%% Each slot's view; none while the status process is away.
fleet() ->
    case chryso_slots:fleet() of
        Views when is_map(Views) -> Views;
        unknown -> #{}
    end.

%% The admitter's table, or `unknown` while it is away.
table() ->
    case chryso_controller:ask(chryso_pool_fleet, model, 2000) of
        {reply, Model} -> chryso_pool_admit:table(Model);
        unknown -> unknown
    end.

setup() ->
    persistent_term:put({pool_root_bridge, child_base}, 6),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    {ok, _} = application:ensure_all_started(telemetry),
    {ok, Root} = chryso_root_port:start_link(pool_root_bridge),
    {ok, Pool} = chryso_pool_sup:start_link(config()),
    [unlink(P) || P <- [Root, Pool]],
    ok = until(fun chryso_fake_pool:held/0),
    [ok = chryso_fake_pool:stop_row(K) || K <- ?SLOTS],
    lists:foreach(
        fun({Ref, Class}) -> {assigned, _} = chryso_slots:assign(Ref, Class) end,
        [{7, 0}, {8, 0}, {9, 1}]
    ),
    ok = until(fun() -> lists:all(fun(K) -> phase(K) =:= ready end, ?SLOTS) end),
    ok = until(fun() -> lists:all(fun(V) -> is_pid(pid(V)) end, watched()) end),
    ok = until(fun() -> map_size(rows()) =:= length(?SLOTS) end).

%% The admitter has absorbed a read taken from here on, so what a crash
%% made it tell shows. `down` when it is not there to ask.
absorbed() ->
    case raises:outcome(fun() -> chryso_controller:scan(chryso_pool_fleet, 2000) end) of
        {returned, ok} -> ok;
        _ -> down
    end.

%% The submits the dispatcher has taken from its mailbox.
fed() ->
    #{core := #{offered := N}} = chryso_dispatch:stats(),
    N.

%% By name, so a setup that raised part way is cleaned up as well. The
%% dispatcher's handle and the admitter's table go too: the application's
%% `stop/1` never runs here.
cleanup() ->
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

now_ms() ->
    erlang:monotonic_time(millisecond).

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
