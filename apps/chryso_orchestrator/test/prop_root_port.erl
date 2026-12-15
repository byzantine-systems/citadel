-module(prop_root_port).
-moduledoc """
`chryso_root_port`'s send accounting with several senders (S40).

- A1: a sender's count is the commands it handed the port, whatever others
  sent between. An expired command counts.
- A2: a dead sender has no count.

| Planted defect | Caught by |
|---|---|
| one count, for the newest sender only | prop_each_sender_is_counted |
| a dead sender's count kept | prop_a_dead_sender_is_forgotten |

`prop_senders_interleave` is the reach claim for A1.
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_each_sender_is_counted/0, prop_a_dead_sender_is_forgotten/0, prop_senders_interleave/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(SENDERS, [a, b, c]).
-define(TIMEOUT, 2000).
-define(FENCE, #{root_generation => 0, seq => 0, lifetime => 0}).

%% --- properties -------------------------------------------------------------------

prop_each_sender_is_counted() ->
    ?FORALL(
        Schedule,
        schedule(),
        begin
            {Pids, Sent} = perform(Schedule),
            Held = #{S => held(Pid) || S := Pid <- Pids},
            teardown(Pids),
            Alive = maps:with(maps:keys(Pids), Sent),
            ?WHENFAIL(
                io:format("schedule ~p~nsent ~p~nheld ~p~n", [Schedule, Alive, Held]),
                aggregate([senders(Schedule)], Held =:= Alive)
            )
        end
    ).

prop_a_dead_sender_is_forgotten() ->
    ?FORALL(
        Schedule,
        ?SUCHTHAT(S, schedule(), [K || {kill, K} <- S] =/= []),
        begin
            {Pids, _Sent} = perform(Schedule, #{keep => true}),
            Dead = [Pid || {kill, K} <- Schedule, #{K := {dead, Pid}} <- [Pids]],
            Counts = [forgotten(Pid, 200) || Pid <- Dead],
            teardown(Pids),
            ?WHENFAIL(
                io:format("schedule ~p~ncounts of the dead ~p~n", [Schedule, Counts]),
                lists:all(fun(N) -> N =:= 0 end, Counts)
            )
        end
    ).

%% Drawn at a fixed size, since PropEr's first case is size 1.
prop_senders_interleave() ->
    ?FORALL(
        Schedules,
        vector(40, resize(12, schedule())),
        lists:any(fun interleaved/1, Schedules)
    ).

%% --- generators -------------------------------------------------------------------

schedule() ->
    list(
        frequency([
            {8, {oneof(?SENDERS), oneof([restart, restart_late, slot_late])}},
            {1, {kill, oneof(?SENDERS)}}
        ])
    ).

senders(Schedule) ->
    length(lists:usort([S || {S, Kind} <- Schedule, S =/= kill, is_atom(Kind)])).

%% Some sender's command sits between two of another's.
interleaved(Schedule) ->
    Who = [S || {S, _} <- Schedule, S =/= kill],
    lists:any(
        fun(S) ->
            case lists:dropwhile(fun(X) -> X =/= S end, Who) of
                [S | Rest] ->
                    case lists:dropwhile(fun(X) -> X =:= S end, Rest) of
                        [] -> false;
                        Other -> lists:member(S, Other)
                    end;
                [] ->
                    false
            end
        end,
        ?SENDERS
    ).

%% --- the run ------------------------------------------------------------------------

perform(Schedule) ->
    perform(Schedule, #{keep => false}).

%% A killed sender is replaced under the same name. With `keep` its dead
%% pid is returned as `{dead, Pid}`.
perform(Schedule, #{keep := Keep}) ->
    {ok, _} = chryso_fake_root:start(),
    {ok, Port} = chryso_root_port:start_link(chryso_fake_root),
    unlink(Port),
    Pids0 = #{S => sender() || S <- ?SENDERS},
    Sent0 = #{S => 0 || S <- ?SENDERS},
    {Pids, Sent, Dead} = lists:foldl(fun step/2, {Pids0, Sent0, #{}}, Schedule),
    case Keep of
        true -> {maps:merge(Pids, #{K => {dead, P} || K := P <- Dead}), Sent};
        false -> {Pids, Sent}
    end.

step({kill, S}, {Pids, Sent, Dead}) ->
    Pid = maps:get(S, Pids),
    stop(Pid),
    {Pids#{S := sender()}, Sent#{S := 0}, Dead#{S => Pid}};
step({S, Kind}, {Pids, Sent, Dead}) ->
    Pid = maps:get(S, Pids),
    Pid ! {send, self(), request(Kind)},
    receive
        {sent, Pid} -> ok
    after ?TIMEOUT -> error({sender_silent, S})
    end,
    {Pids, Sent#{S := maps:get(S, Sent) + 1}, Dead}.

%% One command each. The late ones never reach the device.
request(restart) ->
    chryso_root_port:command_request(1, 0, ?FENCE, erlang:monotonic_time(millisecond) + 60000);
request(restart_late) ->
    chryso_root_port:command_request(1, 0, ?FENCE, erlang:monotonic_time(millisecond) - 1);
request(slot_late) ->
    chryso_root_port:slot_command_request(
        make_ref(),
        start,
        6,
        maps:without([lifetime], ?FENCE),
        1,
        erlang:monotonic_time(millisecond) - 1
    ).

sender() ->
    spawn(fun loop/0).

loop() ->
    receive
        {send, From, {Server, Request}} ->
            _ = gen_server:call(Server, Request, ?TIMEOUT),
            From ! {sent, self()},
            loop();
        stop ->
            ok
    end.

stop(Pid) ->
    Mon = erlang:monitor(process, Pid),
    Pid ! stop,
    receive
        {'DOWN', Mon, process, Pid, _} -> ok
    after ?TIMEOUT -> error(sender_alive)
    end.

held(Pid) ->
    {Server, Request} = chryso_root_port:received_request(Pid),
    gen_server:call(Server, Request, ?TIMEOUT).

%% The port's own monitor may fire after ours, so ask a bounded number of times.
forgotten(Pid, Tries) ->
    case held(Pid) of
        N when N > 0, Tries > 0 ->
            erlang:yield(),
            forgotten(Pid, Tries - 1);
        N ->
            N
    end.

teardown(Pids) ->
    _ = [stop(Pid) || _ := Pid <- Pids, is_pid(Pid)],
    ok = gen_server:stop(chryso_root_port),
    ok = chryso_fake_root:stop().
