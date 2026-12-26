-module(prop_pool_vacate).
-moduledoc """
Trees on demand, over the whole pool on the fake device: random programs of
assigns, releases, crashes and strays, each step settled and held to a model
of who owns each slot.

- **V1 a wanted slot runs**: an owned slot comes to ready with its tree, its
  lifecycle and its liveness controller, and a slot Root runs for nobody
  (`stray`) gets a tree that stops it, each within the settle bound.
- **V2 a vacate is no crash**: a free slot ends with none of the three and
  Root's row stopped. The keeper holds a crash only for a slot whose tree
  was killed, and the pool's own processes are the ones before the step.
- **V3 a vacated slot is free**: it reads `unassigned` with no owner in
  `fleet/0`, a reading of the port or not.
- **V4 an assign that races a vacate is served**: placed at once, on a free
  slot of its class, and ready within the bound.
- **V5 a crash is no vacate**: a killed lifecycle or tree of an owned slot
  comes back, and one killed as it vacates still leaves the slot free.

What tells a vacate from a crash is held in `chryso_slot_keeper_tests`.

| Planted defect | Caught by |
|---|---|
| a vacated end counted as a crash | both properties (V2) |
| a vacated row judged by what the keeper had seen (W80) | both properties (V2) |
| any row forgives an end | prop_the_trees_follow_the_owners (V2) |
| any vacated row taken as this tree's | not here: `chryso_slot_keeper_tests` |
| `wanted` without the admitter's table | both properties (V1, V4) |
| `wanted` without Root's row | both properties (V1) |
| a slot with no row not wanted | both properties (V5) |
| every slot always wanted | both properties (V2) |
| the lifecycle not `significant`, or a tree with no `auto_shutdown` | both properties (V1, V2) |
| the lifecycle `temporary` | both properties (V5) |
| the vacated row dropped at the lifecycle's end | both properties (V3) |
| the last row refused once its writer is gone (W78) | both properties (V3) |
""".
-include_lib("proper/include/proper.hrl").

-export([prop_the_trees_follow_the_owners/0, prop_every_step_is_reached/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(SLOTS, [0, 1, 2]).
-define(OWN, [
    chryso_pool_port,
    chryso_slot_status,
    chryso_slot_tree_sup,
    chryso_pool_fleet,
    chryso_dispatch,
    chryso_slot_keeper,
    chryso_pool_operator
]).
-define(STEPS, [
    assign, refused, release, race, kill_life, kill_tree, kill_vacating, stray, kill_own
]).

prop_the_trees_follow_the_owners() ->
    proper:numtests(
        40,
        ?FORALL(
            Cmds,
            commands(),
            begin
                {Seen, Wrong} = run(Cmds),
                ?WHENFAIL(
                    io:format("commands ~0p~nwrong ~0p~n", [Cmds, Wrong]),
                    aggregate(Seen, Wrong =:= [])
                )
            end
        )
    ).

%% One program that takes every step.
prop_every_step_is_reached() ->
    proper:numtests(
        1,
        ?FORALL(
            Delay,
            range(0, 20),
            begin
                {Seen, Wrong} = run([
                    {assign, 0},
                    {assign, 1},
                    {assign, 1},
                    {race, 1, Delay},
                    {kill, life, 2},
                    {kill, tree, 0},
                    {stray, 1},
                    {own, chryso_pool_fleet},
                    {kill_vacating, 0, Delay},
                    {release, 0}
                ]),
                Missing = ?STEPS -- Seen,
                ?WHENFAIL(
                    io:format("missing ~0p~nwrong ~0p~n", [Missing, Wrong]),
                    Missing =:= [] andalso Wrong =:= []
                )
            end
        )
    ).

%% --- generators -------------------------------------------------------------------

%% `N` in a release, a race or a kill picks among the slots the model allows,
%% so a shrunk program still means something. Kills stay under every
%% intensity: two of one kind in a program.
commands() ->
    ?LET(N, range(3, 10), ?LET(Cmds, vector(N, command()), spared(Cmds, #{}))).

command() ->
    frequency([
        {6, {assign, elements([0, 0, 1])}},
        {3, {release, range(0, 2)}},
        {4, {race, range(0, 2), range(0, 40)}},
        {3, {kill, elements([life, tree]), range(0, 2)}},
        {3, {kill_vacating, range(0, 2), range(0, 20)}},
        {2, {stray, range(0, 2)}},
        {1, {own, elements(?OWN)}}
    ]).

spared([], _Taken) ->
    [];
spared([Cmd | Rest], Taken) ->
    Kind = element(1, Cmd),
    case {lists:member(Kind, [kill, kill_vacating, own]), maps:get(Kind, Taken, 0)} of
        {true, 2} -> spared(Rest, Taken);
        {true, N} -> [Cmd | spared(Rest, Taken#{Kind => N + 1})];
        {false, _} -> [Cmd | spared(Rest, Taken)]
    end.

%% --- the run ----------------------------------------------------------------------

%% The steps taken, and the first step after which the pool differs from the
%% model.
run(Cmds) ->
    try
        ok = pool_rig:start(),
        S0 = #{owners => #{}, next => 1, charged => [], seen => [], wrong => []},
        #{seen := Seen, wrong := Wrong} = lists:foldl(
            fun step/2, settled(start, own(), [], S0), Cmds
        ),
        {Seen, Wrong}
    after
        pool_rig:stop()
    end.

step(_Cmd, #{wrong := [_ | _]} = S) ->
    S;
step({assign, Class}, #{owners := Owners} = S) ->
    Kept = own(),
    {W, S1} = workload(S),
    Reply = chryso_slots:assign(W, Class),
    case {free(Class, Owners), Reply} of
        {[], {error, no_slot}} ->
            settled(refused, Kept, [], S1);
        {Free, Reply} ->
            placed(assign, Kept, Free, Reply, W, S1)
    end;
step({release, N}, S) ->
    owned(N, S, fun(K, W, #{owners := Owners} = S1) ->
        Kept = own(),
        Reply = chryso_slots:release(W),
        settled(release, Kept, [{release, Reply} || Reply =/= {released, K}], S1#{
            owners := maps:remove(K, Owners)
        })
    end);
%% Released, and assigned again `Delay` ms after it first reads free: before,
%% while or after its lifecycle ends.
step({race, N, Delay}, S) ->
    owned(N, S, fun(K, W, #{owners := Owners} = S1) ->
        Kept = own(),
        {released, K} = chryso_slots:release(W),
        Free = pool_rig:until(fun() -> pool_rig:phase(K) =:= unassigned end),
        timer:sleep(Delay),
        {W2, S2} = workload(S1),
        Class = class(K),
        Reply = chryso_slots:assign(W2, Class),
        Left = maps:remove(K, Owners),
        S3 = placed(race, Kept, free(Class, Left), Reply, W2, S2#{owners := Left}),
        S3#{wrong := [{never_free, K} || Free =/= ok] ++ maps:get(wrong, S3)}
    end);
step({kill, Kind, N}, S) ->
    owned(N, S, fun(K, _W, #{charged := Charged} = S1) ->
        Kept = own(),
        {Name, Class, Charged1} =
            case Kind of
                life -> {chryso_slots:life(K), kill_life, Charged};
                tree -> {chryso_slots:tree(K), kill_tree, lists:usort([K | Charged])}
            end,
        Old = whereis(chryso_slots:life(K)),
        pool_rig:kill(whereis(Name)),
        Renewed = pool_rig:until(fun() ->
            New = whereis(chryso_slots:life(K)),
            is_pid(New) andalso New =/= Old
        end),
        settled(Class, Kept, [{not_renewed, K} || Renewed =/= ok], S1#{charged := Charged1})
    end);
%% The lifecycle killed as its slot comes free: it may have ended already.
step({kill_vacating, N, Delay}, S) ->
    owned(N, S, fun(K, W, #{owners := Owners} = S1) ->
        Kept = own(),
        {released, K} = chryso_slots:release(W),
        _ = pool_rig:until(fun() -> pool_rig:phase(K) =:= unassigned end),
        timer:sleep(Delay),
        slot_split_rig:kill(whereis(chryso_slots:life(K))),
        settled(kill_vacating, Kept, [], S1#{owners := maps:remove(K, Owners)})
    end);
%% Root runs a free slot under an identity somebody else committed.
step({stray, N}, #{owners := Owners} = S) ->
    case [K || K <- ?SLOTS, not is_map_key(K, Owners)] of
        [] ->
            S;
        Free ->
            K = lists:nth(1 + N rem length(Free), Free),
            Kept = own(),
            G = 10 + generation(K),
            {Port, Commit} = chryso_pool_port:commit_request(K, G, 99),
            ok = gen_server:call(Port, Commit),
            ok = chryso_fake_pool:start(K, G),
            settled(stray, Kept, [], S)
    end;
%% A crash of the pool's own is `prop_pool_restart`'s: here only the slots
%% are judged after it. A new keeper holds no crash.
step({own, Name}, S) ->
    pool_rig:kill(whereis(Name)),
    ok = pool_rig:until(fun() -> lists:all(fun(P) -> is_pid(P) end, own()) end),
    settled(kill_own, any, [], S#{charged := forgets(Name, maps:get(charged, S))}).

%% A keeper, or anything it restarts after, starts with no crash held.
forgets(chryso_pool_operator, Charged) -> Charged;
forgets(_Before, _Charged) -> [].

placed(Class, Kept, Free, {assigned, K} = Reply, W, #{owners := Owners} = S) ->
    settled(Class, Kept, [{placed, Reply, Free} || not lists:member(K, Free)], S#{
        owners := Owners#{K => W}
    });
placed(Class, _Kept, Free, Reply, _W, #{wrong := Wrong} = S) ->
    S#{wrong := [{Class, Reply, Free} | Wrong]}.

owned(N, #{owners := Owners} = S, Step) ->
    case lists:sort(maps:to_list(Owners)) of
        [] ->
            S;
        Owned ->
            {K, W} = lists:nth(1 + N rem length(Owned), Owned),
            Step(K, W, S)
    end.

workload(#{next := W} = S) -> {W, S#{next := W + 1}}.

class(2) -> 1;
class(_) -> 0.

free(Class, Owners) ->
    [K || K <- ?SLOTS, class(K) =:= Class, not is_map_key(K, Owners)].

%% --- the laws ---------------------------------------------------------------------

%% Wait for the pool to agree with the model, then read it once more.
settled(Class, Kept, More, #{owners := Owners, charged := Charged, seen := Seen} = S) ->
    _ = pool_rig:until(fun() -> differs(Owners, Charged) =:= [] end),
    Moved = [{own, Kept, Now} || Kept =/= any, Now <- [own()], Now =/= Kept],
    Wrong = More ++ Moved ++ differs(Owners, Charged),
    S#{seen := [Class | Seen], wrong := [{Class, Wrong} || Wrong =/= []]}.

differs(Owners, Charged) ->
    Fleet =
        case chryso_slots:fleet() of
            unknown -> #{};
            Views -> Views
        end,
    [
        {K, Got, Want}
     || K <- ?SLOTS,
        {Got, Want} <- [{slot(K, Fleet), wanted(K, Owners)}],
        Got =/= Want
    ] ++ [{charged, C, Charged} || C <- [charged()], C =/= Charged].

wanted(K, Owners) ->
    case Owners of
        #{K := W} -> {ready, W, live, [true, true, true]};
        #{} -> {unassigned, none, idle, [false, false, false]}
    end.

%% A slot's phase and owner, whether Root runs it, and which of its three
%% processes are there.
slot(K, Fleet) ->
    {Phase, Owner} =
        case Fleet of
            #{K := #{phase := P, owner := W}} -> {P, W};
            #{} -> {absent, absent}
        end,
    Names = [chryso_slots:tree(K), chryso_slots:life(K), chryso_slots:name(K)],
    {Phase, Owner, running(K), [is_pid(whereis(N)) || N <- Names]}.

running(K) ->
    case root(K) of
        #{state := live} -> live;
        #{} -> idle;
        unknown -> unknown
    end.

generation(K) ->
    #{slot_generation := G} = root(K),
    G.

root(K) ->
    {Port, Request} = chryso_pool_port:snapshot_request(),
    case whereis(Port) of
        undefined ->
            unknown;
        Pid ->
            case gen_server:receive_response(gen_server:send_request(Pid, Request), 2000) of
                {reply, #{slots := Slots}} ->
                    [Root] = [R || #{slot := S, root := R} <- Slots, S =:= K],
                    Root;
                _ ->
                    unknown
            end
    end.

%% The slots the keeper holds a crash for.
charged() ->
    case whereis(chryso_slot_keeper) of
        undefined ->
            unknown;
        Keeper ->
            case gen_server:receive_response(gen_server:send_request(Keeper, read), 5000) of
                {reply, #{windows := Windows}} -> lists:sort([K || K := [_ | _] <- Windows]);
                _ -> unknown
            end
    end.

own() -> [whereis(Name) || Name <- ?OWN].
