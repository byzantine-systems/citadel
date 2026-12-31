-module(prop_root_port).
-moduledoc """
`chryso_root_port`'s send accounting with several senders (S40).

- A1: a sender's count is the commands it handed the port, whatever others
  sent between. An expired command counts.
- A2: a dead sender has no count. Every schedule kills a sender the port
  was counting, by construction.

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
            {Sent, Held, _Dead} = run(Schedule),
            ?WHENFAIL(
                io:format("schedule ~p~nsent ~p~nheld ~p~n", [Schedule, Sent, Held]),
                aggregate([senders(Schedule)], Held =:= Sent)
            )
        end
    ).

prop_a_dead_sender_is_forgotten() ->
    ?FORALL(
        Schedule,
        killing(),
        begin
            {_Sent, _Held, Dead} = run(Schedule),
            ?WHENFAIL(
                io:format("schedule ~p~n{sender, held at death, held after} ~p~n", [Schedule, Dead]),
                lists:any(fun({_, Before, _}) -> Before > 0 end, Dead) andalso
                    lists:all(fun({_, _, After}) -> After =:= 0 end, Dead)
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

%% A sender is killed right after a command of its own, so the port holds
%% a count for it when it dies.
killing() ->
    ?LET(
        {Before, S, Kind, After},
        {schedule(), oneof(?SENDERS), oneof([restart, restart_late, slot_late]), schedule()},
        Before ++ [{S, Kind}, {kill, S}] ++ After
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

%% `{Sent, Held, Dead}`: what each live sender handed the port, what the port
%% holds for it, and for each killed sender its count at death and after.
%% The port, the fake Root and every sender end with the run, a raise included.
run(Schedule) ->
    ok = reset(),
    Anchor = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    try
        {ok, _} = chryso_fake_root:start(),
        {ok, Port} = chryso_root_port:start_link(chryso_fake_root),
        unlink(Port),
        Pids0 = #{S => sender(Anchor) || S <- ?SENDERS},
        Sent0 = #{S => 0 || S <- ?SENDERS},
        {Pids, Sent, Killed} = lists:foldl(
            fun(Step, Acc) -> step(Step, Anchor, Acc) end, {Pids0, Sent0, []}, Schedule
        ),
        Held = #{S => held(Pid) || S := Pid <- Pids},
        Dead = [{S, Before, forgotten(Pid, 200)} || {S, Pid, Before} <- Killed],
        {Sent, Held, Dead}
    after
        exit(Anchor, kill),
        reset()
    end.

%% A killed sender is replaced under the same name.
step({kill, S}, Anchor, {Pids, Sent, Killed}) ->
    Pid = maps:get(S, Pids),
    Before = held(Pid),
    stop(Pid),
    {Pids#{S := sender(Anchor)}, Sent#{S := 0}, [{S, Pid, Before} | Killed]};
step({S, Kind}, _Anchor, {Pids, Sent, Killed}) ->
    Pid = maps:get(S, Pids),
    Pid ! {send, self(), request(Kind)},
    receive
        {sent, Pid} -> ok
    after ?TIMEOUT -> error({sender_silent, S})
    end,
    {Pids, Sent#{S := maps:get(S, Sent) + 1}, Killed}.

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

%% A sender ends when it is stopped or when its run's anchor does.
sender(Anchor) ->
    spawn(fun() ->
        _ = erlang:monitor(process, Anchor),
        loop()
    end).

loop() ->
    receive
        {send, From, {Server, Request}} ->
            _ = gen_server:call(Server, Request, ?TIMEOUT),
            From ! {sent, self()},
            loop();
        stop ->
            ok;
        {'DOWN', _, process, _, _} ->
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

%% Stops the port and the fake Root, whichever are up.
reset() ->
    _ = [
        gen_server:stop(P)
     || Name <- [chryso_root_port, chryso_fake_root], P <- [whereis(Name)], is_pid(P)
    ],
    ok.
