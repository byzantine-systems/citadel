-module(prop_orphans).
-moduledoc """
`chryso_orphans:reap/1` over named processes that ignore every exit but a
kill, some of them suspended, beside named processes it was not given.

- **O1**: when `reap(Names)` returns, no name in `Names` is registered, and
  every process under another name still runs.

| Planted defect | Caught by |
|---|---|
| `reap/1` returning without waiting for the process to end | prop_no_reaped_name_is_left |
| `reap/1` sending `shutdown`, which a supervisor traps | prop_no_reaped_name_is_left |
""".
-include_lib("proper/include/proper.hrl").

-export([prop_no_reaped_name_is_left/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(NAMES, [orphan_a, orphan_b, orphan_c, orphan_d]).

prop_no_reaped_name_is_left() ->
    ?FORALL(
        {Held, Reaped},
        {list({elements(?NAMES), elements([running, suspended])}), list(elements(?NAMES))},
        begin
            Holders = hold(Held),
            try
                ok = chryso_orphans:reap(Reaped),
                Left = [N || N <- Reaped, whereis(N) =/= undefined],
                Lost = [N || {N, P} <- Holders, not lists:member(N, Reaped), whereis(N) =/= P],
                ?WHENFAIL(
                    io:format("left ~0p~nlost ~0p~n", [Left, Lost]),
                    aggregate(
                        [length([N || {N, _} <- Holders, lists:member(N, Reaped)])],
                        Left =:= [] andalso Lost =:= []
                    )
                )
            after
                release(Holders)
            end
        end
    ).

%% One holder per name, the first state drawn for it. A holder traps exits
%% before it is registered, as a supervisor does.
hold(Held) ->
    [{N, holder(N, State)} || {N, State} <- lists:ukeysort(1, Held)].

holder(Name, State) ->
    Self = self(),
    Pid = spawn(fun() ->
        process_flag(trap_exit, true),
        true = register(Name, self()),
        Self ! {held, self()},
        idle()
    end),
    receive
        {held, Pid} -> ok
    end,
    _ = [erlang:suspend_process(Pid) || State =:= suspended],
    Pid.

idle() ->
    receive
        _ -> idle()
    end.

release(Holders) ->
    lists:foreach(
        fun({_, Pid}) ->
            Ref = monitor(process, Pid),
            exit(Pid, kill),
            receive
                {'DOWN', Ref, process, Pid, _} -> ok
            end
        end,
        Holders
    ).
