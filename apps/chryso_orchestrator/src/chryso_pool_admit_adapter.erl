-module(chryso_pool_admit_adapter).
-moduledoc """
The `chryso_controller_adapter` of the pool's admitter (`chryso_pool_admit`).
It reads every unit's row from `chryso_slot_status`, keeps its table through
the engine's keep effect, and tells a slot's lifecycle by one cast, with no
answer: the unit's next row is the acknowledgement.

- **Kept before told**: the plan's `{keep, Table}` is written before the
  tells behind it are cast (the engine's law E1).
- A tell to a lifecycle that is down goes nowhere, and its next row brings
  the tell again.
- A lost read feeds nothing: a slot is never judged absent from an unread
  status.

Kept across a restart: the table, fed back as `{recalled, Table}`.
""".
-behaviour(chryso_controller_adapter).

-export([read/1, observation/4, perform/3, outcome/4, deadline/3, sent/2, remember/3, recall/1]).

-doc false.
-spec read(term()) -> {atom(), term()}.
read(_Params) ->
    chryso_slot_status:request(rows).

-doc false.
-spec observation({reply, term()} | lost, pos_integer(), non_neg_integer(), term()) -> [term()].
observation({reply, Rows}, N, _Now, _Params) when is_map(Rows) ->
    [{observed, #{rows => Rows, read => N}}];
observation(_LostOrRefused, _N, _Now, _Params) ->
    [].

-doc false.
-spec perform(term(), #{term() => integer()}, term()) ->
    {keep, chryso_pool_admit:table()} | {notify, atom(), term()}.
perform({keep, Table}, _Deadlines, _Params) ->
    {keep, Table};
perform({tell, K, Seq, Want}, _Deadlines, _Params) ->
    %% The cast `chryso_controller:event/2` sends.
    {notify, chryso_slots:life(K), {event, {tell, Seq, Want}}}.

-doc false.
-spec outcome(term(), term(), non_neg_integer(), term()) -> [].
outcome(_Effect, _Answer, _Mark, _Params) ->
    [].

-doc false.
-spec deadline(term(), non_neg_integer(), term()) -> [].
deadline(_Effect, _Mark, _Params) ->
    [].

-doc false.
-spec sent(pid(), term()) -> none.
sent(_Pid, _Params) ->
    none.

-doc false.
-spec remember(term(), term(), term()) -> term().
remember(_Intent, _Reply, Kept) ->
    %% The table is kept by the plan's own effect, at every change.
    Kept.

-doc false.
-spec recall(term()) -> [term()].
recall(none) ->
    [];
recall(Table) ->
    [{recalled, Table}].
