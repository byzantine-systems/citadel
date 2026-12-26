-module(prop_controller_effects).
-moduledoc """
The engine's effect results beyond a request, and its event cast, on
`relay_reconciler` through `relay_adapter` against `relay_sink`. A script is
intents (each a list of keeps, tells and commands the model plans in that
order), event casts, other casts and waits. After every step:

- E1 (kept before told): a tell carries the newest value kept before it in
  plan order, and what is kept after a step is the step's last keep.
- E2 (a notify is no command): the sink got each tell addressed to it once,
  in order; a tell to a name nobody holds, or to a dead process, changes
  nothing; `decided` and the sink's count are the commands alone; a mark
  belongs to a command, and none is left once every deadline has fired.
- E3 (an event is an input): a cast `{event, E}` is logged after a tick taken
  when it arrived and reaches the model; any other cast is not an input.

- Done (an engine ends with its model): an engine whose model is not done
  is alive after every step above. `{finish, Effects}` is answered, then the
  engine ends `normal`, its last plan's keeps, tells and commands performed.

The log replays after every step.

| Planted defect | Killed by |
|---|---|
| the keeps of a plan written after its other effects | E1 |
| a keep never written | E1 |
| a notify counted as a command sent | E2 |
| a notify that leaves a mark | E2 |
| a notify sent twice | E2 |
| an event fed with no tick before it | E3 |
| an event cast dropped | E3 |
| the step's replies dropped at the stop | Done |
| a done engine that ends `shutdown` | Done |
| a done model that keeps its engine | Done |
| an engine that ends once nothing is out | Done (`engine_died`) |
| done without a `done/1` | Done (`engine_died`), `prop_reconciler` |
""".
-include_lib("proper/include/proper.hrl").

-export([prop_effect_results/0, prop_a_done_model_ends_its_engine/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(ENGINE, prop_controller_effects_engine).
-define(KEY, {?MODULE, kept}).
-define(DEADLINE, 40).

prop_effect_results() ->
    ?FORALL(
        Script,
        script(),
        begin
            {Result, Problem} = run(Script),
            ?WHENFAIL(
                io:format("script ~p~nproblem ~p~n", [Script, Problem]),
                aggregate(classes(Script), Result)
            )
        end
    ).

prop_a_done_model_ends_its_engine() ->
    ?FORALL(
        {Script, Last},
        {script(), list(effect())},
        begin
            {Result, Problem} = finish(Script, Last),
            ?WHENFAIL(
                io:format("script ~p~nlast ~p~nproblem ~p~n", [Script, Last, Problem]),
                aggregate([{last, C} || C <- classes([{emit, Last}])], Result)
            )
        end
    ).

script() ->
    ?LET(N, integer(1, 12), vector(N, step())).

step() ->
    frequency([
        {5, {emit, list(effect())}},
        {2, event},
        {1, junk},
        {1, {wait, oneof([5, 30])}}
    ]).

effect() ->
    frequency([{3, keep}, {4, {tell, oneof([sink, nobody, dead])}}, {2, command}]).

classes(Script) ->
    lists:usort(
        [element(1, S) || S <- Script, is_tuple(S)] ++ [S || S <- Script, is_atom(S)] ++
            [class(E) || {emit, Es} <- Script, E <- Es] ++
            [keep_then_tell || {emit, Es} <- Script, keep_then_tell(Es)]
    ).

class({tell, To}) -> {tell, To};
class(E) -> E.

keep_then_tell(Effects) ->
    case lists:dropwhile(fun(E) -> E =/= keep end, Effects) of
        [keep | Rest] -> lists:member({tell, sink}, Rest);
        [] -> false
    end.

%% --- the run ----------------------------------------------------------------------

%% What the script must have produced so far: the kept value, the sink's
%% tells, the commands and the notes, each numbered by its place.
run(Script) ->
    ok = start(),
    try
        Want0 = #{kept => none, told => [], commands => [], noted => [], next => 1},
        {Result, Problem, _} = lists:foldl(
            fun
                (Step, {true, none, Want}) ->
                    Asked = engine_clock(),
                    Want1 = perform(Step, Want),
                    {R, P} = check(Step, Asked, Want1),
                    {R, P, Want1};
                (_Step, Failed) ->
                    Failed
            end,
            {true, none, Want0},
            Script
        ),
        case Result of
            true -> settled();
            false -> {Result, Problem}
        end
    after
        ok = stop()
    end.

%% The script unchecked, then the finishing intent with the engine watched.
finish(Script, Last) ->
    ok = start(),
    try
        Want0 = #{kept => none, told => [], commands => [], noted => [], next => 1},
        Want1 = lists:foldl(fun perform/2, Want0, Script),
        Pid = whereis(?ENGINE),
        Ref = monitor(process, Pid),
        {Concrete, Want2} = lists:mapfoldl(fun concrete/2, Want1, Last),
        Reply = chryso_controller:intent(?ENGINE, {finish, Concrete}, 1000),
        Reason =
            receive
                {'DOWN', Ref, process, Pid, R} -> R
            after 1000 -> still_running
            end,
        #{kept := Kept, told := Told, commands := Commands} = Want2,
        Problems = lists:append([
            [{reply, Reply} || Reply =/= ok],
            [{reason, Reason} || Reason =/= normal],
            [{kept, Got, Kept} || Got <- [persistent_term:get(?KEY, none)], Got =/= Kept],
            [{told, Got, Told} || Got <- [relay_sink:told()], Got =/= Told],
            [
                {sent, Got, Commands}
             || Got <- [gen_server:call(relay_sink, {sent, Pid})], Got =/= length(Commands)
            ]
        ]),
        case Problems of
            [] -> {true, none};
            _ -> {false, Problems}
        end
    after
        ok = stop()
    end.

perform({emit, Effects}, Want) ->
    {Concrete, Want1} = lists:mapfoldl(fun concrete/2, Want, Effects),
    ok = chryso_controller:intent(?ENGINE, {emit, Concrete}, 1000),
    Want1;
perform(event, #{noted := Noted, next := I} = Want) ->
    %% Past the millisecond the step began in, so its tick is a later one.
    timer:sleep(2),
    ok = chryso_controller:event(?ENGINE, {note, I}),
    Want#{noted := Noted ++ [I], next := I + 1};
perform(junk, #{next := I} = Want) ->
    ok = gen_statem:cast(?ENGINE, {junk, I}),
    Want#{next := I + 1};
perform({wait, Ms}, Want) ->
    timer:sleep(Ms),
    Want.

concrete(keep, #{next := I} = Want) ->
    {{keep, I}, Want#{kept := I, next := I + 1}};
concrete({tell, sink}, #{next := I, kept := Kept, told := Told} = Want) ->
    {{tell, relay_sink, I}, Want#{told := Told ++ [{I, Kept}], next := I + 1}};
concrete({tell, nobody}, #{next := I} = Want) ->
    {{tell, relay_nobody, I}, Want#{next := I + 1}};
concrete({tell, dead}, #{next := I} = Want) ->
    {{tell, dead(), I}, Want#{next := I + 1}};
concrete(command, #{next := I, commands := Cs} = Want) ->
    {{command, I}, Want#{commands := Cs ++ [I], next := I + 1}}.

dead() ->
    {Pid, Ref} = spawn_monitor(fun() -> ok end),
    receive
        {'DOWN', Ref, process, Pid, _} -> Pid
    end.

%% --- laws after a step ------------------------------------------------------------

check(Step, Asked, Want) ->
    case whereis(?ENGINE) of
        undefined ->
            {false, [engine_died]};
        _ ->
            %% Served after every cast and call the step sent.
            {_State, Data} = sys:get_state(?ENGINE),
            #{model := M, ring := Log, marks := Marks} = Data,
            #{kept := Kept, told := Told, commands := Commands, noted := Noted} = Want,
            Entries = chryso_decisions:entries(Log),
            #{decided := Decided, sent := Sent} = chryso_controller:snapshot(?ENGINE, 1000),
            Problems = lists:append([
                [{kept, Got, Kept} || Got <- [persistent_term:get(?KEY, none)], Got =/= Kept],
                [{told, Got, Told} || Got <- [relay_sink:told()], Got =/= Told],
                [{noted, Got, Noted} || #{noted := Got} <- [M], Got =/= Noted],
                [{decided, Decided, Commands} || Decided =/= length(Commands)],
                [{accounting, Decided, Sent} || Decided =/= Sent],
                [{marks, Stray} || Stray <- [maps:keys(Marks) -- Commands], Stray =/= []],
                [{replay, R} || R <- [chryso_decisions:replay(Log)], R =/= match],
                [log_behind_model || chryso_decisions:final(Log) =/= M],
                [{junk_logged, In} || {{junk, _} = In, _} <- Entries],
                [{event_before_its_time, B, Asked} || B <- untimely(Step, Noted, Entries, Asked)]
            ]),
            case Problems of
                [] -> {true, none};
                _ -> {false, Problems}
            end
    end.

%% The input logged just before the step's note, unless it is a tick later
%% than the step's start.
untimely(event, Noted, Entries, Asked) ->
    Note = {note, lists:last(Noted)},
    Inputs = [In || {In, _} <- Entries],
    case lists:splitwith(fun(In) -> In =/= Note end, lists:reverse(Inputs)) of
        {_After, [Note, {tick, T} | _]} when T > Asked -> [];
        {_After, [Note, Before | _]} -> [Before];
        {_After, _} -> [not_logged]
    end;
untimely(_Step, _Noted, _Entries, _Asked) ->
    [].

%% Once every deadline has fired: no mark and nothing out.
settled() ->
    timer:sleep(2 * ?DEADLINE),
    {State, #{marks := Marks}} = sys:get_state(?ENGINE),
    case {State, map_size(Marks)} of
        {idle, 0} -> {true, none};
        Left -> {false, [{unsettled, Left}]}
    end.

%% --- rig --------------------------------------------------------------------------

engine_clock() ->
    {_State, #{origin := Origin}} = sys:get_state(?ENGINE),
    erlang:monotonic_time(millisecond) - Origin.

start() ->
    _ = persistent_term:erase(?KEY),
    {ok, _} = relay_sink:start(),
    {ok, Pid} = chryso_controller:start_link(?ENGINE, #{
        mod => relay_reconciler,
        params => #{deadline_ms => ?DEADLINE},
        adapter => relay_adapter,
        adapter_params => #{key => ?KEY},
        resync_ms => 3600000,
        read_deadline_ms => 1000,
        ring => 512,
        intent_key => ?KEY
    }),
    unlink(Pid),
    ok.

stop() ->
    case whereis(?ENGINE) of
        undefined ->
            ok;
        Pid ->
            Ref = monitor(process, Pid),
            exit(Pid, kill),
            receive
                {'DOWN', Ref, process, Pid, _} -> ok
            end
    end,
    ok = relay_sink:stop(),
    _ = persistent_term:erase(?KEY),
    ok.
