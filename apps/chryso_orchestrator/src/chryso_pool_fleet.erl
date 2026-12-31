-module(chryso_pool_fleet).
-moduledoc """
The pool's admitter as a process: `chryso_pool_admit` on the engine,
registered under this module's name, and the one call that reaches it. A
tell has no answer and a row arrives when its lifecycle publishes it, so
`admit/1` waits, each time within a bound, for what a caller would
otherwise have to poll for.

- **Fresh**: it decides on rows read after the call.
- **Heard**: a refusal made while a slot with a running lifecycle had not
  applied the admitter's entry is asked once more when every such slot
  has, or after 5 s. So the first assign after a start finds a slot, the
  lowest its reading shows free and not always the class's lowest (W69),
  and a refusal with every slot heard waits for nothing. Who is unheard is
  read before the decision: read after it, a slot heard in between left a
  stale refusal standing. A slot with no lifecycle has no row, is never
  free and is not waited for.
- **Visible**: an assign, a release or a reclaim answers once the slot's
  published row has applied it, or after 2 s. The answer is the admission
  either way: a lifecycle that is down applies it when it is back. A slot
  that vacated has no lifecycle: the operator is asked to read now, so its
  tree starts, and the admitter to read again while the wait lasts, so the
  new lifecycle is told.

The start is the engine's and waits for nobody: a start that waited for
the slots held the pool supervisor while a port kept dying (W68).
""".

-export([start_link/1, admit/1]).

-define(TIMEOUT, 5000).
%% How long a refusal waits for the slots still unheard.
-define(HEARD_MS, 5000).
%% How long an admission waits for its slot's row to show it.
-define(VISIBLE_MS, 2000).
-define(POLL_MS, 5).

-doc "Start the admitter from its engine `Spec`.".
-spec start_link(Spec :: chryso_controller:spec()) -> gen_statem:start_ret().
start_link(Spec) ->
    chryso_controller:start_link(?MODULE, Spec).

-doc """
Admit `Intent` (`chryso_pool_admit:intent()`): the admitter's reply, or its
refusal, which changes nothing. Exits when the admitter is down.
""".
-spec admit(Intent :: term()) -> term().
admit(Intent) ->
    Unheard = unheard(),
    case decide(Intent) of
        {error, Why} when Why =/= bad_intent, Unheard =/= [] ->
            _ = until(fun() -> unheard() =:= [] end, ?HEARD_MS),
            decide(Intent);
        Reply ->
            Reply
    end.

%% The intent, on the rows `unheard/0` just had read, and its slot's row.
-spec decide(term()) -> term().
decide(Intent) ->
    Reply = chryso_controller:intent(?MODULE, Intent, ?TIMEOUT),
    _ = [shown(K) || K <- placed(Reply)],
    Reply.

%% Wait for slot `K`'s row to show the admitter's entry, its tree started
%% first when the slot had vacated.
-spec shown(chryso_slots:slot()) -> ok | timeout.
shown(K) ->
    case whereis(chryso_slots:life(K)) of
        undefined ->
            _ = chryso_controller:ask(chryso_pool_operator, scan, ?TIMEOUT),
            until(fun() -> applied(K) orelse reread() end, ?VISIBLE_MS);
        _Pid ->
            until(fun() -> applied(K) end, ?VISIBLE_MS)
    end.

%% The admitter reads the rows again, and so tells a lifecycle that just
%% published its first: never the answer the wait is for.
-spec reread() -> false.
reread() ->
    _ = chryso_controller:ask(?MODULE, scan, ?TIMEOUT),
    false.

%% The slot an admitted intent changed.
-spec placed(term()) -> [chryso_slots:slot()].
placed({Done, K}) when Done =:= assigned; Done =:= released; Done =:= reclaimed -> [K];
placed(_Other) -> [].

%% Whether slot `K`'s published row has applied the admitter's entry.
-spec applied(chryso_slots:slot()) -> boolean().
applied(K) ->
    case {entries(), chryso_slot_status:rows()} of
        {#{K := {Seq, _}}, #{K := #{applied := Applied}}} -> Applied >= Seq;
        {_, _} -> false
    end.

%% The slots with a lifecycle whose row, in a read the admitter takes now,
%% has not applied its entry. An admitter that does not answer names none:
%% the caller's next call finds it down.
-spec unheard() -> [chryso_slots:slot()].
unheard() ->
    maybe
        {reply, Before} ?= chryso_controller:ask(?MODULE, model, ?TIMEOUT),
        #{classes := Classes} = chryso_pool_admit:summary(Before),
        %% Before the rows are read: a slot that vacates in between is
        %% waited for, and its last row settles it (W79).
        Running = [K || K <- lists:sort(maps:keys(Classes)), is_pid(whereis(chryso_slots:life(K)))],
        {reply, ok} ?= chryso_controller:ask(?MODULE, scan, ?TIMEOUT),
        {reply, Model} ?= chryso_controller:ask(?MODULE, model, ?TIMEOUT),
        Table = chryso_pool_admit:table(Model),
        Rows = chryso_pool_admit:rows(Model),
        [
            K
         || K <- Running,
            case {Table, Rows} of
                {#{K := {Seq, _}}, #{K := #{applied := Applied}}} -> Applied < Seq;
                {_, _} -> true
            end
        ]
    else
        unknown -> []
    end.

-spec entries() -> chryso_pool_admit:table().
entries() ->
    case chryso_controller:ask(?MODULE, model, ?TIMEOUT) of
        {reply, Model} -> chryso_pool_admit:table(Model);
        unknown -> #{}
    end.

%% Ask `Probe` every few milliseconds until it holds or `Ms` have passed:
%% at least once, and never again past the deadline.
-spec until(fun(() -> boolean()), non_neg_integer()) -> ok | timeout.
until(Probe, Ms) ->
    %% In native units: a millisecond clock would end up to 1 ms early.
    until_at(Probe, erlang:monotonic_time() + erlang:convert_time_unit(Ms, millisecond, native)).

-spec until_at(fun(() -> boolean()), integer()) -> ok | timeout.
until_at(Probe, Deadline) ->
    case Probe() of
        true ->
            ok;
        false ->
            case erlang:monotonic_time() >= Deadline of
                true ->
                    timeout;
                false ->
                    timer:sleep(?POLL_MS),
                    until_at(Probe, Deadline)
            end
    end.
