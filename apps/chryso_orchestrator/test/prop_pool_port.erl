-module(prop_pool_port).
-moduledoc """
`chryso_pool_port` against `chryso_fake_pool` as a `proper_statem`: commit,
start, publish, ack, wake mode, scan, read and a killed port, over three
slots. The model keeps only what the port promises, never the worker's
internals:

- P1 (credit): a slot's publishes answer consecutive sequences from 1, a
  `{full, Ack}` comes only at `head - Ack + 2 >= 15` for the ack it carries,
  and nothing else (no `lost`, no refusal) answers a publish to a committed
  slot.
- P3 (answers): every answer has its op's shape; a commit's ok is `ok`.
- P4 (window): a read gives each started slot the completions past its ack
  in sequence order, each the echo of the work request published at that
  position, with its payload.
- P2 (scan): after a scan, every committed and started slot's worker has
  caught up as far as completion credit allows: its completion head is
  `min(request head, ack + 15)`, whatever notifications were lost or
  coalesced before.
- P6 (committed): the port's committed set is the slots it committed since it
  last started; a killed port starts empty.
- P7 (reads): a read of a slot the layout does not have is refused here as
  `{refused, bad_request}`, costs no device read and leaves the port up,
  while a read of a real slot beside it is answered, alone or in one batch
  (the reads sent while the port is suspended, which costs one device read).
  It holds for both slot reads, `read_slot` and `slot`.
- P8 (one slot of the snapshot): `slot_request(K)` answers the snapshot's
  row for `K` with the snapshot's fence, from the same device read as a
  snapshot sent with it, whatever the slots hold (committed, started,
  stopped, an identity that no longer seals).

`prop_publish_and_start_commute` is the arrival-order law (B6.12): on a fresh
slot, publish then start gives the same completions, in the same order, as
start then publish, as long as a scan follows. It splits the publishes around
the start at every point, with scans before the start or not, under every
wake mode, and judges the window against the requests themselves.

| Planted defect | Caught by |
|---|---|
| a commit's ok answered `{refused, ok}` | prop_port_keeps_its_promises (P3) |
| `full` answered as `lost` | prop_port_keeps_its_promises (P1) |
| the scan skipping a committed slot | prop_port_keeps_its_promises (P2) |
| a commit ok not adding its slot | prop_port_keeps_its_promises (P6) |
| the committed set kept across a port restart | prop_port_keeps_its_promises (P6) |
| a slot dropped from the scan once a hint was answered | prop_publish_and_start_commute |
| a slot read never checked against the layout (the port crashes) | prop_a_read_outside_the_layout_is_refused (P7) |
| a refused read still read from the device | prop_a_read_outside_the_layout_is_refused (P7) |
| the refusals dropped from a batch that also holds a real read | prop_a_read_outside_the_layout_is_refused (P7) |
| a `slot` read never checked against the layout | prop_a_read_outside_the_layout_is_refused (P7) |
| a `slot` read left out of the batch | prop_a_slot_read_is_the_snapshots_row (P8, device reads) |
| a `slot` read answered with the next slot's row | prop_a_slot_read_is_the_snapshots_row (P8) |
| a `slot` read answered without the fence | prop_a_slot_read_is_the_snapshots_row (P8) |
| a `slot` read answered without the identity | prop_a_slot_read_is_the_snapshots_row (P8) |

`prop_every_answer_is_reached` is the reachability claim behind those laws.
""".
-include_lib("proper/include/proper.hrl").

-export([prop_port_keeps_its_promises/0, prop_every_answer_is_reached/0]).
-export([prop_publish_and_start_commute/0]).
-export([prop_a_read_outside_the_layout_is_refused/0]).
-export([prop_a_slot_read_is_the_snapshots_row/0]).
-export([initial_state/0, command/1, precondition/2, next_state/3, postcondition/3]).
-export([commit/1, start/1, publish/2, ack/1, wake_mode/2, scan/0, read/0, kill_port/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).
-define(SLOTS, [0, 1, 2]).
-define(GEN, 1).
-define(CAP, 15).
-define(RESERVE, 2).
-define(TIMEOUT, 2000).
%% Answer kinds seen, kept only while prop_every_answer_is_reached runs.
-define(REACH, prop_pool_port_reach).

%% --- properties -------------------------------------------------------------------

prop_port_keeps_its_promises() ->
    ?FORALL(
        Cmds,
        long_commands(),
        begin
            setup(),
            {History, State, Result} = proper_statem:run_commands(?MODULE, Cmds),
            teardown(),
            ?WHENFAIL(
                io:format("history ~p~nstate ~p~nresult ~p~n", [History, State, Result]),
                aggregate(proper_statem:command_names(Cmds), Result =:= ok)
            )
        end
    ).

%% Every answer the laws speak of occurs across a batch of runs. The batch is
%% picked at a fixed size: PropEr draws a property's first case at size 1,
%% where no resize holds and every command list is a few commands long. Each
%% pick takes its seed from the run, so the batch replays from the run's seed.
prop_every_answer_is_reached() ->
    Want = [commit_ok, publish_ok, publish_full, ack_ok, scan_stats, read_window],
    %% One batch is the claim, whatever -n the runner passes.
    proper:numtests(1, reached(Want)).

reached(Want) ->
    ?FORALL(
        Runs,
        ?LET(
            Seeds,
            vector(20, {range(0, 1 bsl 30), range(0, 1 bsl 30), range(0, 1 bsl 30)}),
            [element(2, proper_gen:pick(long_commands(), 20, Seed)) || Seed <- Seeds]
        ),
        begin
            Table = ets:new(?REACH, [named_table, public, bag]),
            lists:foreach(
                fun(Cmds) ->
                    setup(),
                    _ = proper_statem:run_commands(?MODULE, Cmds),
                    teardown()
                end,
                Runs
            ),
            Seen = lists:usort([K || {K} <- ets:tab2list(Table)]),
            true = ets:delete(Table),
            Missing = Want -- Seen,
            ?WHENFAIL(io:format("never reached: ~p (seen ~p)~n", [Missing, Seen]), Missing =:= [])
        end
    ).

%% Early of the Early + Late publishes go out before the start. The early ones
%% meet a slot with no worker, so only a later wake can serve them.
prop_publish_and_start_commute() ->
    ?FORALL(
        {{Early, Late}, Scans, Mode},
        {split(), range(0, 2), oneof([normal, quiet, coalesce])},
        begin
            setup(),
            N = Early + Late,
            ok = commit(0),
            ok = wake_mode(0, Mode),
            Before = [publish(0, Id) || Id <- lists:seq(1, Early)],
            _ = [scan() || _ <- lists:seq(1, Scans)],
            ok = start(0),
            After = [publish(0, Id) || Id <- lists:seq(Early + 1, N)],
            _ = scan(),
            #{0 := #{window := #{entries := Entries}}} = read(),
            teardown(),
            Got = [{Seq, Id, P} || {Seq, #{request_id := Id, payload := P}} <- Entries],
            Want = [{Id, Id, payload(Id)} || Id <- lists:seq(1, N)],
            ?WHENFAIL(
                io:format("published ~p~ngot ~p~nwant ~p~n", [Before ++ After, Got, Want]),
                aggregate(
                    [order(Early, Late), {mode, Mode}, {scanned_first, Scans > 0}],
                    Before ++ After =:= [{ok, Seq} || Seq <- lists:seq(1, N)] andalso
                        Got =:= Want
                )
            )
        end
    ).

%% At most the 13 requests the journal takes with no ack.
split() ->
    ?LET(N, range(1, ?CAP - ?RESERVE), ?LET(Early, range(0, N), {Early, N - Early})).

order(0, _) -> start_first;
order(_, 0) -> publish_first;
order(_, _) -> split.

%% Long enough to fill one slot's journal: a full answer needs 13 accepted
%% publishes to one slot, and plain command lists stop near a dozen commands
%% in all (the reach law caught this: no publish was ever ok or full).
long_commands() ->
    proper_statem:more_commands(12, proper_statem:commands(?MODULE)).

%% P7: one at a time each real read is its own batch and costs one pool
%% read. Sent together they are one batch, which costs one if any is real.
prop_a_read_outside_the_layout_is_refused() ->
    ?FORALL(
        {Mode, Reads},
        reads(),
        begin
            Port = counting_setup(),
            try
                Before = pool_counting_device:reads(),
                Answers = lists:zip(Reads, answers(Mode, Port, Reads)),
                Real = length([R || R <- Reads, real(R)]),
                Wrong = [{R, A} || {R, A} <- Answers, not answered(real(R), R, A)],
                collect(
                    {Mode, real, Real > 0, other, Real < length(Reads)},
                    conjunction([
                        {answers, equals([], Wrong)},
                        {device_reads,
                            equals(cost(Mode, Real), pool_counting_device:reads() - Before)},
                        {port_up, equals(Port, whereis(chryso_pool_port))}
                    ])
                )
            after
                counting_teardown()
            end
        end
    ).

%% A batch always holds a real read and another, in either order.
reads() ->
    oneof([
        {one_by_one, non_empty(list(slot_read()))},
        ?LET(
            {Front, Pair, Back},
            {
                list(slot_read()),
                oneof([[real_read(), other_read()], [other_read(), real_read()]]),
                list(slot_read())
            },
            {together, Front ++ Pair ++ Back}
        )
    ]).

answers(one_by_one, _Port, Reads) ->
    [ask(R) || R <- Reads];
answers(together, Port, Reads) ->
    ok = sys:suspend(Port),
    Ids = [gen_statem:send_request(Port, R) || R <- Reads],
    ok = sys:resume(Port),
    [answer(gen_statem:receive_response(Id, ?TIMEOUT)) || Id <- Ids].

cost(one_by_one, Real) -> Real;
cost(together, _Real) -> 1.

slot_read() ->
    frequency([{2, real_read()}, {4, other_read()}]).

real_read() ->
    ?LET({Tag, K}, {read_tag(), elements(?SLOTS)}, {Tag, K}).

other_read() ->
    ?LET(
        Tag,
        read_tag(),
        frequency([
            {3, ?LET(K, elements([-1, 3, 4, 16, 70000, 1 bsl 64]), {Tag, K})},
            {1, elements([{Tag, first}, {Tag, 0.0}, {Tag, 0, 0}, {Tag}])}
        ])
    ).

read_tag() ->
    elements([read_slot, slot]).

real({Tag, K}) when Tag =:= read_slot; Tag =:= slot ->
    lists:member(K, ?SLOTS) andalso is_integer(K);
real(_) ->
    false.

answered(true, {read_slot, _}, {reply, #{root := _, worker := _, want := _}}) -> true;
answered(true, {slot, _}, {reply, #{root := _, worker := _, identity := _, fence := _}}) -> true;
answered(false, _Read, {reply, {refused, bad_request}}) -> true;
answered(_, _, _) -> false.

%% P8: a snapshot and a `slot` read of every slot, in any order, sent while
%% the port is suspended, so they are one batch. The pool is first put in a
%% drawn state: some slots committed, some started, one stopped again, one
%% identity corrupted.
prop_a_slot_read_is_the_snapshots_row() ->
    ?FORALL(
        {Staged, Order},
        {staging(), shuffled([snapshot | [{slot, K} || K <- ?SLOTS]])},
        begin
            Port = counting_setup(),
            try
                ok = stage(Staged),
                Before = pool_counting_device:reads(),
                Answers = lists:zip(Order, answers(together, Port, Order)),
                {snapshot, {reply, #{slots := Rows, fence := Fence}}} =
                    lists:keyfind(snapshot, 1, Answers),
                Want = [
                    {{slot, K}, {reply, (maps:remove(slot, Row))#{fence => Fence}}}
                 || #{slot := K} = Row <- Rows
                ],
                Got = lists:sort([A || {{slot, _}, _} = A <- Answers]),
                Identities = length([K || #{slot := K, identity := #{}} <- Rows]),
                collect(
                    {identities, Identities, fenced, Fence =/= none},
                    conjunction([
                        {rows, equals(lists:sort(Want), Got)},
                        {every_slot, equals(length(?SLOTS), length(Got))},
                        {device_reads, equals(1, pool_counting_device:reads() - Before)}
                    ])
                )
            after
                counting_teardown()
            end
        end
    ).

staging() ->
    Slot = oneof([none | ?SLOTS]),
    {list(elements(?SLOTS)), list(elements(?SLOTS)), Slot, Slot}.

%% Each drawn slot stopped and committed through the port, then started,
%% then one row stopped again and one identity corrupted: identities, live
%% rows and a stopped row beside slots never touched.
stage({Committed, Started, Stopped, Corrupt}) ->
    Done = [
        K
     || K <- lists:usort(Committed), chryso_fake_pool:stop_row(K) =:= ok, commit(K) =:= ok
    ],
    _ = [start(K) || K <- lists:usort(Started), lists:member(K, Done)],
    _ = [chryso_fake_pool:stop_row(K) || K <- [Stopped], K =/= none],
    %% Only a committed slot has an identity to corrupt.
    _ = [chryso_fake_pool:corrupt_identity(K) || K <- [Corrupt], lists:member(K, Done)],
    ok.

shuffled(List) ->
    ?LET(Keys, vector(length(List), integer()), [X || {_, X} <- lists:sort(lists:zip(Keys, List))]).

%% A request that answers `down` when the port is gone or dies with it.
ask(Request) ->
    case whereis(chryso_pool_port) of
        undefined ->
            down;
        Pid ->
            answer(gen_statem:receive_response(gen_statem:send_request(Pid, Request), ?TIMEOUT))
    end.

answer({reply, Answer}) -> {reply, Answer};
answer(timeout) -> down;
answer({error, {_Reason, _Ref}}) -> down.

counting_setup() ->
    counting_teardown(),
    ok = pool_counting_device:setup(),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    {ok, Port} = chryso_pool_port:start_link(pool_counting_device, ?LAYOUT, #{scan_ms => 0}),
    unlink(Port),
    ok = until_open(),
    Port.

counting_teardown() ->
    teardown(),
    case ets:whereis(pool_counting_device) of
        undefined -> ok;
        _ -> pool_counting_device:teardown()
    end.

kind(commit, ok) -> commit_ok;
kind(publish, {ok, _}) -> publish_ok;
kind(publish, {full, _}) -> publish_full;
kind(ack, {ok, _}) -> ack_ok;
kind(scan, #{committed := _}) -> scan_stats;
kind(read, #{entries := [_ | _]}) -> read_window;
kind(_, _) -> other.

%% --- the system under test --------------------------------------------------------

setup() ->
    teardown(),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    [ok = chryso_fake_pool:stop_row(K) || K <- ?SLOTS],
    start_port().

start_port() ->
    {ok, Pid} = chryso_pool_port:start_link(chryso_fake_pool, ?LAYOUT, #{scan_ms => 0}),
    unlink(Pid),
    ok = until_open().

teardown() ->
    case whereis(chryso_pool_port) of
        undefined -> ok;
        Pid -> stop(Pid)
    end,
    ok = chryso_fake_pool:stop().

stop(Pid) ->
    Ref = monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    end.

until_open() -> until_open(200).
until_open(0) ->
    timeout;
until_open(N) ->
    case chryso_fake_pool:held() of
        true ->
            ok;
        false ->
            timer:sleep(5),
            until_open(N - 1)
    end.

call({Server, Req}) -> gen_server:call(Server, Req, ?TIMEOUT).

%% Records the answer's kind for the reach law, when it runs.
noted(Call, Answer) ->
    case ets:whereis(?REACH) of
        undefined -> ok;
        _ -> true = ets:insert(?REACH, {kind(Call, Answer)})
    end,
    Answer.

commit(K) -> noted(commit, call(chryso_pool_port:commit_request(K, ?GEN, K))).

start(K) -> chryso_fake_pool:start(K, ?GEN).

publish(K, Id) ->
    noted(
        publish,
        call(
            chryso_pool_port:publish_request(K, ?GEN, #{
                id => Id, workload => 1, deadline => 0, kind => work, payload => payload(Id)
            })
        )
    ).

%% Acks up to the head only when the window shows completions past the ack.
ack(K) ->
    case maps:get(K, call(chryso_pool_port:completions_request())) of
        #{window := #{head := Head, entries := [_ | _]}} ->
            Answer = call(chryso_pool_port:ack_request(K, ?GEN, Head)),
            _ = noted(ack, Answer),
            {acked_to, Head, Answer};
        _ ->
            nothing_to_ack
    end.

wake_mode(K, Mode) -> chryso_fake_pool:wake_mode(K, Mode).

scan() -> noted(scan, call(chryso_pool_port:scan_request())).

read() ->
    Read = call(chryso_pool_port:completions_request()),
    _ = [noted(read, W) || #{window := W} <- maps:values(Read)],
    Read.

kill_port() ->
    Pid = whereis(chryso_pool_port),
    stop(Pid),
    start_port().

payload(Id) -> <<Id:32>>.

%% --- the model ----------------------------------------------------------------------

%% Per slot: committed, started, the ids published in order (the request
%% head is their count), and the completion ack. `committed` is the port's
%% set since it last started.
initial_state() ->
    #{
        slots => maps:from_list([
            {K, #{committed => false, started => false, ids => [], ack => 0}}
         || K <- ?SLOTS
        ]),
        port_committed => [],
        next_id => 1
    }.

command(#{next_id := Id}) ->
    frequency([
        {2, {call, ?MODULE, commit, [slot()]}},
        {3, {call, ?MODULE, start, [slot()]}},
        {8, {call, ?MODULE, publish, [slot(), Id]}},
        {3, {call, ?MODULE, ack, [slot()]}},
        {2, {call, ?MODULE, wake_mode, [slot(), oneof([normal, quiet, coalesce])]}},
        {3, {call, ?MODULE, scan, []}},
        {3, {call, ?MODULE, read, []}},
        {1, {call, ?MODULE, kill_port, []}}
    ]).

%% Weighted toward slot 0, so one slot's journal fills (13 publishes before
%% `full`) while the others still interleave.
slot() -> frequency([{6, 0}, {1, 1}, {1, 2}]).

precondition(#{slots := Slots}, {call, _, commit, [K]}) ->
    not maps:get(committed, maps:get(K, Slots));
precondition(#{slots := Slots}, {call, _, start, [K]}) ->
    #{committed := C, started := S} = maps:get(K, Slots),
    C andalso not S;
precondition(#{slots := Slots}, {call, _, Op, [K | _]}) when Op =:= publish; Op =:= ack ->
    maps:get(committed, maps:get(K, Slots));
precondition(_S, _Call) ->
    true.

next_state(#{slots := Slots, port_committed := PC} = S, _V, {call, _, commit, [K]}) ->
    S#{
        slots := Slots#{K := (maps:get(K, Slots))#{committed := true}},
        port_committed := lists:usort([K | PC])
    };
next_state(#{slots := Slots} = S, _V, {call, _, start, [K]}) ->
    S#{slots := Slots#{K := (maps:get(K, Slots))#{started := true}}};
%% The id comes from the command, not next_id: shrinking keeps a command's
%% own arguments while dropping the ones before it.
next_state(#{slots := Slots, next_id := Next} = S, V, {call, _, publish, [K, Id]}) ->
    #{ids := Ids} = Slot = maps:get(K, Slots),
    %% A symbolic answer cannot be inspected here, so the model asks the
    %% answer shape itself: the id is recorded as published only on ok.
    S#{
        slots := Slots#{K := Slot#{ids := {published_if_ok, V, Ids, Id}}},
        next_id := max(Next, Id + 1)
    };
next_state(#{slots := Slots} = S, V, {call, _, ack, [K]}) ->
    Slot = maps:get(K, Slots),
    S#{slots := Slots#{K := Slot#{ack := {acked_if_ok, V, maps:get(ack, Slot)}}}};
next_state(S, _V, {call, _, kill_port, []}) ->
    S#{port_committed := []};
next_state(S, _V, _Call) ->
    S.

%% The model's symbolic fields, resolved now that answers are concrete.
ids({published_if_ok, {ok, _}, Ids, Id}) -> ids(Ids) ++ [Id];
ids({published_if_ok, _, Ids, _Id}) -> ids(Ids);
ids(Ids) when is_list(Ids) -> Ids.

ack_of({acked_if_ok, {acked_to, Head, {ok, Head}}, _Old}) -> Head;
ack_of({acked_if_ok, _, Old}) -> ack_of(Old);
ack_of(Ack) when is_integer(Ack) -> Ack.

postcondition(_S, {call, _, commit, [_K]}, Answer) ->
    %% P3: a commit on a stopped row at a newer generation is ok.
    Answer =:= ok;
postcondition(#{slots := Slots}, {call, _, publish, [K, _Id]}, Answer) ->
    Head = length(ids(maps:get(ids, maps:get(K, Slots)))),
    %% P1: consecutive sequences, and full only at the credit bound for the
    %% ack it carries. An ok carries no ack, so its side of the bound is the
    %% device's (suite_pool_device) and the smoke's.
    case Answer of
        {ok, Seq} -> Seq =:= Head + 1;
        {full, Ack} -> Head - Ack + ?RESERVE >= ?CAP;
        _ -> false
    end;
postcondition(_S, {call, _, ack, [_K]}, Answer) ->
    case Answer of
        nothing_to_ack -> true;
        {acked_to, Head, {ok, Head}} -> true;
        _ -> false
    end;
postcondition(S, {call, _, scan, []}, Answer) ->
    is_map(Answer) andalso committed_matches(S, Answer) andalso caught_up(S);
postcondition(S, {call, _, read, []}, Answer) ->
    windows_match(S, Answer);
postcondition(S, {call, _, kill_port, []}, _Answer) ->
    #{committed := C} = call(chryso_pool_port:stats_request()),
    S1 = next_state(S, ok, {call, ?MODULE, kill_port, []}),
    maps:keys(C) =:= maps:get(port_committed, S1);
postcondition(_S, _Call, _Answer) ->
    true.

%% P6: the port's committed set is the model's.
committed_matches(#{port_committed := PC}, #{committed := C}) ->
    lists:sort(maps:keys(C)) =:= PC.

%% P2: after the scan every committed, started slot has caught up as far
%% as credit allows.
caught_up(#{slots := Slots, port_committed := PC}) ->
    Read = call(chryso_pool_port:completions_request()),
    lists:all(
        fun(K) ->
            #{started := Started, ids := IdsT, ack := AckT} = maps:get(K, Slots),
            Head = length(ids(IdsT)),
            Ack = ack_of(AckT),
            case {Started, lists:member(K, PC), maps:get(K, Read)} of
                {true, true, #{window := #{head := CHead}}} -> CHead =:= min(Head, Ack + ?CAP);
                {true, true, _} -> Head =:= 0;
                _ -> true
            end
        end,
        ?SLOTS
    ).

%% P4: each started slot's window lists the completions past its ack, in
%% order, each the echo of the request published at that position.
windows_match(#{slots := Slots}, Read) ->
    lists:all(
        fun(K) ->
            #{started := Started, ids := IdsT, ack := AckT} = maps:get(K, Slots),
            Ids = ids(IdsT),
            Ack = ack_of(AckT),
            case {Started, maps:get(window, maps:get(K, Read))} of
                {true, #{head := CHead, entries := Entries}} ->
                    Want = [
                        {Seq, lists:nth(Seq, Ids)}
                     || Seq <- lists:seq(Ack + 1, CHead), Seq =< length(Ids)
                    ],
                    Got = [
                        {Seq, Id}
                     || {Seq, #{request_id := Id, payload := P}} <- Entries, P =:= payload(Id)
                    ],
                    Got =:= Want andalso length(Entries) =:= length(Want);
                {true, dormant} ->
                    true;
                {false, _} ->
                    true;
                _ ->
                    false
            end
        end,
        ?SLOTS
    ).
