-module(chryso_slot_keeper).
-moduledoc """
The one process that starts slot controllers and watches them. A start
makes sure the slot's tree runs under `chryso_slot_tree_sup`, then starts
the controller in it, so a tree that ended comes back by the same request.
It numbers each slot's incarnations, monitors every controller it started
or found, and keeps the crashes it saw, so the pool operator
(`chryso_pool_set`, through `chryso_operator_adapter`) learns children,
crashes and verdicts in one read, level-triggered: a crash is reported on
every read until it falls out of the slot's window.

It never stops a controller. Times leave the keeper as ages in milliseconds,
so the operator places them on its own clock.

| Request | Answer |
|---|---|
| `start_request(K)` | `{started, Incarnation}`, or `{start_failed, Why}` |
| `read_request()` | `#{children, crashes, windows, live, hung}` |

`children` lists `{Slot, Incarnation}` for every live controller, `crashes`
the newest crash per slot as `{Slot, Incarnation, AgeMs}`, `windows` every
kept crash age per slot, `live` each live slot's liveness verdict, or
`unknown` when its controller did not answer in time, and `hung` the running
generation of each slot whose verdict is `hung`.

A restarted keeper adopts the controllers the slot trees still run,
numbering them afresh. Crash history does not survive it.
""".
-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-export([start_link/1, start_request/1, read_request/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export_type([read/0]).

-define(NAME, ?MODULE).
-define(META, #{domain => [chryso, orchestrator, pool]}).
%% Crashes kept per slot: enough for any backoff budget the config allows.
-define(WINDOW, 16).
%% How long one controller may take to report its verdict.
-define(VERDICT_MS, 200).
%% How long a tree may take to start a controller.
-define(START_MS, 5000).

-doc "One read of the keeper.".
-type read() :: #{
    children := [{non_neg_integer(), pos_integer()}],
    crashes := [{non_neg_integer(), pos_integer(), non_neg_integer()}],
    windows := #{non_neg_integer() => [non_neg_integer()]},
    live := #{non_neg_integer() => chryso_heartbeat:verdict()},
    hung := #{non_neg_integer() => pos_integer()}
}.

-type state() :: #{
    children := #{non_neg_integer() => supervisor:child_spec()},
    incarnations := #{non_neg_integer() => non_neg_integer()},
    running := #{non_neg_integer() => {pid(), reference(), pos_integer()}},
    crashes := #{non_neg_integer() => [{pos_integer(), integer()}]}
}.

-doc "Start the keeper with each slot's controller, as the child its tree runs.".
-spec start_link(Children :: #{non_neg_integer() => supervisor:child_spec()}) ->
    gen_server:start_ret().
start_link(Children) ->
    gen_server:start_link({local, ?NAME}, ?MODULE, Children, []).

-doc "The server and request that start slot `K`'s controller.".
-spec start_request(K :: non_neg_integer()) -> {atom(), term()}.
start_request(K) ->
    {?NAME, {start, K}}.

-doc "The server and request for one read.".
-spec read_request() -> {atom(), term()}.
read_request() ->
    {?NAME, read}.

-doc false.
-spec init(#{non_neg_integer() => supervisor:child_spec()}) -> {ok, state()}.
init(Children) ->
    S0 = #{children => Children, incarnations => #{}, running => #{}, crashes => #{}},
    {ok, lists:foldl(fun adopt/2, S0, lists:sort(maps:keys(Children)))}.

%% A controller a slot tree already runs (the keeper restarted).
-spec adopt(non_neg_integer(), state()) -> state().
adopt(K, S) ->
    case whereis(chryso_slots:name(K)) of
        undefined -> S;
        Pid -> watch(K, Pid, S)
    end.

-spec watch(non_neg_integer(), pid(), state()) -> state().
watch(K, Pid, #{incarnations := Incs, running := Running} = S) ->
    Inc = maps:get(K, Incs, 0) + 1,
    Ref = monitor(process, Pid),
    S#{incarnations := Incs#{K => Inc}, running := Running#{K => {Pid, Ref, Inc}}}.

-doc false.
-spec handle_call(term(), gen_server:from(), state()) -> {reply, term(), state()}.
handle_call({start, K}, _From, #{children := Children, running := Running} = S) ->
    case {Children, Running} of
        {_, #{K := {_, _, Inc}}} ->
            {reply, {started, Inc}, S};
        {#{K := Child}, _} ->
            case start(K, Child) of
                {ok, Pid} ->
                    S1 = watch(K, Pid, S),
                    {reply, {started, element(3, maps:get(K, maps:get(running, S1)))}, S1};
                {error, Why} ->
                    ?LOG_WARNING(#{what => slot_start_failed, slot => K, reason => Why}, ?META),
                    {reply, {start_failed, refused}, S}
            end;
        {_, _} ->
            {reply, {start_failed, not_a_slot}, S}
    end;
handle_call(read, _From, S) ->
    {reply, read(S), S};
handle_call(_Other, _From, S) ->
    {reply, {error, unknown_call}, S}.

-doc false.
-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(_Msg, S) ->
    {noreply, S}.

-doc false.
-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info({'DOWN', Ref, process, _Pid, Reason}, #{running := Running, crashes := Crashes} = S) ->
    case [K || K := {_, R, _} <- Running, R =:= Ref] of
        [K] ->
            {_, _, Inc} = maps:get(K, Running),
            ?LOG_WARNING(#{what => slot_controller_down, slot => K, reason => Reason}, ?META),
            Kept = lists:sublist([{Inc, now_ms()} | maps:get(K, Crashes, [])], ?WINDOW),
            {noreply, S#{running := maps:remove(K, Running), crashes := Crashes#{K => Kept}}};
        [] ->
            {noreply, S}
    end;
handle_info(_Msg, S) ->
    {noreply, S}.

%% The slot's tree, started when it is not running, then the controller in
%% it. One already there is the one to watch.
-spec start(non_neg_integer(), supervisor:child_spec()) -> {ok, pid()} | {error, term()}.
start(K, Child) ->
    maybe
        {ok, Trees} ?= trees(),
        {ok, Tree} ?= start_child(Trees, [K]),
        start_child(Tree, Child)
    end.

-spec trees() -> {ok, pid()} | {error, down}.
trees() ->
    case whereis(chryso_slot_tree_sup) of
        undefined -> {error, down};
        Pid -> {ok, Pid}
    end.

%% `supervisor:start_child/2` as a request. A supervisor may end under the
%% call, and the call would then end the keeper with it, at the pool's cost.
-spec start_child(pid(), supervisor:child_spec() | [term()]) -> {ok, pid()} | {error, term()}.
start_child(Sup, Child) ->
    Asked = gen_server:send_request(Sup, {start_child, Child}),
    case gen_server:receive_response(Asked, ?START_MS) of
        {reply, {ok, Pid}} when is_pid(Pid) -> {ok, Pid};
        {reply, {error, {already_started, Pid}}} when is_pid(Pid) -> {ok, Pid};
        {reply, Other} -> {error, Other};
        timeout -> {error, timeout};
        {error, {Reason, _ServerRef}} -> {error, Reason}
    end.

-spec read(state()) -> read().
read(#{running := Running, crashes := Crashes}) ->
    Now = now_ms(),
    Verdicts = #{K => verdict(K) || K := _ <- Running},
    #{
        children => lists:sort([{K, Inc} || K := {_, _, Inc} <- Running]),
        crashes => lists:sort([{K, Inc, Now - At} || K := [{Inc, At} | _] <- Crashes]),
        windows => #{K => [Now - At || {_, At} <- List] || K := List <- Crashes},
        live => #{K => V || K := {V, _} <- Verdicts},
        hung => #{K => G || K := {_, G} <- Verdicts, is_integer(G)}
    }.

%% The controller never blocks, so a short call is enough. One that is busy
%% dying or restarting answers nothing, and reads as unknown.
-spec verdict(non_neg_integer()) -> {chryso_heartbeat:verdict(), none | pos_integer()}.
verdict(K) ->
    case chryso_controller:ask(chryso_slots:name(K), model, ?VERDICT_MS) of
        {reply, Model} -> {chryso_slot_live:verdict(Model), chryso_slot_live:hung(Model)};
        unknown -> {unknown, none}
    end.

-spec now_ms() -> integer().
now_ms() ->
    erlang:monotonic_time(millisecond).
