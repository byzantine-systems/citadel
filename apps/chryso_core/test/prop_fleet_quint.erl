-module(prop_fleet_quint).
-moduledoc """
The differential law for the split fleet. Every trace of `specs/fleet`
(packaged as `.#quint-fleet-traces`, named by `CHRYSO_QUINT_FLEET_TRACES`)
replays through `chryso_pool_admit` and one `chryso_slot_unit` per slot,
over `slot_world`'s Root rows.

After every spec step:

- the table, the tally and the admitter's rows agree,
- what the admitter's `{keep, _}` wrote is the spec's `kept` at each ask
  and tell,
- an ask gets the spec's reply, and a tell the spec sends is one the
  admitter sent, each of them due in the spec,
- each unit's incarnation, `told`, `applied`, owner and phase agree, and
  each page's holder and the workload it names,
- a row the spec publishes is the unit's row, and no unit commands untold.

Where the Erlang is finer, and what the replay does about it:

| Spec | Replay |
|---|---|
| a unit reads Root at once | a read at boot and after every change of its page |
| a fault under a stopping unit waits for its advance | so does the unit's read |
| `advance(k)` is one step | answers, reads, the drain's word and ticks until the spec's state |
| a reclaim tell frees the slot at once | RECLAIM answered and read |
| backoff does not exist | `backoff` reads Starting |
| the table is kept at an ask and a tell | kept at every change, and a crash recalls what the spec kept |
| a row is delivered alone | the reading is every row delivered to this admitter |
| a quarantine number is the page's counter | Root's lifetime count, compared as zero or not |
| a generation is a small integer | compared with the page's, by order |

A spec step outside this table is a finding, never a case to skip.

Across the corpus every reply, each want applied, a stale tell, a tell
applied after a unit crash, a recalled table, an adoption after a reset, a
blamed quarantine and an owner taken before its release must be reached.

Planted defects, `specs/fleet/plants.json` restated on a copy of `apps/`
(traces of 84 that diverged):

| Defect | Diverged | First |
|---|---|---|
| the table not kept ahead of a tell | 81 | what is kept |
| a quarantined slot left unassigned | 53 | a unit |
| an unapplied release counted as its row's phase | 4 | a reply |
| poisoned only above the budget | 1 | a reply |
| adoption without looking at the table | 11 | a tell not due in the spec |
| a unit planning before it is told | 42 | a command before told |
| a tell at the applied number taken again | 1 | a stale tell that changed its unit |
| a new number blamed on whatever the slot is kept for | 2 | the tally |

The seventh survived until `toldTwiceTest` joined the corpus (W65). The
eighth is W62's: `blameStaysTest` and one walk.
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([prop_split_agrees_with_spec/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(SLOTS, [0, 1]).
-define(PACE, 20).
-define(ROUNDS, 40).

prop_split_agrees_with_spec() ->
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
                    ?LOG_ERROR("~b of ~b traces diverged ~0p:~n~p~nnever reached: ~0p", [
                        length(Diverged), length(Files), firsts(Diverged), Diverged, Missing
                    ]),
                    aggregate(
                        Reached, Files =/= [] andalso Diverged =:= [] andalso Missing =:= []
                    )
                )
            end
        )
    ).

%% How many traces first differ in each way.
firsts(Diverged) ->
    Kinds = [first(E) || {_Name, E} <- Diverged],
    [{K, length([K1 || K1 <- Kinds, K1 =:= K])} || K <- lists:usort(Kinds)].

first({step, _I, _Event, Why}) -> first(Why);
first(Why) when is_tuple(Why) -> element(1, Why);
first(Why) -> Why.

corpus_dir() ->
    case os:getenv("CHRYSO_QUINT_FLEET_TRACES") of
        false -> error(chryso_quint_fleet_traces_unset);
        Dir -> Dir
    end.

corpus(Dir) ->
    Files = filelib:wildcard(filename:join(Dir, "*.itf.json")),
    {ok, Manifest} = file:read_file(filename:join(Dir, "manifest.txt")),
    [<<"quint-fleet-traces 1">>, <<"count ", Count/binary>> | _] =
        binary:split(Manifest, <<"\n">>, [global]),
    binary_to_integer(Count) =:= length(Files) orelse error({manifest_count, Count, length(Files)}),
    Files.

wanted() ->
    [
        {reply, R}
     || R <- [
            assigned,
            released,
            reclaimed,
            pardoned,
            poisoned,
            no_slot,
            unknown_workload,
            not_ready,
            not_quarantined,
            budget
        ]
    ] ++
        [{applied, W} || W <- [free, bound, release, reclaim]] ++
        [stale_tell, retold, recalled, adopted_after_reset, blamed, owned_first].

%% --- replaying one trace ------------------------------------------------------

replay(File) ->
    maybe
        {ok, [First | Rest]} ?= chryso_itf:read(File, <<>>),
        {ok, At} ?= judged(First, boot(First)),
        steps(Rest, 1, First, At)
    else
        {ok, []} -> {error, empty_trace};
        {error, _} = E -> E
    end.

steps([], _I, _Pre, #{reached := Reached}) ->
    {ok, Reached};
steps([Post | Rest], I, Pre, At) ->
    case judged(Post, step(event(Post), Pre, Post, At)) of
        {ok, At1} -> steps(Rest, I + 1, Post, At1);
        {error, Why} -> {error, {step, I, tag(event(Post)), Why}}
    end.

event(#{<<"event">> := E}) -> E.

tag({variant, Tag, _}) -> Tag.

boot(State) ->
    At = #{
        admitter => admitter(),
        %% What the admitter's `{keep, _}` last wrote, and the tells it sent.
        kept => #{},
        tells => [],
        units => #{K => fresh(K, 1) || K <- ?SLOTS},
        slots => #{K => slot(K, page(K, State)) || K <- ?SLOTS},
        %% Each unit's row on its way, and the rows this admitter was given.
        pub => #{},
        status => #{},
        seq => 1,
        now => 0,
        crashed => [],
        rebooted => false,
        reached => [],
        wrong => []
    },
    lists:foldl(fun look/2, At, ?SLOTS).

admitter() ->
    {ok, A} = chryso_pool_admit:init(#{
        classes => [0 || _ <- ?SLOTS],
        budgets => [#{limit => {count, 1}, window => always}],
        poison_budget => 1
    }),
    A.

fresh(K, Inc) ->
    {ok, U} = chryso_slot_unit:init(#{slot => K, inc => Inc, life => slot_world:config()}),
    U.

slot(K, #{held := stopped}) -> slot_world:new(K, {unset, 0, none});
slot(K, #{held := Held, gen := G, named := W}) -> slot_world:new(K, {Held, G, W}).

%% --- one spec step ---------------------------------------------------------------

step({variant, <<"Asked">>, #{<<"intent">> := I, <<"reply">> := R}}, _Pre, Post, At) ->
    #{admitter := A} = At,
    {Reply, Events} =
        case chryso_pool_admit:admit(intent(I), A) of
            {ok, Ok, Admitted} -> {Ok, Admitted};
            {error, Why} -> {Why, []}
        end,
    At1 = check([{{reply, intent(I), Reply, reply(R)}, Reply =:= reply(R)}], At),
    At2 = lists:foldl(due_in(Post), At1, Events),
    check([kept_as(Post, At2)], seen([{reply, class(Reply)}], At2));
step({variant, <<"Told">>, X}, _Pre, Post, #{tells := Tells} = At) ->
    Tell = tell(X),
    check([{{never_told, Tell, Tells}, lists:member(Tell, Tells)}, kept_as(Post, At)], At);
step({variant, <<"Delivered">>, {variant, <<"Tell">>, X}}, _Pre, Post, At0) ->
    {tell, K, Seq, Want} = tell(X),
    #{crashed := Crashed} = At0,
    U0 = unit(K, At0),
    At1 = unit_input(K, {tell, Seq, Want}, At0),
    U1 = unit(K, At1),
    Stale = Seq =< applied(U0),
    Took = applied(U1) > applied(U0),
    Tags =
        [stale_tell || Stale] ++
            [{applied, kind(Want)} || Took] ++
            [retold || U1 =/= U0, lists:member(K, Crashed)] ++
            [owned_first || not Took, owner(U0) =:= none, owner(U1) =/= none],
    At2 = seen(Tags, check([{{stale_tell_changed, K, Seq}, not Stale orelse U1 =:= U0}], At1)),
    %% Root's RECLAIM is atomic with the tell in the spec.
    case Want of
        {reclaim, _} -> toward(K, Post, At2);
        _ -> At2
    end;
step({variant, <<"Delivered">>, {variant, <<"Publish">>, #{<<"k">> := K} = X}}, _Pre, Post, At) ->
    #{pub := Pub, status := Status, admitter := A0, rebooted := Rebooted} = At,
    case Pub of
        #{K := Row} ->
            Before = chryso_pool_admit:table(A0),
            At1 = (due_in(Post))({observed, #{rows => Status#{K => Row}}}, At#{
                status := Status#{K => Row}
            }),
            #{admitter := A} = At1,
            Adopted = [
                W
             || K1 := {1, {bound, W}} <- chryso_pool_admit:table(A), not is_map_key(K1, Before)
            ],
            Blamed = chryso_pool_admit:tally(A) =/= chryso_pool_admit:tally(A0),
            check(
                [{{row_differs, K, abstract(Row), row(X)}, same_row(abstract(Row), row(X))}],
                seen([adopted_after_reset || Adopted =/= [], Rebooted] ++ [blamed || Blamed], At1)
            );
        #{} ->
            wrong({delivered_unpublished, K}, At)
    end;
step({variant, <<"Lost">>, _M}, _Pre, _Post, At) ->
    At;
step({variant, <<"Published">>, K}, _Pre, #{<<"net">> := Net}, #{pub := Pub} = At) ->
    Row = chryso_slot_unit:row(unit(K, At)),
    Spec = [row(X) || {variant, <<"Publish">>, #{<<"k">> := K1} = X} <- Net, K1 =:= K],
    check(
        [{{published_differs, K, abstract(Row), Spec}, Spec =:= [with_blame(Row)]}],
        At#{pub := Pub#{K => Row}}
    );
step({variant, <<"Advanced">>, K}, _Pre, Post, At) ->
    toward(K, Post, nudge(K, At));
step({variant, <<"Faulted">>, K}, _Pre, _Post, #{slots := Slots} = At) ->
    At1 = At#{slots := Slots#{K := slot_world:fault(maps:get(K, Slots))}},
    %% The spec's stopping unit learns of the fault at its advance.
    case phase(unit(K, At1)) of
        stopping -> At1;
        _ -> look(K, At1)
    end;
step({variant, <<"HeldBack">>, K}, _Pre, _Post, #{slots := Slots} = At) ->
    look(K, At#{slots := Slots#{K := slot_world:quarantine(maps:get(K, Slots))}});
step({variant, <<"CrashedA">>, _}, _Pre, #{<<"kept">> := Kept}, At) ->
    Recalled = #{K => E || K := O <- Kept, E <- [entry(O)], E =/= none},
    seen(
        [recalled || map_size(Recalled) > 0],
        admitter_input({recalled, Recalled}, At#{
            admitter := admitter(), kept := Recalled, tells := [], status := #{}
        })
    );
step({variant, <<"CrashedU">>, K}, _Pre, _Post, #{units := Units, crashed := Crashed} = At) ->
    look(K, At#{
        units := Units#{K := fresh(K, inc(maps:get(K, Units)) + 1)},
        crashed := lists:usort([K | Crashed])
    });
step({variant, <<"Rebooted">>, _}, _Pre, _Post, #{units := Units} = At) ->
    lists:foldl(
        fun look/2,
        At#{
            admitter := admitter(),
            kept := #{},
            tells := [],
            units := #{K => fresh(K, inc(U) + 1) || K := U <- Units},
            pub := #{},
            status := #{},
            crashed := [],
            rebooted := true
        },
        ?SLOTS
    );
step({variant, <<"Boot">>, _}, _Pre, _Post, At) ->
    wrong(second_boot, At);
step(Other, _Pre, _Post, At) ->
    wrong({no_erlang_counterpart, Other}, At).

%% The spec's `kept` is what the admitter's keep wrote.
kept_as(#{<<"kept">> := Kept}, #{kept := Mine}) ->
    Spec = #{K => E || K := O <- Kept, E <- [entry(O)], E =/= none},
    {{kept_differs, Mine, Spec}, Mine =:= Spec}.

%% --- the Erlang side's own steps -------------------------------------------------

%% Answers, reads, the drain's word and ticks, until slot K is as the spec
%% has it.
toward(K, Post, At) ->
    toward(K, Post, ?ROUNDS, At).

toward(K, Post, N, At) ->
    Want = {spec_unit(K, Post), spec_page(K, Post)},
    case {{erl_unit(K, At), erl_page(K, At)}, N} of
        {Want, _} -> At;
        {Have, 0} -> wrong({never_reached, K, Have, Want}, At);
        {_, _} -> toward(K, Post, N - 1, nudge(K, At))
    end.

nudge(K, #{now := Now} = At) ->
    U = unit(K, At),
    case {chryso_slot_life:out(chryso_slot_unit:life(U)), phase(U)} of
        {none, draining} ->
            %% The dispatcher's word that the drain gate opened.
            G = chryso_slot_life:generation(chryso_slot_unit:life(U)),
            case chryso_slot_unit:admit({drain_complete, G}, U) of
                {ok, _, Events} ->
                    lists:foldl(fun(E, Acc) -> unit_input(K, E, Acc) end, At, Events);
                {error, Why} ->
                    wrong({drain_refused, K, Why}, At)
            end;
        {none, _} ->
            look(K, unit_input(K, {tick, Now + ?PACE}, At#{now := Now + ?PACE}));
        {_, _} ->
            answer(K, At)
    end.

look(K, #{slots := Slots, seq := Seq} = At) ->
    unit_input(K, {observed, slot_world:fact(Seq, maps:get(K, Slots))}, At#{seq := Seq + 1}).

answer(K, #{slots := Slots} = At) ->
    U = unit(K, At),
    Out = chryso_slot_life:out(chryso_slot_unit:life(U)),
    {Answer, S} = slot_world:answer(Out, owner(U), maps:get(K, Slots)),
    At1 = At#{slots := Slots#{K := S}},
    look(
        K,
        case Answer of
            none -> At1;
            _ -> unit_input(K, Answer, At1)
        end
    ).

%% One input to a unit through the engine's step.
unit_input(K, Input, #{units := Units} = At) ->
    {_Wake, Effects, U} = chryso_reconciler:step(chryso_slot_unit, Input, maps:get(K, Units)),
    Commands = [E || E <- Effects, element(1, E) =/= publish, element(1, E) =/= arm],
    check(
        [{{command_before_told, K, Commands}, told(U) orelse Commands =:= []}],
        At#{units := Units#{K := U}}
    ).

%% One input to the admitter, each tell it sends due in the spec's state.
due_in(Post) ->
    fun(Input, #{tells := Before} = At0) ->
        #{tells := After} = At = admitter_input(Input, At0),
        check(
            [{{told_undue, T}, spec_due(T, Post)} || T <- lists:nthtail(length(Before), After)], At
        )
    end.

admitter_input(Input, #{admitter := A0, kept := Kept0, tells := Tells} = At) ->
    {_Wake, Effects, A} = chryso_reconciler:step(chryso_pool_admit, Input, A0),
    Kept =
        case [T || {keep, T} <- Effects] of
            [] -> Kept0;
            [T | _] -> T
        end,
    At#{admitter := A, kept := Kept, tells := Tells ++ [E || {tell, _, _, _} = E <- Effects]}.

spec_due({tell, K, Seq, Want}, Post) ->
    case {maps:get(K, spec_table(Post)), maps:get(K, spec_rows(Post), none)} of
        {{Seq, Want}, #{applied := Applied}} -> Applied < Seq;
        {_, _} -> false
    end.

%% --- comparing with the spec's state ---------------------------------------------

judged(_Post, #{wrong := [_ | _] = Wrong}) ->
    {error, hd(Wrong)};
judged(Post, At) ->
    #{admitter := A} = At,
    Table = #{K => maps:get(K, chryso_pool_admit:table(A), none) || K <- ?SLOTS},
    Rows = #{K => abstract(R) || K := R <- chryso_pool_admit:rows(A)},
    Tally = chryso_pool_admit:tally(A),
    Differs =
        [
            {unit, K, erl_unit(K, At), spec_unit(K, Post)}
         || K <- ?SLOTS, erl_unit(K, At) =/= spec_unit(K, Post)
        ] ++
            [
                {page, K, erl_page(K, At), spec_page(K, Post)}
             || K <- ?SLOTS, erl_page(K, At) =/= spec_page(K, Post)
            ] ++
            [
                {generation, K, erl_order(K, At), spec_order(K, Post)}
             || K <- ?SLOTS, erl_order(K, At) =/= spec_order(K, Post)
            ] ++
            [{table, Table, spec_table(Post)} || Table =/= spec_table(Post)] ++
            [
                {rows, Rows, spec_rows(Post)}
             || not same_rows(Rows, spec_rows(Post))
            ] ++
            [{tally, Tally, spec_tally(Post)} || Tally =/= spec_tally(Post)],
    case Differs of
        [] -> {ok, At};
        [First | _] -> {error, First}
    end.

%% A unit as both sides show it. A quarantine number is zero or not.
erl_unit(K, At) ->
    U = unit(K, At),
    #{quarantines := Q} = chryso_slot_unit:row(U),
    #{
        inc => inc(U),
        told => told(U),
        applied => applied(U),
        phase => coarse(phase(U)),
        owner => owner(U),
        quarantined => Q > 0
    }.

spec_unit(K, #{<<"units">> := Units}) ->
    #{
        <<"inc">> := Inc,
        <<"told">> := Told,
        <<"applied">> := Applied,
        <<"phase">> := Phase,
        <<"owner">> := Owner,
        <<"quarantines">> := Q
    } = maps:get(K, Units),
    #{
        inc => Inc,
        told => Told,
        applied => Applied,
        phase => phase_of(Phase),
        owner => opt(Owner),
        quarantined => Q > 0
    }.

%% Root's holder, and the workload the identity names while Root holds it.
erl_page(K, #{slots := Slots}) ->
    S = maps:get(K, Slots),
    case {slot_world:state(S), S} of
        {{live, _}, #{identity := #{workload := W}}} -> {live, W};
        {{quarantined, _}, #{identity := #{workload := W}}} -> {quarantined, W};
        {{State, _}, _} when State =:= stopped; State =:= unset -> {stopped, none};
        {{State, _}, _} -> {State, none}
    end.

spec_page(K, Post) ->
    case page(K, Post) of
        #{held := stopped} -> {stopped, none};
        #{held := Held, named := W} -> {Held, W}
    end.

page(K, #{<<"pages">> := Pages}) ->
    #{<<"held">> := {variant, Held, _}, <<"gen">> := G, <<"named">> := Named} = maps:get(K, Pages),
    #{
        held =>
            case Held of
                <<"Stopped">> -> stopped;
                <<"Live">> -> live;
                <<"Quarantine">> -> quarantined
            end,
        gen => G,
        named => opt(Named)
    }.

%% An owner's generation against its page's, by order only.
erl_order(K, #{slots := Slots} = At) ->
    U = unit(K, At),
    {_, G} = slot_world:state(maps:get(K, Slots)),
    case owner(U) of
        none -> none;
        _ -> order(chryso_slot_life:generation(chryso_slot_unit:life(U)), G)
    end.

spec_order(K, #{<<"units">> := Units} = Post) ->
    #{<<"gen">> := G, <<"owner">> := Owner} = maps:get(K, Units),
    case opt(Owner) of
        none -> none;
        _ -> order(G, maps:get(gen, page(K, Post)))
    end.

order(A, B) when A < B -> below;
order(A, B) when A > B -> above;
order(_, _) -> level.

spec_table(#{<<"admitter">> := #{<<"learned">> := Learned}, <<"kept">> := Kept}) ->
    #{
        K =>
            case entry(maps:get(K, Learned)) of
                none -> entry(maps:get(K, Kept));
                E -> E
            end
     || K <- ?SLOTS
    }.

spec_rows(#{<<"admitter">> := #{<<"rows">> := Rows}}) ->
    #{K => row(#{<<"row">> => R}) || K := O <- Rows, R <- [opt(O)], R =/= none}.

spec_tally(#{<<"admitter">> := #{<<"poison">> := Poison}}) ->
    #{W => N || W := N <- Poison, N > 0}.

%% A row as the spec carries it. The admitter's copy holds the highest
%% number blamed, so its blame is left to the tally.
abstract(#{inc := Inc, applied := Applied, phase := Phase, owner := Owner, names := Names}) ->
    #{inc => Inc, applied => Applied, phase => coarse(Phase), owner => Owner, names => Names}.

with_blame(#{quarantines := Q} = Row) ->
    (abstract(Row))#{quarantined => Q > 0}.

row(#{<<"row">> := R}) ->
    #{
        <<"inc">> := Inc,
        <<"applied">> := Applied,
        <<"phase">> := Phase,
        <<"owner">> := Owner,
        <<"names">> := Names,
        <<"quarantines">> := Q
    } = R,
    #{
        inc => Inc,
        applied => Applied,
        phase => phase_of(Phase),
        owner => opt(Owner),
        names => opt(Names),
        quarantined => Q > 0
    }.

same_row(Mine, Spec) ->
    Mine =:= maps:remove(quarantined, Spec).

same_rows(Mine, Spec) ->
    maps:keys(Mine) =:= maps:keys(Spec) andalso
        lists:all(fun(K) -> same_row(maps:get(K, Mine), maps:get(K, Spec)) end, maps:keys(Mine)).

coarse(backoff) -> starting;
coarse(Phase) -> Phase.

phase_of({variant, <<"Unassigned">>, _}) -> unassigned;
phase_of({variant, <<"Starting">>, _}) -> starting;
phase_of({variant, <<"Ready">>, _}) -> ready;
phase_of({variant, <<"Draining">>, _}) -> draining;
phase_of({variant, <<"Stopping">>, _}) -> stopping;
phase_of({variant, <<"Quarantined">>, _}) -> quarantined.

opt({variant, <<"None">>, _}) -> none;
opt({variant, <<"Some">>, V}) -> V.

entry(Option) ->
    case opt(Option) of
        none -> none;
        #{<<"seq">> := Seq, <<"want">> := Want} -> {Seq, want(Want)}
    end.

want({variant, <<"Free">>, _}) -> free;
want({variant, <<"Bound">>, W}) -> {bound, W};
want({variant, <<"Release">>, W}) -> {release, W};
want({variant, <<"Reclaim">>, W}) -> {reclaim, W}.

kind(free) -> free;
kind({Kind, _}) -> Kind.

tell(#{<<"k">> := K, <<"seq">> := Seq, <<"want">> := Want}) ->
    {tell, K, Seq, want(Want)}.

intent({variant, <<"Assign">>, W}) -> {assign, W, 0};
intent({variant, <<"ReleaseW">>, W}) -> {release, W};
intent({variant, <<"ReclaimK">>, K}) -> {reclaim, K};
intent({variant, <<"Pardon">>, W}) -> {pardon, W}.

reply({variant, <<"Assigned">>, K}) -> {assigned, K};
reply({variant, <<"Released">>, K}) -> {released, K};
reply({variant, <<"Reclaimed">>, K}) -> {reclaimed, K};
reply({variant, <<"Pardoned">>, _}) -> pardoned;
reply({variant, <<"Poisoned">>, _}) -> poisoned;
reply({variant, <<"NoSlot">>, _}) -> no_slot;
reply({variant, <<"UnknownWorkload">>, _}) -> unknown_workload;
reply({variant, <<"NotReady">>, _}) -> not_ready;
reply({variant, <<"NotQuarantined">>, _}) -> not_quarantined;
reply({variant, <<"OverBudget">>, _}) -> budget.

class({Class, _}) -> Class;
class(Class) -> Class.

unit(K, #{units := Units}) -> maps:get(K, Units).

owner(U) -> chryso_slot_life:owner(chryso_slot_unit:life(U)).
phase(U) -> chryso_slot_life:phase(chryso_slot_unit:life(U)).
told(U) -> chryso_slot_unit:told(U).
applied(U) -> chryso_slot_unit:applied(U).
inc(U) -> maps:get(inc, chryso_slot_unit:row(U)).

seen(Tags, #{reached := Reached} = At) ->
    At#{reached := lists:usort(Tags ++ Reached)}.

check(Checks, At) ->
    lists:foldl(
        fun
            ({_Why, true}, Acc) -> Acc;
            ({Why, false}, Acc) -> wrong(Why, Acc)
        end,
        At,
        Checks
    ).

wrong(Why, #{wrong := Wrong} = At) ->
    At#{wrong := Wrong ++ [Why]}.
