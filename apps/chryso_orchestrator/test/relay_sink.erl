-module(relay_sink).
-moduledoc """
The server `prop_controller_effects`'s engine reads, commands and notifies:
it keeps every `{told, Id, Kept}` cast in arrival order and counts the
commands each caller sent.
""".
-behaviour(gen_server).

-export([start/0, stop/0, told/0]).
-export([init/1, handle_call/3, handle_cast/2]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

start() ->
    gen_server:start({local, ?MODULE}, ?MODULE, [], []).

stop() ->
    case whereis(?MODULE) of
        undefined ->
            ok;
        Pid ->
            Ref = monitor(process, Pid),
            exit(Pid, kill),
            receive
                {'DOWN', Ref, process, Pid, _} -> ok
            end
    end.

%% Every notify received so far, oldest first. A call, so it is served
%% after every cast that reached the mailbox before it.
told() -> gen_server:call(?MODULE, told).

init([]) ->
    {ok, #{told => [], sent => #{}}}.

handle_call(read, _From, S) ->
    {reply, ok, S};
handle_call(told, _From, #{told := Told} = S) ->
    {reply, lists:reverse(Told), S};
handle_call({do, _Ref}, {Pid, _}, #{sent := Sent} = S) ->
    {reply, done, S#{sent := Sent#{Pid => maps:get(Pid, Sent, 0) + 1}}};
handle_call({sent, Pid}, _From, #{sent := Sent} = S) ->
    {reply, maps:get(Pid, Sent, 0), S}.

handle_cast({told, Id, Kept}, #{told := Told} = S) ->
    {noreply, S#{told := [{Id, Kept} | Told]}};
handle_cast(_Other, S) ->
    {noreply, S}.
