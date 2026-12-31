-module(relay_reconciler).
-moduledoc """
A reconciler that plans whatever effects it is handed, once, in order: the
script `prop_controller_effects` drives the engine's effect results with.
A `{command, Ref}` is armed `deadline_ms` ahead and stays out until
`{done, Ref}`. The intent `{finish, Effects}` plans them and is then done.
""".
-behaviour(chryso_reconciler).

-export([init/1, observe/2, event/2, plan/1, report/1, phase/1, kind/1, transitions/0, admit/2]).
-export([done/1]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

init(#{deadline_ms := D}) when is_integer(D), D > 0 ->
    {ok, #{deadline => D, now => 0, todo => [], noted => [], out => #{}, finished => false}};
init(_) ->
    {error, {bad_config, deadline_ms}}.

observe(_Obs, M) ->
    M.

event({tick, Now}, #{now := Then} = M) ->
    M#{now := max(Now, Then)};
event({emit, Effects}, #{todo := Todo} = M) ->
    M#{todo := Todo ++ Effects};
event(finish, M) ->
    M#{finished := true};
event({note, X}, #{noted := Noted} = M) ->
    M#{noted := Noted ++ [X]};
event({done, Ref}, #{out := Out} = M) ->
    M#{out := maps:remove(Ref, Out)}.

plan(#{todo := Todo, out := Out, now := Now, deadline := D} = M) ->
    Effects = lists:append([
        case E of
            {command, Ref} -> [E, {arm, Ref, Now + D}];
            _ -> [E]
        end
     || E <- Todo
    ]),
    Sent = #{Ref => true || {command, Ref} <- Todo},
    {Effects, M#{todo := [], out := maps:merge(Out, Sent)}}.

report(M) ->
    Wake =
        case phase(M) of
            idle -> chryso_wake:converged();
            in_flight -> chryso_wake:wait()
        end,
    #{conditions => #{}, wake => Wake}.

phase(#{out := Out}) when map_size(Out) =:= 0 -> idle;
phase(_M) -> in_flight.

done(#{finished := Finished}) -> Finished.

kind({observed, _}) -> observed;
kind({tick, _}) -> tick;
kind({done, _}) -> reply;
kind(_) -> intent.

transitions() ->
    [
        {From, K, To}
     || From <- [idle, in_flight], K <- [observed, tick, intent, reply], To <- [idle, in_flight]
    ].

admit({emit, Effects}, _M) when is_list(Effects) -> {ok, ok, [{emit, Effects}]};
admit({finish, Effects}, _M) when is_list(Effects) -> {ok, ok, [{emit, Effects}, finish]};
admit(_Intent, _M) -> {error, bad_intent}.
