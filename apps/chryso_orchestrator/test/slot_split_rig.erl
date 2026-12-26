-module(slot_split_rig).
-moduledoc """
The split's processes over the fake pool, for the adapters' tests: the pool
port, the Root port over `pool_root_bridge` and `chryso_slot_status`, with a
lifecycle per slot and the admitter started on request, bare (`admitter/0`)
or through `chryso_pool_fleet` (`fleet/0,1`). Root holds every slot stopped
at the start. Nothing is linked to the caller.

`operator/0,1,2` stands in for the keeper and the operator: it starts a
vacated slot's lifecycle again, one incarnation up, once the slot is wanted
(`chryso_slot_unit:wanted/3`), at every tick (20 ms) and scan. A slot with no row is a crash and left to the
test.
""".

-export([
    start/0,
    stop/1,
    unit/2, unit/3,
    admitter/0,
    fleet/0, fleet/1,
    operator/0, operator/1, operator/2
]).
-export([config/0, classes/0]).
-export([until/1, kill/1, row/1, view/1, table/0, settled/0, heard/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).
-define(ADMITTER, chryso_pool_fleet).
-define(OPERATOR, chryso_pool_operator).

classes() -> maps:get(classes, ?LAYOUT).

config() ->
    (pool_test_config:base({2, 1, 6}))#{
        start_deadline_ms => 2000,
        %% No dispatcher runs here: a faulted slot goes on at the deadline.
        settle_deadline_ms => 300,
        resync_ms => 20,
        backoff => #{
            first_ms => 20,
            cap_ms => 200,
            jitter => equal,
            clear_ms => infinity,
            budget => 5,
            window_ms => 60000,
            reset_on_success => false,
            seed => 1
        }
    }.

%% Whatever a test that raised left registered goes first.
start() ->
    ok = reap(),
    persistent_term:put({pool_root_bridge, child_base}, 6),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    {ok, Port} = chryso_pool_port:start_link(chryso_fake_pool, ?LAYOUT),
    {ok, Root} = chryso_root_port:start_link(pool_root_bridge),
    {ok, Status} = chryso_slot_status:start_link(#{K => chryso_slots:life(K) || K <- slots()}),
    [unlink(P) || P <- [Port, Root, Status]],
    ok = until(fun chryso_fake_pool:held/0),
    [ok = chryso_fake_pool:stop_row(K) || K <- slots()],
    [Status, Root, Port].

stop(_Pids) -> reap().

reap() ->
    Lives = [chryso_slots:life(K) || K <- slots()],
    ok = chryso_orphans:reap(
        [?OPERATOR, ?ADMITTER | Lives] ++
            [chryso_slot_status, chryso_root_port, chryso_pool_port, chryso_fake_pool]
    ),
    pool_test_config:forget().

slots() -> lists:seq(0, length(classes()) - 1).

%% Slot `K`'s lifecycle at incarnation `Inc`.
unit(K, Inc) ->
    unit(K, Inc, config()).

unit(K, Inc, Config) ->
    {ok, Pid} = chryso_controller:start_link(
        chryso_slots:life(K), chryso_slots:unit_spec(Config, K, Inc)
    ),
    unlink(Pid),
    Pid.

admitter() ->
    {ok, Pid} = chryso_controller:start_link(?ADMITTER, chryso_slots:admit_spec(config())),
    unlink(Pid),
    Pid.

%% The admitter through its own module.
fleet() ->
    fleet(chryso_slots:admit_spec(config())).

fleet(Spec) ->
    {ok, Pid} = chryso_pool_fleet:start_link(Spec),
    unlink(Pid),
    Pid.

operator() ->
    operator(config()).

operator(Config) ->
    operator(Config, 20).

operator(Config, TickMs) ->
    Self = self(),
    Pid = spawn(fun() ->
        true = register(?OPERATOR, self()),
        Self ! {up, self()},
        operate(Config, TickMs)
    end),
    receive
        {up, Pid} -> Pid
    end.

operate(Config, TickMs) ->
    receive
        {'$gen_call', From, scan} ->
            ok = start_wanted(Config),
            gen:reply(From, ok)
    after TickMs ->
        ok = start_wanted(Config)
    end,
    operate(Config, TickMs).

start_wanted(Config) ->
    Rows = chryso_slot_status:rows(),
    Vacated = [{K, R} || is_map(Rows), {K, #{vacated := true} = R} <- maps:to_list(Rows)],
    Roots = roots(Vacated),
    Table = chryso_slots:table(),
    lists:foreach(
        fun({K, #{inc := Inc} = Row}) ->
            Seq =
                case Table of
                    #{K := {N, _}} -> N;
                    #{} -> none
                end,
            Wanted = chryso_slot_unit:wanted(Row, Seq, maps:get(K, Roots, unknown)),
            _ = [
                unit(K, Inc + 1, Config)
             || Wanted, whereis(chryso_slots:life(K)) =:= undefined
            ]
        end,
        Vacated
    ).

roots([]) ->
    #{};
roots(_) ->
    {Port, Request} = chryso_pool_port:snapshot_request(),
    #{slots := Slots} = gen_server:call(Port, Request),
    #{K => State || #{slot := K, root := #{state := State}} <- Slots}.

%% The admitter's table, from its model.
table() ->
    chryso_pool_admit:table(chryso_controller:model(?ADMITTER, 5000)).

%% Every slot's lifecycle has applied the admitter's entry, and the admitter
%% has read the rows that say so.
settled() ->
    ok = until(fun() ->
        ok = chryso_controller:scan(?ADMITTER, 5000),
        M = chryso_controller:model(?ADMITTER, 5000),
        Rows = chryso_pool_admit:rows(M),
        Table = chryso_pool_admit:table(M),
        map_size(Table) =:= length(slots()) andalso
            lists:all(
                fun({K, {Seq, _}}) ->
                    case Rows of
                        #{K := #{applied := Seq}} -> true;
                        #{} -> false
                    end
                end,
                maps:to_list(Table)
            )
    end).

%% Every running lifecycle's published row has applied an entry, so the
%% next reading shows the lowest slot of a class free (W69). The admitter is
%% not asked.
heard() ->
    until(fun() ->
        lists:all(
            fun(K) ->
                case {whereis(chryso_slots:life(K)), row(K)} of
                    {undefined, _} -> true;
                    {_, #{applied := A}} -> A >= 1;
                    {_, none} -> false
                end
            end,
            slots()
        )
    end).

row(K) ->
    case chryso_slot_status:rows() of
        #{K := Row} -> Row;
        _ -> none
    end.

view(K) ->
    case chryso_slot_status:views() of
        #{K := View} -> View;
        _ -> none
    end.

kill(undefined) ->
    ok;
kill(P) ->
    Ref = monitor(process, P),
    exit(P, kill),
    receive
        {'DOWN', Ref, process, P, _} -> ok
    end.

until(F) -> until(F, 400).
until(_F, 0) ->
    timeout;
until(F, N) ->
    case F() of
        true ->
            ok;
        _ ->
            timer:sleep(10),
            until(F, N - 1)
    end.
