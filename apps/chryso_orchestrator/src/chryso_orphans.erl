-module(chryso_orphans).
-moduledoc """
What a killed supervisor leaves behind. Its children end only once its exit
signal reaches them, so the supervisor restarted in its place can find their
names still held: a named child then fails to start, and every retry is
charged to the parent (S47).

A supervisor whose children are named calls `reap/1` first in `init/1`. Its
own name is registered by then, so whoever holds a child's name belongs to
an incarnation that is gone.

- **O1**: when `reap(Names)` returns, no name in `Names` is registered.
""".

-export([reap/1]).

-doc "Kill whoever holds each name and wait for it to end. A supervisor goes before its children.".
-spec reap(Names :: [atom()]) -> ok.
reap(Names) ->
    lists:foreach(fun reap_one/1, Names).

-spec reap_one(atom()) -> ok.
reap_one(Name) ->
    case whereis(Name) of
        undefined ->
            ok;
        Pid ->
            Ref = monitor(process, Pid),
            exit(Pid, kill),
            receive
                {'DOWN', Ref, process, Pid, _} -> ok
            end
    end.
