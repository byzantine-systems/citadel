-module(chryso_slot_unit).
-moduledoc """
One slot's lifecycle on its own: a `chryso_slot_life` behind a gate. The
admitter says which workload the slot is for (`{tell, Seq, Want}`), and the
unit says what the slot is doing (its row). `specs/fleet` names this `take`.

- **S2**: once told, its view and commands are the life's on the same inputs.
- **Q4**: it plans no command before it is first told.
- **R2**: a tell at or below the applied number changes nothing, so a tell
  taken twice is taken once.

Before its first readable read a unit knows nothing: it publishes no row
and takes no tell, so its slot stays absent, which is never free (W61).
After it, a row goes out with the unit's view whenever either changed, the
view's clock aside, and after every read.

A tell is applied when it takes effect, and is otherwise told again. A
release or a reclaim told to a unit that owns nothing, whose worker Root
still holds, makes it own the workload first. A quarantined unit applies a
release as ended: only a reclaim frees the slot. A `gone` slot applies any
tell, since nothing more can be done with it.

A unit is vacant once it was told, owns nothing, has no command out and
last read Root's row stopped. Its row then says `vacated`, and `done/1`
holds once that row went out: the engine ends the lifecycle there, and the
slot's tree with it. A new incarnation is never vacant before it is told.
`wanted/3` says when a slot left that way needs a lifecycle again.

The row's `quarantines` is Root's `lifetime` count at the quarantine that
ended this binding, 0 before: it only rises, so the admitter blames each
quarantine once. A row without the count blames nobody.

Laws in `prop_slot_unit`.
""".
-behaviour(chryso_reconciler).

-export([init/1, observe/2, event/2, plan/1, report/1, phase/1, kind/1, transitions/0, admit/2]).
-export([row/1, view/1, life/1, told/1, applied/1, done/1, wanted/3]).
-export_type([model/0, params/0, want/0, row/0, view/0]).

-doc "What the admitter wants of a slot.".
-type want() :: free | {bound, term()} | {release, term()} | {reclaim, term()}.

-doc "The slot, this incarnation's number and the lifecycle's settings.".
-type params() :: #{
    slot := non_neg_integer(), inc := non_neg_integer(), life := chryso_slot_life:config()
}.

-doc "What a unit publishes: `n` orders the rows of one incarnation.".
-type row() :: #{
    slot := non_neg_integer(),
    inc := non_neg_integer(),
    n := non_neg_integer(),
    told := boolean(),
    applied := non_neg_integer(),
    phase := chryso_slot_life:phase(),
    owner := none | term(),
    gen := non_neg_integer(),
    names := none | term(),
    quarantines := non_neg_integer(),
    %% Told, owning nothing, no command out, Root's row stopped.
    vacated := boolean()
}.

-doc "The unit.".
-opaque model() :: #{
    slot := non_neg_integer(),
    inc := non_neg_integer(),
    life := chryso_slot_life:life(),
    told := boolean(),
    applied := non_neg_integer(),
    %% Root and the identity were read at least once.
    read := boolean(),
    %% The workload the identity names while Root holds that commit.
    names := none | term(),
    quarantines := non_neg_integer(),
    n := non_neg_integer(),
    %% The row and the view less its clock, as last sent.
    published := none | {map(), map()},
    %% A read came in since the last row went out.
    scanned := boolean(),
    conds := chryso_cond:conds(),
    now := non_neg_integer()
}.

-doc "Build the unit from validated params.".
-spec init(term()) -> {ok, model()} | {error, {bad_config, atom()}}.
init(#{slot := K, inc := Inc, life := Config}) when
    is_integer(K), K >= 0, is_integer(Inc), Inc >= 0, is_map(Config)
->
    Life = chryso_slot_life:new(K, Config, 0),
    {ok, #{
        slot => K,
        inc => Inc,
        life => Life,
        told => false,
        applied => 0,
        read => false,
        names => none,
        quarantines => 0,
        n => 0,
        published => none,
        scanned => false,
        conds => ready_cond(Life, 0, chryso_cond:new()),
        now => 0
    }};
init(_) ->
    {error, {bad_config, slot}}.

-doc "Absorb a read of the slot: Root's row, the worker's page, the identity, the fence.".
-spec observe(term(), model()) -> model().
observe(#{root := Root, worker := Worker, fence := Fence} = Obs, M) when Fence =/= none ->
    Names =
        case Obs of
            #{identity := #{generation := G, workload := W}} ->
                case chryso_slot_fleet:adoptable(Root, G) of
                    true -> W;
                    false -> none
                end;
            #{} ->
                none
        end,
    feed({observed, #{root => Root, worker => Worker, fence => Fence}}, M#{
        names := Names, read := true, scanned := true
    });
observe(_Unreadable, M) ->
    feed({observed, #{root => unknown, worker => unknown, fence => none}}, M#{scanned := true}).

-doc "Absorb a tell, a tick, or an input for the life.".
-spec event(term(), model()) -> model().
event({tell, _Seq, _Want}, #{read := false} = M) ->
    M;
event({tell, Seq, _Want}, #{applied := Applied} = M) when not is_integer(Seq); Seq =< Applied ->
    M;
event({tell, Seq, Want}, #{life := Life} = M) ->
    take(chryso_slot_life:phase(Life), Seq, Want, M);
event({tick, Now}, #{now := Then} = M) ->
    feed({tick, Now}, M#{now := max(Now, Then)});
event(Input, M) ->
    feed(Input, M).

%% specs/fleet's `take`.
take(gone, Seq, _Want, M) ->
    applied(Seq, M);
take(unassigned, Seq, free, M) ->
    applied(Seq, M);
take(unassigned, Seq, {bound, W}, M) ->
    applied(Seq, own(W, M));
take(ready, Seq, {release, _W}, M) ->
    applied(Seq, feed(release, M));
take(quarantined, Seq, {release, _W}, M) ->
    %% Only a reclaim frees a quarantined slot, so the release has ended.
    applied(Seq, M);
take(unassigned, Seq, {release, W}, #{names := W} = M) when W =/= none ->
    %% Its worker still runs: owned first, so the drain has something to
    %% act on. Under a quarantined row it is quarantined at once.
    case own(W, M) of
        #{life := Life} = M1 ->
            case chryso_slot_life:phase(Life) of
                quarantined -> applied(Seq, M1);
                _ -> M1
            end
    end;
take(unassigned, Seq, {release, _W}, M) ->
    applied(Seq, M);
take(quarantined, Seq, {reclaim, _W}, M) ->
    applied(Seq, feed(reclaim, M));
take(unassigned, Seq, {reclaim, W}, #{life := Life} = M) ->
    case chryso_slot_life:view(Life) of
        #{root := #{state := quarantined}} ->
            %% Root holds a worker nobody owns here: owned, then reclaimed.
            #{life := Life1} = M1 = own(W, M),
            case chryso_slot_life:phase(Life1) of
                quarantined -> applied(Seq, feed(reclaim, M1));
                _ -> M1
            end;
        #{} ->
            applied(Seq, M)
    end;
take(_Phase, _Seq, _Want, M) ->
    %% Not yet: told again from a later row.
    M.

applied(Seq, M) ->
    M#{told := true, applied := Seq}.

own(W, M) ->
    feed({adopt, W}, M#{told := true, quarantines := 0}).

%% Absorbing never plans. The quarantine that ends a binding is numbered as
%% the life moves into it.
feed(Input, #{life := Life0, conds := Conds, quarantines := Q, now := Now0} = M) ->
    Life = chryso_slot_life:absorb(Input, Life0),
    #{now := Now1, root := Root} = chryso_slot_life:view(Life),
    Now = max(Now0, Now1),
    Entered =
        chryso_slot_life:phase(Life) =:= quarantined andalso
            chryso_slot_life:phase(Life0) =/= quarantined,
    Q1 =
        case {Entered, Root} of
            {true, #{lifetime := N}} when is_integer(N) -> max(Q, N);
            {_, _} -> Q
        end,
    M#{life := Life, quarantines := Q1, conds := ready_cond(Life, Now, Conds), now := Now}.

ready_cond(Life, Now, Conds) ->
    Phase = chryso_slot_life:phase(Life),
    {_, C} = chryso_cond:set(
        ready, Phase =:= ready, Phase, chryso_slot_life:generation(Life), Now, Conds
    ),
    C.

-doc """
The life's one command, once told, then `{publish, K, Row, View}` when the
row or the view less its clock changed, or a read came in since the last
one. No row before the first readable read.
""".
-spec plan(model()) -> {[term()], model()}.
plan(#{told := Told, life := Life0} = M0) ->
    {Commands, Life} =
        case Told of
            true -> chryso_slot_life:plan(Life0);
            false -> {[], Life0}
        end,
    M = M0#{life := Life},
    #{slot := K, n := N, published := Was, scanned := Scanned, read := Read} = M,
    Row = maps:remove(n, row(M)),
    #{life := Seen} = View = view(M),
    Shown = {Row, View#{life := maps:remove(now, Seen)}},
    case Read andalso (Scanned orelse Shown =/= Was) of
        true ->
            {Commands ++ [{publish, K, Row#{n => N + 1}, View}], M#{
                n := N + 1, published := Shown, scanned := false
            }};
        false ->
            {Commands, M}
    end.

-doc "The slot's `ready` condition, and when to run next.".
-spec report(model()) -> #{conditions := map(), wake := chryso_wake:wake()}.
report(#{slot := K, conds := Conds, life := Life} = M) ->
    Timers = [chryso_wake:at(At, retry) || At <- [chryso_slot_life:wake(Life)], At =/= none],
    Pending = [chryso_wake:wait() || phase(M) =:= in_flight],
    #{conditions => #{K => Conds}, wake => chryso_wake:all(Pending ++ Timers)}.

-doc "`in_flight` while the life has a command out.".
-spec phase(model()) -> chryso_reconciler:phase().
phase(#{life := Life}) ->
    case chryso_slot_life:out(Life) of
        none -> idle;
        _ -> in_flight
    end.

-doc "The table column of an input.".
-spec kind(term()) -> chryso_reconciler:kind().
kind({observed, _}) -> observed;
kind({tick, _}) -> tick;
kind({tell, _, _}) -> intent;
kind({drain_complete, _}) -> intent;
kind({hung, _}) -> intent;
kind({deadline, _}) -> deadline;
kind(_) -> reply.

-doc "Every allowed `{Phase, Kind, Phase}` move: any input may start or end a command.".
-spec transitions() ->
    [{chryso_reconciler:phase(), chryso_reconciler:kind(), chryso_reconciler:phase()}].
transitions() ->
    [
        {From, K, To}
     || From <- [idle, in_flight],
        K <- [observed, tick, intent, reply, deadline],
        To <- [idle, in_flight]
    ].

-doc """
What the slot admits for itself: the dispatcher's word that its drain gate
opened, and the operator's that its worker hangs. Neither changes whose the
slot is.
""".
-spec admit(term(), model()) -> {ok, term(), [term()]} | {error, atom()}.
admit({drain_complete, G}, #{life := Life}) ->
    case {chryso_slot_life:phase(Life), chryso_slot_life:generation(Life)} of
        {draining, G} -> {ok, ok, [{drain_complete, G}]};
        _ -> {error, not_draining}
    end;
admit({hung, G}, #{life := Life}) ->
    case {chryso_slot_life:phase(Life), chryso_slot_life:generation(Life)} of
        {ready, G} -> {ok, ok, [{hung, G}]};
        _ -> {error, not_ready}
    end;
admit(_Intent, _M) ->
    {error, bad_intent}.

-doc "The row as it stands, numbered as the last one published.".
-spec row(model()) -> row().
row(#{slot := K, inc := Inc, n := N, told := Told, applied := Applied, life := Life} = M) ->
    #{names := Names, quarantines := Q} = M,
    #{
        slot => K,
        inc => Inc,
        n => N,
        told => Told,
        applied => Applied,
        phase => chryso_slot_life:phase(Life),
        owner => chryso_slot_life:owner(Life),
        gen => chryso_slot_life:generation(Life),
        names => Names,
        quarantines => Q,
        vacated => vacant(M)
    }.

%% Root's row as last read: a slot never started reads `unset`.
vacant(#{told := true, read := true, life := Life}) ->
    chryso_slot_life:phase(Life) =:= unassigned andalso
        chryso_slot_life:out(Life) =:= none andalso
        case chryso_slot_life:view(Life) of
            #{root := #{state := State}} -> State =:= stopped orelse State =:= unset;
            #{} -> false
        end;
vacant(_M) ->
    false.

-doc """
Whether the lifecycle may end: the row last published says `vacated`, and
nothing moved since. The engine asks after performing each plan.
""".
-spec done(model()) -> boolean().
done(#{published := {#{vacated := true}, _View}} = M) ->
    vacant(M);
done(_M) ->
    false.

-doc """
Whether a slot with no lifecycle running needs one, from its last row, the
table's number for it and Root's row state. It does not only when the row
says `vacated`, the table has not moved past it and Root still shows the
slot stopped.
""".
-spec wanted(row() | none, non_neg_integer() | none, atom()) -> boolean().
wanted(#{vacated := true, applied := Applied}, Seq, Root) ->
    not ((Seq =:= none orelse Seq =< Applied) andalso (Root =:= stopped orelse Root =:= unset));
wanted(_Row, _Seq, _Root) ->
    true.

-doc "The life's view with the gate: the one observation of a unit.".
-type view() :: #{life := chryso_slot_life:view(), told := boolean(), applied := non_neg_integer()}.

-doc "The one observation, for laws and status.".
-spec view(model()) -> view().
view(#{life := Life, told := Told, applied := Applied}) ->
    #{life => chryso_slot_life:view(Life), told => Told, applied => Applied}.

-doc "The lifecycle behind the gate.".
-spec life(model()) -> chryso_slot_life:life().
life(#{life := Life}) -> Life.

-doc "Whether the unit was told in this incarnation.".
-spec told(model()) -> boolean().
told(#{told := Told}) -> Told.

-doc "The number of the last tell applied.".
-spec applied(model()) -> non_neg_integer().
applied(#{applied := Applied}) -> Applied.
