-module(prop_pool_quint).
-moduledoc """
The differential law for the pool's request path. Every trace of the Quint
spec in `specs/pool` (packaged as `.#quint-pool-traces`, named by
`CHRYSO_QUINT_POOL_TRACES`) replays through `chryso_dispatch_core`.

The spec's dispatcher is lazy, the core eager. Each dispatcher transition of
the spec, read from the ghost log every effect is written to, becomes the
input the shell would have fed: a submit, a device reply, the drain tick
with the windows it reads, a drain, a settle with its window, a new route.
Every device call the spec's dispatcher makes must be one the core had
already emitted and not yet seen matched, and every drain it reports one the
core reported. After every step, of any process:

- the answers agree, by class, `{ok, _}` as completed, `unknown`, either
  retry as moved and `{rejected, noslot}` as rejected (the spec does not
  tell a move from a drain),
- every request the spec holds open is open in the core in the same state,
  queued, published or active,
- each routed slot's head, seen completions, acked completions and full
  flag agree. A slot no longer routed publishes nothing until a new
  generation resets it, and a settle pins its head in the core only.

Across the corpus every answer class, publish answer, probe outcome, settle
class, a drained report and an ack must be reached.

The replay found three bugs in `chryso_dispatch_core`, each now a directed
property in `prop_dispatch_core`: a drain answering retry for the request
whose publish was out, a completion dropped while its publish was
unconfirmed, and a drain older than the slot's route closing the live slot.

Planted defects, each on a copy of `apps/` (traces of 70 that diverged):

| Defect | Diverged | First |
|---|---|---|
| a settle without `pin_lost` | 41 | answers |
| `tick` not probing a lost probe again | 11 | a hint the core never sent |
| `withdraw` before the final ack is applied | 11 | answers |
| `full` never cleared by a window | 1 | a publish the core never sent |
| the drain expiring the out request | 41 | answers |
| the completion refused while its publish is out | 33 | answers |
| a drain older than the route making a ledger | 1 | a publish the core never sent |
| a window applied at another generation | survives | |

The survivor is out of the spec's reach: a new generation's journal stays
empty until its route is read, so no window at another generation carries
an entry. `prop_an_old_page_answers_nothing` keeps that law.
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([prop_dispatcher_agrees_with_spec/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(CLASS, 0).
-define(FAR, (1 bsl 40)).
-define(D, {variant, <<"D">>, {}}).

prop_dispatcher_agrees_with_spec() ->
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
    case os:getenv("CHRYSO_QUINT_POOL_TRACES") of
        false -> error(chryso_quint_pool_traces_unset);
        Dir -> Dir
    end.

corpus(Dir) ->
    Files = filelib:wildcard(filename:join(Dir, "*.itf.json")),
    {ok, Manifest} = file:read_file(filename:join(Dir, "manifest.txt")),
    [<<"quint-pool-traces 1">>, <<"count ", Count/binary>> | _] =
        binary:split(Manifest, <<"\n">>, [global]),
    binary_to_integer(Count) =:= length(Files) orelse error({manifest_count, Count, length(Files)}),
    Files.

wanted() ->
    [{answer, A} || A <- [completed, unknown, moved, rejected]] ++
        [{published, P} || P <- [ok, full, lost]] ++
        [{probe, P} || P <- [landed, not_landed, retry]] ++
        [{settled, A} || A <- [completed, unknown, moved]] ++
        [drained, acked, crashed].

%% --- replaying one trace ------------------------------------------------------

config() ->
    #{slot_max => 1000, keep => 1000, burst => 1 bsl 40, window => 1}.

replay(File) ->
    maybe
        {ok, [First | Rest]} ?= chryso_itf:read(File, <<>>),
        Sys = sys(First),
        At = #{
            core => chryso_dispatch_core:new(config(), 0),
            out => [],
            answers => #{},
            ids => #{},
            fed_routes => none,
            reached => [],
            pre => Sys
        },
        ok ?= observed(Sys, At),
        steps(Rest, 1, At)
    else
        {ok, []} -> {error, empty_trace};
        {error, _} = E -> E
    end.

steps([], _I, #{reached := Reached}) ->
    {ok, Reached};
steps([State | Rest], I, #{pre := Pre} = At) ->
    Post = sys(State),
    maybe
        {ok, At1} ?= step(Pre, Post, At),
        ok ?= observed(Post, At1),
        steps(Rest, I + 1, At1#{pre := Post})
    else
        {error, Why} -> {error, {step, I, Why}}
    end.

sys(State) -> maps:get(<<"choreo::s">>, State).

%% What the dispatcher did in this step: the effects its transition logged,
%% the inputs first, then its device calls, then any drain it reported.
step(Pre, Post, At) ->
    case crashes(Post) > crashes(Pre) of
        true ->
            %% A new incarnation: a new core, and ids that go on counting.
            Core = chryso_dispatch_core:new(config(), 0),
            {ok,
                reach([crashed], At#{core := Core, out := [], answers := #{}, fed_routes := none})};
        false ->
            acted(Pre, Post, At)
    end.

crashes(Sys) -> maps:get(<<"crashes">>, ghost(Sys)).

acted(Pre, Post, At) ->
    Mine = [E || #{<<"node">> := ?D, <<"effect">> := E} <- new_log(Pre, Post)],
    Inputs = [E || E <- Mine, not is_call(E)],
    Calls = [C || {variant, <<"Device">>, C} <- Mine],
    maybe
        {ok, At1} ?= fold(fun(E, A) -> input(E, Pre, Post, A) end, At, Inputs),
        {ok, At2} ?= fold(fun(C, A) -> called(C, A) end, At1, Calls),
        fold(fun(K, A) -> reported(K, Pre, A) end, At2, reported_drains(Pre, Post))
    end.

fold(_F, At, []) ->
    {ok, At};
fold(F, At, [X | Xs]) ->
    case F(X, At) of
        {ok, At1} -> fold(F, At1, Xs);
        {error, _} = E -> E
    end.

new_log(Pre, Post) ->
    Old = length(log(Pre)),
    lists:nthtail(Old, log(Post)).

log(Sys) -> maps:get(<<"log">>, ghost(Sys)).

ghost(Sys) -> maps:get(<<"ghost">>, maps:get(<<"extensions">>, Sys)).

is_call({variant, <<"Device">>, _}) -> true;
is_call(_) -> false.

%% --- inputs -------------------------------------------------------------------

input({variant, <<"Forget">>, #{<<"msg">> := Msg}}, Pre, Post, At) ->
    message(Msg, Pre, Post, At);
input({variant, <<"Consume">>, #{<<"ev">> := {variant, <<"DrainTick">>, _}}}, Pre, _Post, At) ->
    %% The shell reads every slot's completions and feeds each one, so a
    %% slot at another generation than its ledger gets a window too.
    Windows = [{window, K, window(K, page(Pre, K), At)} || K <- lists:sort(maps:keys(slots(Pre)))],
    feed([{tick, 0} | Windows], At);
input({variant, <<"Consume">>, #{<<"ev">> := {variant, <<"ScanTick">>, _}}}, _Pre, _Post, At) ->
    {ok, At};
input({variant, <<"Scan">>, _}, _Pre, _Post, At) ->
    {ok, At};
input(Other, _Pre, _Post, _At) ->
    {error, {unknown_effect, Other}}.

message({variant, <<"Submit">>, Name}, Pre, _Post, #{ids := Ids} = At) ->
    Id = map_size(Ids) + 1,
    feed(
        [{routes, routes(Pre)}, {submit, Id, ?CLASS, #{workload => 1, payload => <<>>}, ?FAR, 0}],
        At#{ids := Ids#{Name => Id}}
    );
message({variant, <<"Reply">>, #{<<"call">> := Call, <<"answer">> := Answer}}, Pre, _Post, At) ->
    #{<<"k">> := K, <<"g">> := G, <<"op">> := Op} = Call,
    reply(op(Op), K, G, Answer, Pre, At);
message({variant, <<"DrainCmd">>, #{<<"k">> := K, <<"g">> := G}}, Pre, _Post, At) ->
    feed([{routes, routes(Pre)}, {drain, K, G}], At);
message({variant, <<"SettleCmd">>, #{<<"k">> := K, <<"g">> := G}}, Pre, _Post, At) ->
    #{answers := Before} = At,
    maybe
        {ok, At1} ?= feed([{settle, K, G}, {settle_window, K, G, window(K, page(Pre, K), At)}], At),
        #{answers := After} = At1,
        New = [class(A) || Id := A <- After, not is_map_key(Id, Before)],
        {ok, reach([{settled, C} || C <- New], At1)}
    end;
message({variant, <<"Route">>, _}, _Pre, Post, At) ->
    feed([{routes, routes(Post)}], At);
message(Other, _Pre, _Post, _At) ->
    {error, {unknown_message, Other}}.

reply({publish, Kind}, K, G, Answer, _Pre, At) ->
    Got = publish_answer(Answer),
    feed([{published, K, G, id_of(Kind, K, G, At), Got}], reach([{published, tag(Got)}], At));
reply(hint, K, G, Answer, Pre, At) ->
    feed([{probed, K, G, short_answer(Answer)}], reach(probe(Answer, Pre, K), At));
reply(ack, K, G, Answer, _Pre, At) ->
    Got = short_answer(Answer),
    feed([{acked, K, G, Got}], reach([acked || element(1, Got) =:= ok], At));
reply({unknown, Op}, _K, _G, _Answer, _Pre, _At) ->
    {error, {unknown_op, Op}}.

%% A probe's outcome as the spec's dispatcher judged it.
probe(Answer, Pre, K) ->
    View = view(Pre, K),
    case maps:get(<<"out">>, View) of
        {variant, <<"ProbeOut">>, _} ->
            Head = maps:get(<<"head">>, View),
            case Answer of
                {variant, T, H} when T =:= <<"Ok">>; T =:= <<"Idle">> ->
                    if
                        H =:= Head + 1 -> [{probe, landed}];
                        H =:= Head -> [{probe, not_landed}];
                        true -> [{probe, retry}]
                    end;
                _ ->
                    [{probe, retry}]
            end;
        _ ->
            []
    end.

tag(lost) -> lost;
tag(T) when is_tuple(T) -> element(1, T).

feed(Inputs, At) ->
    fold(fun feed_one/2, At, Inputs).

feed_one({routes, Routes}, #{fed_routes := Routes} = At) ->
    {ok, At};
feed_one(Input, #{core := Core, out := Out} = At) ->
    {Effects, Core1} = chryso_dispatch_core:step(Input, Core),
    At1 =
        case Input of
            {routes, R} -> At#{fed_routes := R};
            _ -> At
        end,
    absorb(Effects, At1#{core := Core1, out := Out}).

absorb([], At) ->
    {ok, At};
absorb([{reply, Id, Answer} | Rest], #{answers := As} = At) ->
    case As of
        #{Id := Old} -> {error, {answered_twice, Id, Old, Answer}};
        #{} -> absorb(Rest, reach([{answer, class(Answer)}], At#{answers := As#{Id => Answer}}))
    end;
absorb([{publish, _, _, _} = E | Rest], #{out := Out} = At) ->
    absorb(Rest, At#{out := Out ++ [E]});
absorb([{hint, _, _} = E | Rest], #{out := Out} = At) ->
    absorb(Rest, At#{out := Out ++ [E]});
absorb([{ack, _, _, _} = E | Rest], #{out := Out} = At) ->
    absorb(Rest, At#{out := Out ++ [E]});
absorb([{drained, _, _} = E | Rest], #{out := Out} = At) ->
    absorb(Rest, At#{out := Out ++ [E]});
absorb([_ | Rest], At) ->
    absorb(Rest, At).

reach(New, #{reached := R} = At) -> At#{reached := New ++ R}.

%% --- device calls and drain reports -----------------------------------------

called(#{<<"k">> := K, <<"g">> := G, <<"op">> := Op}, At) ->
    case op(Op) of
        {publish, Kind} -> take(fun(E) -> publish_of(E, K, G, id_of(Kind, K, G, At)) end, Op, At);
        hint -> take(fun(E) -> E =:= {hint, K, G} end, Op, At);
        ack -> take(fun(E) -> E =:= {ack, K, G, ack_of(Op)} end, Op, At);
        {unknown, Other} -> {error, {unknown_op, Other}}
    end.

publish_of({publish, K, G, #{id := Id}}, K, G, Id) -> true;
publish_of(_, _, _, _) -> false.

ack_of({variant, <<"Ack">>, N}) -> N.

take(Match, What, #{out := Out} = At) ->
    case lists:splitwith(fun(E) -> not Match(E) end, Out) of
        {Before, [_ | After]} -> {ok, At#{out := Before ++ After}};
        {_, []} -> {error, {not_emitted_by_core, What, Out}}
    end.

reported(K, Pre, At) ->
    G = maps:get(<<"gen">>, view(Pre, K)),
    maybe
        {ok, At1} ?= take(fun(E) -> E =:= {drained, K, G} end, {drained, K, G}, At),
        {ok, reach([drained], At1)}
    end.

reported_drains(Pre, Post) ->
    [
        K
     || K <- lists:sort(maps:keys(slots(Post))),
        not is_reported(view(Pre, K)),
        is_reported(view(Post, K))
    ].

is_reported(View) -> maps:get(<<"drain">>, View) =:= {variant, <<"DrainReported">>, {}}.

%% --- the spec's vocabulary ----------------------------------------------------

op({variant, <<"Publish">>, Kind}) -> {publish, Kind};
op({variant, <<"Hint">>, _}) -> hint;
op({variant, <<"Ack">>, _}) -> ack;
op(Other) -> {unknown, Other}.

%% The core's id for a spec entry. The spec names requests as a client does,
%% in any order, and the shell numbers them in arrival order.
id_of({variant, <<"Work">>, Name}, _K, _G, #{ids := Ids}) -> maps:get(Name, Ids, {unnamed, Name});
id_of({variant, <<"DrainEntry">>, _}, K, G, _At) -> drain_id(K, G).

%% The core's drain entry id, restated. A wrong restatement leaves every drain
%% publish unmatched.
drain_id(K, G) -> (1 bsl 63) + (K bsl 40) + (G band ((1 bsl 40) - 1)).

publish_answer({variant, <<"Ok">>, N}) -> {ok, N};
publish_answer({variant, <<"Full">>, A}) -> {full, A};
publish_answer({variant, <<"Lost">>, _}) -> lost;
publish_answer({variant, <<"Stale">>, _}) -> {refused, stale, 0};
publish_answer({variant, <<"Corrupt">>, _}) -> {refused, corrupt, 0};
publish_answer({variant, <<"Idle">>, H}) -> {idle, H};
publish_answer(Other) -> {unknown, Other}.

short_answer({variant, <<"Ok">>, N}) -> {ok, N};
short_answer({variant, <<"Idle">>, H}) -> {idle, H};
short_answer({variant, <<"Full">>, A}) -> {full, A};
short_answer({variant, <<"Lost">>, _}) -> lost;
short_answer({variant, <<"Stale">>, _}) -> {refused, stale};
short_answer({variant, <<"Corrupt">>, _}) -> {refused, corrupt};
short_answer(Other) -> {unknown, Other}.

class({ok, _}) -> completed;
class(unknown) -> unknown;
class({retry, _}) -> moved;
class({rejected, noslot}) -> rejected;
class(Other) -> {unexpected, Other}.

spec_class({variant, <<"Completed">>, _}) -> completed;
spec_class({variant, <<"Unknown">>, _}) -> unknown;
spec_class({variant, <<"Moved">>, _}) -> moved;
spec_class({variant, <<"Rejected">>, _}) -> rejected;
spec_class({variant, Tag, _}) -> {unknown, Tag}.

open_state({variant, <<"Queued">>, _}) -> {open, queued};
open_state({variant, <<"Published">>, _}) -> {open, published};
open_state({variant, <<"Active">>, _}) -> {open, active};
open_state(_) -> terminal.

%% --- reading the spec's state -------------------------------------------------

dstate(Sys) ->
    #{<<"role">> := {variant, <<"Disp">>, D}} = maps:get(?D, maps:get(<<"system">>, Sys)),
    D.

slots(Sys) -> maps:get(<<"slots">>, dstate(Sys)).

view(Sys, K) -> maps:get(K, slots(Sys)).

page(Sys, K) -> maps:get(K, maps:get(<<"pages">>, maps:get(<<"extensions">>, Sys))).

routed(Sys) -> lists:sort([K || K := V <- slots(Sys), maps:get(<<"routed">>, V)]).

routes(Sys) ->
    [
        #{
            slot => K,
            class => ?CLASS,
            generation => maps:get(<<"gen">>, view(Sys, K)),
            head => maps:get(<<"head">>, view(Sys, K))
        }
     || K <- routed(Sys)
    ].

%% A completion window as the port reads it from the page.
window(K, Page, At) ->
    #{
        <<"identity">> := G,
        <<"comp">> := Comp,
        <<"comp_head">> := Head,
        <<"comp_ack">> := CompAck,
        <<"req_ack">> := Ack
    } = Page,
    %% The device copies only what is past the dispatcher's own ack.
    Entries = [
        {Seq, entry(Kind, K, G, At)}
     || #{<<"seq">> := Seq, <<"kind">> := Kind} <- Comp, Seq > CompAck
    ],
    #{
        window => #{generation => G, head => Head, entries => Entries},
        request_ack => Ack,
        worker_generation => G
    }.

entry({variant, <<"Finished">>, Name}, K, G, At) ->
    #{
        kind => work,
        request_id => id_of({variant, <<"Work">>, Name}, K, G, At),
        status => ok,
        payload => <<>>
    };
entry({variant, <<"Drained">>, _}, K, G, _At) ->
    #{kind => drained, request_id => drain_id(K, G)}.

%% --- the observation ----------------------------------------------------------

observed(Sys, #{core := Core, answers := CoreAnswers, ids := Ids}) ->
    Name = #{Id => N || N := Id <- Ids},
    D = dstate(Sys),
    View = chryso_dispatch_core:view(Core),
    SpecAnswers = maps:from_list([
        {Id, spec_class(St)}
     || #{<<"id">> := Id, <<"state">> := St} <- maps:get(<<"answers">>, D)
    ]),
    GotAnswers = #{maps:get(Id, Name, Id) => class(A) || Id := A <- CoreAnswers},
    SpecOpen =
        #{
            Id => S
         || Id := #{<<"state">> := St} <- maps:get(<<"reqs">>, D), {open, S} <- [open_state(St)]
        },
    GotOpen = #{maps:get(Id, Name, Id) => S || Id := S <- core_open(View)},
    %% A slot no longer routed publishes nothing until a new generation
    %% resets it, so its counters are not compared (a settle pins `head`
    %% in the core and not in the spec). Its effects still are.
    SpecSlots =
        #{K => counters(V) || K := V <- maps:get(<<"slots">>, D), maps:get(<<"routed">>, V)},
    GotSlots = #{K => core_counters(K, View) || K := _ <- SpecSlots},
    if
        SpecAnswers =/= GotAnswers -> {error, {answers, {spec, SpecAnswers}, {core, GotAnswers}}};
        SpecOpen =/= GotOpen -> {error, {open, {spec, SpecOpen}, {core, GotOpen}}};
        SpecSlots =/= GotSlots -> {error, {slots, {spec, SpecSlots}, {core, GotSlots}}};
        true -> ok
    end.

core_open(#{waiting := Waiting, slots := Slots}) ->
    #{
        Id => core_state(Id, maps:get(Slot, Slots))
     || Id := #{slot := Slot} <- Waiting
    }.

core_state(Id, #{ledger := #{requests := Requests}}) ->
    case maps:get(Id, Requests, absent) of
        queued -> queued;
        published -> published;
        active -> active;
        Other -> {unexpected, Other}
    end.

counters(V) ->
    #{
        <<"head">> := H,
        <<"seen">> := S,
        <<"cack">> := C,
        <<"full">> := F
    } = V,
    {H, S, C, F}.

%% A slot with no ledger yet starts where its route says.
core_counters(K, #{slots := Slots, routes := Routes}) ->
    case Slots of
        #{K := #{head := H, seen := S, cack := C, full := F}} ->
            {H, S, C, F =/= none};
        #{} ->
            {lists:max([0 | [H || #{slot := S, head := H} <- Routes, S =:= K]]), 0, 0, false}
    end.
