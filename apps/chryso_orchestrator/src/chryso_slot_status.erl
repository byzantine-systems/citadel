-module(chryso_slot_status).
-moduledoc """
Each slot's newest published row and view, in one process. A slot's
lifecycle (`chryso_slot_unit` on the engine) casts what it publishes here,
and every reader asks this process, never N lifecycles.

- **Newest wins**: rows of one slot order by incarnation then `n`, so a
  repeat or a late row changes nothing, in any arrival order.
- **One writer**: only the pid registered under the slot's name writes.
- **Its own row**: a writer's death removes the row it wrote, never a newer
  incarnation's. Each writer has its own monitor.
- **Absent**: a slot with no row is in none of `rows`, `views`, `routes`.
- **Routes**: exactly the rows whose phase is `ready`, with their generation.

A malformed cast, a stray message and an unknown call change nothing: this
process is ahead of every slot in the pool's restart order. Plain process
state. Laws in `prop_slot_status`.
""".
-behaviour(gen_server).

-export([start_link/1, publication/3, request/1, rows/0, views/0, routes/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export_type([names/0]).

-define(TIMEOUT, 5000).

-doc "The registered name of each slot's lifecycle: who may write its row.".
-type names() :: #{non_neg_integer() => atom()}.

-doc "A slot's newest row and view, its writer and the monitor on it.".
-type entry() :: #{
    pid := pid(), mon := reference(), row := chryso_slot_unit:row(), view := map()
}.
-doc "Who may write each slot, and what each wrote last.".
-type state() :: #{names := names(), slots := #{non_neg_integer() => entry()}}.

-doc "Start the process, registered under this module's name.".
-spec start_link(Names :: names()) -> gen_server:start_ret().
start_link(Names) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Names, []).

-doc "The cast that publishes the caller's `Row` and `View` for slot `K`: `{Server, Msg}`.".
-spec publication(K :: non_neg_integer(), Row :: chryso_slot_unit:row(), View :: map()) ->
    {atom(), term()}.
publication(K, Row, View) ->
    {?MODULE, {publish, self(), K, Row, View}}.

-doc "A read as a request to send: `{Server, Request}`.".
-spec request(Request :: rows | views | routes) -> {atom(), rows | views | routes}.
request(Request) when Request =:= rows; Request =:= views; Request =:= routes ->
    {?MODULE, Request}.

-doc "Every slot's row, or `unknown` when the process is down or silent.".
-spec rows() -> #{non_neg_integer() => chryso_slot_unit:row()} | unknown.
rows() ->
    ask(rows).

-doc "Every slot's view, or `unknown`.".
-spec views() -> #{non_neg_integer() => map()} | unknown.
views() ->
    ask(views).

-doc "The ready slots as `{Slot, Generation}`, lowest slot first, or `unknown`.".
-spec routes() -> [{non_neg_integer(), non_neg_integer()}] | unknown.
routes() ->
    ask(routes).

-spec ask(rows | views | routes) -> term().
ask(Request) ->
    case whereis(?MODULE) of
        undefined ->
            unknown;
        Pid ->
            case gen_server:receive_response(gen_server:send_request(Pid, Request), ?TIMEOUT) of
                {reply, Answer} -> Answer;
                timeout -> unknown;
                {error, {_Reason, _ServerRef}} -> unknown
            end
    end.

-doc false.
-spec init(names()) -> {ok, state()}.
init(Names) ->
    {ok, #{names => Names, slots => #{}}}.

-doc false.
-spec handle_call(term(), gen_server:from(), state()) -> {reply, term(), state()}.
handle_call(rows, _From, #{slots := Slots} = State) ->
    {reply, #{K => Row || K := #{row := Row} <- Slots}, State};
handle_call(views, _From, #{slots := Slots} = State) ->
    {reply, #{K => View || K := #{view := View} <- Slots}, State};
handle_call(routes, _From, #{slots := Slots} = State) ->
    Routes = [{K, G} || K := #{row := #{phase := ready, gen := G}} <- Slots],
    {reply, lists:sort(Routes), State};
handle_call(_Other, _From, State) ->
    {reply, {error, bad_request}, State}.

-doc false.
-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(
    {publish, Pid, K, #{slot := K, inc := Inc, n := N, phase := _, gen := _} = Row, View},
    #{names := Names, slots := Slots} = State
) when is_pid(Pid), is_integer(Inc), is_integer(N), is_map(View), is_map_key(K, Names) ->
    Held = maps:get(K, Slots, none),
    case whereis(maps:get(K, Names)) =:= Pid andalso newer({Inc, N}, Held) of
        true -> {noreply, State#{slots := Slots#{K => entry(Pid, Row, View, Held)}}};
        false -> {noreply, State}
    end;
handle_cast(_Other, State) ->
    {noreply, State}.

-doc false.
-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info({'DOWN', Mon, process, _Pid, _Reason}, #{slots := Slots} = State) ->
    %% A writer a newer incarnation replaced holds no entry: its monitor
    %% matches none.
    {noreply, State#{slots := #{K => E || K := #{mon := M} = E <- Slots, M =/= Mon}}};
handle_info(_Other, State) ->
    {noreply, State}.

-spec newer({integer(), integer()}, entry() | none) -> boolean().
newer(_At, none) -> true;
newer(At, #{row := #{inc := Inc, n := N}}) -> At > {Inc, N}.

%% A writer is monitored once, at its first row. A new writer gets its own
%% monitor, and the old one's `'DOWN'` then removes nothing.
-spec entry(pid(), chryso_slot_unit:row(), map(), entry() | none) -> entry().
entry(Pid, Row, View, #{pid := Pid} = Held) ->
    Held#{row := Row, view := View};
entry(Pid, Row, View, _Other) ->
    #{pid => Pid, mon => monitor(process, Pid), row => Row, view => View}.
