-module(chryso_pool_fleet).
-moduledoc """
The pool's admitter as a process: `chryso_pool_admit` on the engine,
registered under this module's name, and the calls that reach it. A tell
has no answer and a row arrives when its lifecycle publishes it, so the two
calls here wait, each within a bound, for what a caller would otherwise
have to poll for.

- **Heard at start**: `start_link/2` returns once every slot's row has
  applied the admitter's entry for it, or after `heard_ms`. An intent made
  right after the pool starts then finds every free slot free.
- **Fresh**: `admit/1` decides on rows read after the call.
- **Visible**: `admit/1` answers an assign, a release or a reclaim once the
  slot's published row has applied it, or after 2 s. The answer is the
  admission either way: a lifecycle that is down applies it when it is back.

A start that gave up waiting logs `fleet_unheard` with the slots missing.
""".

-include_lib("kernel/include/logger.hrl").

-export([start_link/2, admit/1]).
-export_type([options/0]).

-define(META, #{domain => [chryso, orchestrator, pool]}).
-define(TIMEOUT, 5000).
%% How long one question of a start's wait may take.
-define(ASK_MS, 1000).
%% How long an admission waits for its slot's row to show it.
-define(VISIBLE_MS, 2000).
-define(POLL_MS, 5).

-doc "The pool's slots, and how long a start waits for their lifecycles.".
-type options() :: #{slots := [chryso_slots:slot()], heard_ms := non_neg_integer()}.

-doc "Start the admitter from its engine `Spec` and wait until every slot is heard.".
-spec start_link(Spec :: chryso_controller:spec(), Options :: options()) ->
    gen_statem:start_ret().
start_link(Spec, #{slots := Slots, heard_ms := Ms}) ->
    maybe
        {ok, Pid} ?= chryso_controller:start_link(?MODULE, Spec),
        case until(fun() -> unheard(Slots) =:= [] end, Ms) of
            ok ->
                ok;
            timeout ->
                ?LOG_WARNING(#{what => fleet_unheard, slots => unheard(Slots)}, ?META)
        end,
        {ok, Pid}
    end.

-doc """
Admit `Intent` (`chryso_pool_admit:intent()`): the admitter's reply, or its
refusal, which changes nothing. Exits when the admitter is down.
""".
-spec admit(Intent :: term()) -> term().
admit(Intent) ->
    ok = chryso_controller:scan(?MODULE, ?TIMEOUT),
    Reply = chryso_controller:intent(?MODULE, Intent, ?TIMEOUT),
    _ = [until(fun() -> applied(K) end, ?VISIBLE_MS) || K <- placed(Reply)],
    Reply.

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

%% The slots whose row, as the admitter read it after this call, has not
%% applied its entry. An admitter that does not answer has heard nobody.
-spec unheard([chryso_slots:slot()]) -> [chryso_slots:slot()].
unheard(Slots) ->
    maybe
        {reply, ok} ?= chryso_controller:ask(?MODULE, scan, ?ASK_MS),
        {reply, Model} ?= chryso_controller:ask(?MODULE, model, ?ASK_MS),
        Table = chryso_pool_admit:table(Model),
        Rows = chryso_pool_admit:rows(Model),
        [
            K
         || K <- Slots,
            case {Table, Rows} of
                {#{K := {Seq, _}}, #{K := #{applied := Applied}}} -> Applied < Seq;
                {_, _} -> true
            end
        ]
    else
        unknown -> Slots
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
