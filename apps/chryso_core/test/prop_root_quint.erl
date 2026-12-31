-module(prop_root_quint).
-moduledoc """
The differential law. Every trace of the Quint spec of Root (`specs/root`,
packaged as `.#quint-traces`) replays through `chryso_root` with the same
decision, reply and observed state at every step. `CHRYSO_QUINT_TRACES`
names the corpus. A trace starts at `Boot`, whose payload is the image the
replay builds Root from.

For coverage, across the corpus every row of `chryso_root:slot_commands/0`,
every decision and every reply result the image allows is reached, so a
corpus too thin to exercise one fails the property instead of passing it.

The corpus is finite, so one case replays all of it and reports every
divergence. Names read from a trace map to atoms through a closed
vocabulary, and an unknown one is reported as a divergence.

Planted defects, each killed on a copy of `apps/` (recorded here, with the
traces of 76 that diverged):

| Defect in `chryso_root` | Diverged | First at |
|---|---|---|
| restart reply's reason word left 0 | 13 | a commanded give-up |
| START keeps the old slot generation | 54 | the next slot reply |
| a slot fault planned by `step/3` | 46 | the first slot fault |
| RECLAIM keeps the window | 1 | the state after the reclaim |
| SYNC's accepted tally one short | 53 | the first SYNC |
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([prop_model_agrees_with_spec/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

%% The restart entry and PPC channel, which the spec leaves abstract.
-define(ENTRY, 16#200000).
-define(PP, 11).
%% SpecDesired running, for every child of a committed bank.
-define(RUNNING, 1).

%% The corpus is fixed, so one case covers it and a larger -n repeats it.
prop_model_agrees_with_spec() ->
    proper:numtests(
        1,
        ?FORALL(
            Dir,
            exactly(corpus_dir()),
            begin
                Files = corpus(Dir),
                Results = [{filename:basename(F), replay(F)} || F <- Files],
                Diverged = [{Name, E} || {Name, {error, E}} <- Results],
                Reached = lists:usort(lists:append([R || {_, {ok, R}} <- Results])),
                Missing = wanted() -- Reached,
                ?WHENFAIL(
                    ?LOG_ERROR("~b of ~b traces diverged:~n~p~nnever reached: ~p", [
                        length(Diverged), length(Files), Diverged, Missing
                    ]),
                    aggregate(
                        Reached, Files =/= [] andalso Diverged =:= [] andalso Missing =:= []
                    )
                )
            end
        )
    ).

corpus_dir() ->
    case os:getenv("CHRYSO_QUINT_TRACES") of
        false -> error(chryso_quint_traces_unset);
        Dir -> Dir
    end.

corpus(Dir) ->
    Files = filelib:wildcard(filename:join(Dir, "*.itf.json")),
    {ok, Manifest} = file:read_file(filename:join(Dir, "manifest.txt")),
    [<<"quint-traces 1">>, <<"count ", Count/binary>> | _] =
        binary:split(Manifest, <<"\n">>, [global]),
    binary_to_integer(Count) =:= length(Files) orelse error({manifest_count, Count, length(Files)}),
    Files.

%% Every row, decision and result the corpus must reach.
wanted() ->
    [{row, C} || {C, _, _} <- chryso_root:slot_commands()] ++
        [{decision, D} || D <- [resume, giveup_budget, ignore_gone, hold, quarantine]] ++
        [
            {result, R}
         || R <- [ok, refused, rate_limited, bad_arg, bad_version, already_done, stale]
        ].

%% --- replaying one trace ------------------------------------------------------

replay(File) ->
    maybe
        {ok, [First | Rest]} ?= chryso_itf:read(File, <<>>),
        {ok, Image} ?= boot(First),
        Root = chryso_root:new(config(Image)),
        #{<<"boot_now">> := Now} = Image,
        ok ?= observed(First, Root, 0),
        steps(Rest, 1, #{root => Root, page => absent, now => Now, reached => []})
    else
        {ok, []} -> {error, empty_trace};
        {error, _} = E -> E
    end.

boot(#{<<"last">> := {variant, <<"Boot">>, Image}}) when is_map(Image) -> {ok, Image};
boot(_) -> {error, not_boot}.

steps([], _I, #{reached := Reached}) ->
    {ok, Reached};
steps([State | Rest], I, At) ->
    maybe
        {ok, At1} ?= step(maps:get(<<"last">>, State, none), At),
        ok ?= observed(State, maps:get(root, At1), I),
        steps(Rest, I + 1, At1)
    else
        {error, Why} -> {error, {step, I, Why}}
    end.

step({variant, <<"Tick">>, D}, #{now := Now} = At) ->
    {ok, At#{now := Now + D}};
step({variant, <<"Commit">>, #{<<"generation">> := Gen, <<"budgets">> := Budgets}}, At) ->
    Children = children(At),
    Bank = {bank, Gen, [maps:get(C, Budgets, 0) || C <- Children], [?RUNNING || _ <- Children]},
    {ok, At#{page := {banks, 0, Bank, empty}}};
step({variant, <<"Fault">>, #{<<"child">> := Child} = D}, At) ->
    #{root := Root, page := Page, now := Now} = At,
    {Decided, Root1} = chryso_root:fault(Root, Child, Page, Now),
    Got = got_decided(Decided),
    same(fault, want_decided(D), Got, At#{root := Root1}, reach([Got], none));
step({variant, <<"Command">>, #{<<"cmd">> := Cmd, <<"reply">> := R, <<"decided">> := Ds}}, At) ->
    #{<<"op">> := Op, <<"count">> := Count, <<"args">> := Args} = Cmd,
    #{root := Root, page := Page, now := Now} = At,
    {Reply, Decided, Root1} = chryso_root:command(Root, Op, Count, Args, Now, Page),
    GotDecided = [got_decided(X) || X <- [Decided], X =/= none],
    GotReply = got_reply(Reply),
    Want = {want_reply(R), [want_decided(D) || D <- Ds]},
    Got = {GotReply, GotDecided},
    same(command, Want, Got, At#{root := Root1}, reach(GotDecided, {Op, GotReply}));
step(Other, _At) ->
    {error, {unknown_event, Other}}.

same(_What, Same, Same, #{reached := R0} = At, Reached) ->
    {ok, At#{reached := Reached ++ R0}};
same(What, Want, Got, _At, _Reached) ->
    {error, {What, {spec, Want}, {model, Got}}}.

%% What a step exercised, for the coverage law.
reach(Decided, Reply) ->
    [{decision, A} || {_, A, _, _, _} <- Decided] ++
        case Reply of
            none ->
                [];
            {Op, {Result, _, _}} ->
                [{result, Result} | [{row, Row} || Result =:= ok, Row <- row(Op)]]
        end.

row(3) -> [start_slot];
row(4) -> [stop_slot];
row(6) -> [reclaim_slot];
row(_) -> [].

%% Root as the spec's `root` shows it after the step, child by child.
observed(#{<<"root">> := Spec}, Root, _I) ->
    #{<<"records">> := Records, <<"retained">> := Retained} = Spec,
    #{<<"seq">> := Seq, <<"incarnation">> := Inc, <<"tallies">> := T} = Spec,
    #{<<"bucket">> := #{<<"tokens">> := Tokens}} = Spec,
    #{<<"generation">> := Gen, <<"budgets">> := Budgets} = Retained,
    Children = lists:sort(maps:keys(Records)),
    #{<<"accepted">> := A, <<"rate_limited">> := L, <<"rejected">> := Rj} = T,
    Want = {
        [{C, want_record(maps:get(C, Records))} || C <- Children],
        {Gen, [maps:get(C, Budgets) || C <- Children]},
        Seq,
        Inc,
        {A, L, Rj},
        Tokens
    },
    #{records := GotRecords, retained := GotRetained} = Obs = chryso_root:observe(Root),
    #{seq := GotSeq, incarnation := GotInc, tallies := GotT, tokens := GotTokens} = Obs,
    #{generation := GotGen, budgets := GotBudgets} = GotRetained,
    Got = {
        [{C, got_record(maps:get(C, GotRecords))} || C <- Children],
        {GotGen, [nth(C, GotBudgets) || C <- Children]},
        GotSeq,
        GotInc,
        GotT,
        GotTokens
    },
    case Want =:= Got of
        true -> ok;
        false -> {error, {observed, {spec, Want}, {model, Got}}}
    end;
observed(Other, _Root, _I) ->
    {error, {no_root, Other}}.

nth(C, List) when C < length(List) -> lists:nth(C + 1, List);
nth(_C, _List) -> 0.

%% --- the spec's words and the model's, side by side -----------------------------

want_decided(#{<<"child">> := C, <<"decision">> := {variant, A, _}} = D) ->
    #{<<"record">> := Rec, <<"spec">> := {variant, S, _}, <<"seq">> := Seq} = D,
    {C, action(A), want_record(Rec), outcome(S), Seq}.

got_decided(#{child := C, action := A, record := Rec, spec := #{outcome := O}, seq := Seq}) ->
    {C, A, got_record(Rec), O, Seq}.

want_record(#{<<"state">> := {variant, S, _}} = R) ->
    #{<<"lifetime">> := L, <<"window">> := W, <<"charged">> := Ch} = R,
    #{<<"since">> := Since, <<"slot_generation">> := G} = R,
    {state(S), L, W, Ch, Since, G}.

%% chryso_root_policy leaves a driver's window keys out, read as their zero.
got_record(#{state := S, lifetime := L} = R) ->
    {S, L, maps:get(window, R, 0), maps:get(charged, R, false), maps:get(since, R, 0),
        maps:get(slot_generation, R, 0)}.

want_reply(#{<<"result">> := {variant, R, _}, <<"values">> := V} = Reply) ->
    #{<<"tokens">> := T, <<"framed">> := Framed} = Reply,
    {
        result(R),
        V,
        case Framed of
            true -> T;
            false -> none
        end
    }.

got_reply(#{result := R, values := V} = Reply) ->
    {R, V, maps:get(tokens, Reply, none)}.

children(#{root := Root}) ->
    lists:seq(0, lists:max(maps:keys(chryso_root:records(Root)))).

%% --- the image ----------------------------------------------------------------

config(#{<<"drivers">> := Drivers, <<"beam">> := Beam, <<"slots">> := Slots} = I) ->
    Present = Drivers ++ [Beam] ++ Slots,
    #{<<"driver_budget">> := DriverBudget, <<"beam_budget">> := BeamBudget} = I,
    Compiled = [
        if
            C =:= Beam ->
                BeamBudget;
            true ->
                case lists:member(C, Present) of
                    true -> DriverBudget;
                    false -> 0
                end
        end
     || C <- lists:seq(0, lists:max(Present))
    ],
    #{
        mapped => true,
        now => maps:get(<<"boot_now">>, I),
        tokens => maps:get(<<"tokens">>, I),
        refill => maps:get(<<"refill_ticks">>, I),
        hard_max => maps:get(<<"hard_max">>, I),
        entry => ?ENTRY,
        pp => ?PP,
        beam => Beam,
        present => mask(Present),
        drivers => mask(Drivers),
        compiled => Compiled,
        generation => maps:get(<<"generation">>, I),
        incarnation => 1,
        seq => maps:get(<<"boot_seq">>, I),
        abi => maps:get(<<"abi">>, I),
        cntfrq => maps:get(<<"cntfrq">>, I),
        slots => mask(Slots),
        slot_entry => ?ENTRY,
        window => #{faults => maps:get(<<"slot_faults">>, I), leak => maps:get(<<"leak_ticks">>, I)}
    }.

mask(Children) ->
    lists:foldl(fun(C, M) -> M bor (1 bsl C) end, 0, Children).

%% --- the closed vocabulary ----------------------------------------------------

action(<<"Resume">>) -> resume;
action(<<"GiveupBudget">>) -> giveup_budget;
action(<<"GiveupNoEntry">>) -> giveup_no_entry;
action(<<"IgnoreGone">>) -> ignore_gone;
action(<<"Hold">>) -> hold;
action(<<"Quarantine">>) -> quarantine;
action(Other) -> {unknown, Other}.

state(<<"Live">>) -> live;
state(<<"Gone">>) -> gone;
state(<<"Stopped">>) -> stopped;
state(<<"Quarantined">>) -> quarantined;
state(Other) -> {unknown, Other}.

outcome(<<"Absent">>) -> absent;
outcome(<<"Applied">>) -> applied;
outcome(<<"Unchanged">>) -> unchanged;
outcome(Other) -> {unknown, Other}.

result(<<"Ok">>) -> ok;
result(<<"Refused">>) -> refused;
result(<<"RateLimited">>) -> rate_limited;
result(<<"BadArg">>) -> bad_arg;
result(<<"BadVersion">>) -> bad_version;
result(<<"AlreadyDone">>) -> already_done;
result(<<"Stale">>) -> stale;
result(Other) -> {unknown, Other}.
