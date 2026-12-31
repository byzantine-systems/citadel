-module(relay_adapter).
-moduledoc """
The `chryso_controller_adapter` of `relay_reconciler`, against `relay_sink`.
A tell is a notify stamped with what is kept at the moment the engine asks
for it, so the order of a keep and a later tell is read without a race.
""".
-behaviour(chryso_controller_adapter).

-export([read/1, observation/4, perform/3, outcome/4, deadline/3, sent/2, remember/3, recall/1]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(SINK, relay_sink).

read(_P) -> {?SINK, read}.

observation(_Answer, N, _Now, _P) -> [{observed, N}].

perform({keep, Value}, _Deadlines, _P) ->
    {keep, Value};
perform({tell, To, Id}, _Deadlines, #{key := Key}) ->
    {notify, To, {told, Id, persistent_term:get(Key, none)}};
perform({command, Ref}, _Deadlines, _P) ->
    {request, Ref, {?SINK, {do, Ref}}}.

outcome({command, Ref}, done, _Mark, _P) -> [{done, Ref}].

deadline({command, Ref}, _Mark, _P) -> [{done, Ref}].

sent(Pid, _P) -> {?SINK, {sent, Pid}}.

%% Nothing is kept through an intent: only a `{keep, _}` effect writes.
remember(_Intent, _Reply, Kept) -> Kept.

recall(_Kept) -> [].
