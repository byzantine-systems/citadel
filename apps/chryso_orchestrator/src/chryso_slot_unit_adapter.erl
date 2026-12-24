-module(chryso_slot_unit_adapter).
-moduledoc """
The `chryso_controller_adapter` of one slot's lifecycle (`chryso_slot_unit`).
It reads its slot's row of the pool snapshot (`chryso_pool_port`), casts
each row and view to `chryso_slot_status`, commits through the pool port,
sends START, STOP and RECLAIM through `chryso_root_port` under the read's
fence, and asks `chryso_dispatch` to drain, abandon or settle.

Root's results are classed as the fleet's were: `ok` and `already_done`
acted, `stale` and `rate_limited` retry, anything else refused. An answer
that is no outcome feeds nothing, so the deadline settles it. A lost or
refused read feeds nothing either: a slot is never judged from an unread
pool.

Kept across a restart: nothing. A restarted unit reads, publishes, and is
told again by the admitter from its first row.

Params: `#{slot := K, class := Class, child_base := Base}`.
""".
-behaviour(chryso_controller_adapter).

-export([read/1, observation/4, perform/3, outcome/4, deadline/3, sent/2, remember/3, recall/1]).
-export_type([params/0]).

-doc "The slot, its class and Root's first pool child id.".
-type params() :: #{
    slot := non_neg_integer(), class := non_neg_integer(), child_base := non_neg_integer()
}.

-doc false.
-spec read(params()) -> {atom(), term()}.
read(#{slot := K}) ->
    chryso_pool_port:slot_request(K).

-doc false.
-spec observation({reply, term()} | lost, pos_integer(), non_neg_integer(), params()) -> [term()].
observation({reply, #{root := _, worker := _, fence := _} = Read}, N, _Now, _Params) ->
    [{observed, Read#{read => N}}];
observation(_LostOrRefused, _N, _Now, _Params) ->
    [].

-doc false.
-spec perform(term(), #{term() => integer()}, params()) ->
    {request, term(), {atom(), term()}} | {notify, atom(), term()}.
perform({publish, K, Row, View}, _Deadlines, #{slot := K}) ->
    {Server, Msg} = chryso_slot_status:publication(K, Row, View),
    {notify, Server, Msg};
perform({commit, K, Ref, G, Workload}, _Deadlines, #{slot := K}) ->
    {request, Ref, chryso_pool_port:commit_request(K, G, Workload)};
perform({Kind, K, Ref, G}, _Deadlines, #{slot := K}) when
    Kind =:= drain; Kind =:= abandon; Kind =:= settle
->
    %% The dispatcher holds the slot's journal.
    {request, Ref, {chryso_dispatch, {Kind, K, G}}};
perform({Op, K, Ref, G, Fence}, Deadlines, #{slot := K, child_base := Base}) when
    Op =:= start; Op =:= stop; Op =:= reclaim
->
    At = maps:get(Ref, Deadlines, erlang:monotonic_time(millisecond) + 1000),
    {request, Ref, chryso_root_port:slot_command_request(Ref, Op, Base + K, Fence, G, At)}.

-doc false.
-spec outcome(term(), term(), non_neg_integer(), params()) -> [term()].
outcome({commit, K, Ref, G, Workload}, ok, _Mark, #{class := Class}) ->
    [{committed, Ref, chryso_pool_identity:crc(K, Class, G, Workload)}];
outcome({commit, _K, Ref, _G, _W}, {refused, Why}, _Mark, _Params) ->
    [{commit_refused, Ref, Why}];
outcome({Op, _K, Ref, _G, _Fence}, {ok, Result}, _Mark, _Params) when
    Op =:= start; Op =:= stop; Op =:= reclaim
->
    [{root_reply, Ref, class(Result)}];
outcome({Kind, _K, Ref, _G}, ok, _Mark, _Params) when
    Kind =:= drain; Kind =:= abandon; Kind =:= settle
->
    [{answered, Ref}];
outcome(_Effect, _NoOutcome, _Mark, _Params) ->
    [].

class(Result) when Result =:= ok; Result =:= already_done -> acted;
class(Result) when Result =:= stale; Result =:= rate_limited -> retry;
class(Result) -> {refused, Result}.

-doc false.
-spec deadline(term(), non_neg_integer(), params()) -> [term()].
deadline(Effect, _Mark, _Params) ->
    [{deadline, element(3, Effect)}].

-doc false.
-spec sent(pid(), params()) -> none.
sent(_Pid, _Params) ->
    none.

-doc false.
-spec remember(term(), term(), term()) -> none.
remember(_Intent, _Reply, _Kept) ->
    none.

-doc false.
-spec recall(term()) -> [].
recall(_Kept) ->
    [].
