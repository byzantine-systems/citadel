-module(prop_slot_status).
-moduledoc """
`chryso_slot_status`: each slot's newest row and view, in one process.

A run drives the real process: writers registered under the slots' names,
writers that lost the name, strangers, kills, normal ends and junk. After
every step `rows/0`, `views/0` and `routes/0` are held to a model of one
entry per slot. A write is read back by its own sender, and an end is
followed by the status's own `'DOWN'` (traced), so every comparison is
ordered.

- **Newest wins** rows of one slot order by incarnation then `n`: a repeat,
  a late row and a lower incarnation change nothing, in any arrival order.
- **One writer** a pid becomes a slot's writer by holding its name at its
  first row, and writes that entry until it is down or a newer incarnation
  replaced it: its last row, handled after it ended, counts. A pid with no
  entry and no name writes nothing.
- **Its own row** a writer's death removes the row it wrote and no other.
- **Vacated** a writer that ends `normal` under its own row saying
  `vacated` leaves that row; any other end, or any other row, removes it.
  The next incarnation's first row replaces it.
- **Absent** a slot with no row is in none of the three answers.
- **Routes** exactly the rows whose phase is `ready`, with their generation.
- **Junk** a malformed cast, an unknown slot, a stray message or an unknown
  call changes nothing.

| Planted defect | Caught by |
|---|---|
| the last row written wins | prop_newest_row_of_its_writer, prop_rows_of_one_writer_commute |
| rows ordered by `n` alone | prop_newest_row_of_its_writer |
| a row accepted from an unregistered pid | prop_newest_row_of_its_writer |
| a row kept after its process died | prop_newest_row_of_its_writer |
| one monitor per slot, the first writer's | prop_newest_row_of_its_writer |
| a slot with no row read as unassigned | prop_newest_row_of_its_writer, prop_rows_of_one_writer_commute |
| every row a route | prop_newest_row_of_its_writer, prop_rows_of_one_writer_commute |
| a row numbered by anything, not an integer | prop_newest_row_of_its_writer |
| a row naming another slot | prop_newest_row_of_its_writer |
| a vacated row dropped when its writer ends | prop_newest_row_of_its_writer (`ended_vacated`) |
| a vacated row kept whatever the end | prop_newest_row_of_its_writer (`killed_vacated`) |
| any row kept at a normal end | prop_newest_row_of_its_writer (`ended_not_vacated`) |
| the writer judged by its name at every row (W78) | prop_newest_row_of_its_writer (`last_words_kept`, `last_words_dropped`) |
| a first row taken from a writer already gone | prop_newest_row_of_its_writer (`last_words_unheard`, over an older vacated row) |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_newest_row_of_its_writer/0,
    prop_rows_of_one_writer_commute/0,
    prop_every_class_is_reached/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(NAMES, #{0 => prop_slot_status_a, 1 => prop_slot_status_b, 2 => prop_slot_status_c}).
-define(CLASSES, [
    first,
    newer,
    repeat,
    late,
    lower_incarnation,
    lost_the_name,
    lost_the_name_holding,
    stranger,
    another_slots_writer,
    died_with_its_row,
    died_after_a_newer_row,
    died_holding_the_row_unnamed,
    ended_vacated,
    ended_not_vacated,
    killed_vacated,
    replaced_a_vacated_row,
    last_words_kept,
    last_words_dropped,
    last_words_unheard,
    junk,
    routed
]).

%% Every law, step by step, against the model.
prop_newest_row_of_its_writer() ->
    numtests(
        300,
        ?FORALL(
            Actions,
            actions(),
            begin
                #{wrong := Wrong, seen := Seen} = run(Actions),
                ?WHENFAIL(
                    io:format("{step, got, wanted}~n~0p~n", [Wrong]),
                    aggregate(Seen, Wrong =:= [])
                )
            end
        )
    ).

%% Newest wins, on its own: one writer's rows in any order, repeats included,
%% leave what its rows in order leave, the highest.
prop_rows_of_one_writer_commute() ->
    ?FORALL(
        {K, Ns, Keys},
        ?LET(Ns, non_empty(list(range(1, 8))), {slot(), Ns, vector(length(Ns), integer())}),
        begin
            Shuffled = [N || {_, N} <- lists:sort(lists:zip(Keys, Ns))],
            Writes = fun(Order) -> [{boot, K, up} | [{publish, K, N} || N <- Order]] end,
            #{last := Any, wrong := W1} = run(Writes(Shuffled)),
            #{last := Sorted, wrong := W2} = run(Writes(lists:sort(Ns))),
            {Rows, _Views, _Routes} = Any,
            ?WHENFAIL(
                io:format("~0p~n~0p~n", [Any, Sorted]),
                Any =:= Sorted andalso W1 =:= [] andalso W2 =:= [] andalso
                    maps:keys(Rows) =:= [K] andalso
                    maps:get(n, maps:get(K, Rows)) =:= lists:max(Ns)
            )
        end
    ).

%% One batch from the run's own seed meets every class of step.
prop_every_class_is_reached() ->
    numtests(
        1,
        ?FORALL(
            Cases,
            vector(150, resize(40, actions())),
            begin
                Seen = lists:usort(lists:append([maps:get(seen, run(A)) || A <- Cases])),
                Missing = ?CLASSES -- Seen,
                ?WHENFAIL(io:format("missing ~0p~n", [Missing]), Missing =:= [])
            end
        )
    ).

%% --- a run ------------------------------------------------------------------------

run(Actions) ->
    ok = chryso_orphans:reap([chryso_slot_status | maps:values(?NAMES)]),
    {ok, Status} = chryso_slot_status:start_link(?NAMES),
    %% A status that crashes is a wrong answer, never this process's exit.
    unlink(Status),
    %% Only the status's `'DOWN'`s are traced: a kill waits for the one it sent.
    _ = erlang:trace_pattern(
        'receive', [{['_', '_', {'DOWN', '_', process, '_', '_'}], [], []}], []
    ),
    1 = erlang:trace(Status, true, ['receive']),
    S0 = #{
        status => Status,
        %% The writer holding each slot's name, and those that lost it.
        named => #{},
        unnamed => #{},
        incs => {100, 100},
        %% `K => {Pid, Row, View}`, and the pids that ever wrote.
        model => #{},
        wrote => [],
        last => {#{}, #{}, []},
        wrong => [],
        seen => []
    },
    try
        lists:foldl(fun step/2, S0, Actions)
    after
        _ = erlang:trace_pattern('receive', true, []),
        ok = chryso_orphans:reap([chryso_slot_status | maps:values(?NAMES)]),
        flush()
    end.

flush() ->
    receive
        {trace, _, _, _} -> flush()
    after 0 -> ok
    end.

step(_Action, #{wrong := [_ | _]} = S) ->
    S;
step({boot, K, Dir}, #{named := Named} = S) when not is_map_key(K, Named) ->
    {Inc, S1} = incarnation(Dir, S),
    W = writer(),
    true = register(maps:get(K, ?NAMES), W),
    S1#{named := Named#{K => {W, Inc}}};
step({boot, _K, _Dir}, S) ->
    S;
step({usurp, K, Dir}, #{named := Named, unnamed := Unnamed} = S) when is_map_key(K, Named) ->
    true = unregister(maps:get(K, ?NAMES)),
    Lost = maps:get(K, Unnamed, []) ++ [maps:get(K, Named)],
    step({boot, K, Dir}, S#{named := maps:remove(K, Named), unnamed := Unnamed#{K => Lost}});
step({publish, K, N}, #{named := Named, model := Model} = S) when is_map_key(K, Named) ->
    {W, Inc} = maps:get(K, Named),
    Class =
        case Model of
            #{K := {_, #{inc := Inc, n := N}, _}} -> repeat;
            #{K := {_, #{inc := Inc, n := N0}, _}} when N < N0 -> late;
            #{K := {_, #{inc := Inc0}, _}} when Inc < Inc0 -> lower_incarnation;
            #{K := _} -> newer;
            #{} -> first
        end,
    Takes = Class =:= first orelse Class =:= newer,
    Named1 =
        case {Takes, Model} of
            {true, #{K := {W0, #{vacated := true}, _}}} when W0 =/= W -> replaced_a_vacated_row;
            _ -> Class
        end,
    write(W, K, Inc, N, Takes, Named1, S);
step({lost_publish, K, N}, #{unnamed := Unnamed, model := Model} = S) when
    is_map_key(K, Unnamed)
->
    [{W, Inc} | _] = maps:get(K, Unnamed),
    %% Without the name it writes only the entry it already holds.
    {Takes, Class} =
        case Model of
            #{K := {W, #{n := N0}, _}} -> {N > N0, lost_the_name_holding};
            #{} -> {false, lost_the_name}
        end,
    write(W, K, Inc, N, Takes, Class, S);
step({stranger, K, N}, #{named := Named} = S) ->
    W = writer(),
    S1 = write(W, K, 1000, N, false, stranger, S),
    exit(W, kill),
    %% Another slot's writer is as much a stranger to this one.
    case [Other || K1 := Other <- Named, K1 =/= K] of
        [{W2, Inc} | _] -> write(W2, K, Inc + 500, N, false, another_slots_writer, S1);
        [] -> S1
    end;
step({kill, K}, #{named := Named} = S) when is_map_key(K, Named) ->
    {W, _Inc} = maps:get(K, Named),
    died(W, K, kill, S#{named := maps:remove(K, Named)});
step({finish, K}, #{named := Named} = S) when is_map_key(K, Named) ->
    {W, _Inc} = maps:get(K, Named),
    died(W, K, normal, S#{named := maps:remove(K, Named)});
step({last_words, K, N}, #{named := Named} = S) when is_map_key(K, Named) ->
    {W, Inc} = maps:get(K, Named),
    last_words(W, K, Inc, N, S#{named := maps:remove(K, Named)});
step({kill_lost, K}, #{unnamed := Unnamed} = S) when is_map_key(K, Unnamed) ->
    [{W, _Inc} | Rest] = maps:get(K, Unnamed),
    Unnamed1 =
        case Rest of
            [] -> maps:remove(K, Unnamed);
            _ -> Unnamed#{K := Rest}
        end,
    died(W, K, kill, S#{unnamed := Unnamed1});
step({junk, K, N}, #{status := Status, named := Named} = S) ->
    %% From the slot's own writer when it has one: its name passes, so only
    %% the shape of the cast refuses these.
    {Sender, Inc} =
        case Named of
            #{K := Writer} -> Writer;
            #{} -> {writer(), 2000}
        end,
    Row = row(K, Inc, N + 50),
    Got = ask(Sender, fun() ->
        Junk = [
            {publish, self(), K, maps:remove(inc, Row), view(Row)},
            {publish, self(), K, maps:remove(phase, Row), view(Row)},
            {publish, self(), K, Row#{n := later}, view(Row)},
            {publish, self(), K, Row#{inc := newest}, view(Row)},
            {publish, self(), K, Row#{slot := K + 1}, view(Row)},
            {publish, not_a_pid, K, Row, view(Row)},
            {publish, self(), 7, Row#{slot := 7}, view(Row)},
            {publish, self(), K, Row, not_a_view},
            nonsense
        ],
        lists:foreach(fun(Msg) -> gen_server:cast(Status, Msg) end, Junk),
        Status ! nonsense,
        Answer = gen_server:receive_response(gen_server:send_request(Status, nonsense), 5000),
        {Answer, observe()}
    end),
    _ = [exit(Sender, kill) || not is_map_key(K, Named)],
    {Answer, Last} = Got,
    check(junk, [{unknown_call, Answer, {reply, {error, bad_request}}}], S#{last := Last});
step(_Disabled, S) ->
    S.

incarnation(up, #{incs := {Low, High}} = S) -> {High + 1, S#{incs := {Low, High + 1}}};
incarnation(down, #{incs := {Low, High}} = S) -> {Low - 1, S#{incs := {Low - 1, High}}}.

%% One publish from `W`, read back by `W` itself.
write(W, K, Inc, N, Takes, Class, #{model := Model, wrote := Wrote} = S) ->
    Row = row(K, Inc, N),
    View = view(Row),
    Got = ask(W, fun() ->
        {Server, Msg} = chryso_slot_status:publication(K, Row, View),
        ok = gen_server:cast(Server, Msg),
        observe()
    end),
    S1 =
        case Takes of
            true -> S#{model := Model#{K => {W, Row, View}}, wrote := [W | Wrote]};
            false -> S
        end,
    check(Class, [], S1#{last := Got}).

%% `W` ends, killed or `normal`: the row it wrote goes, unless it ended
%% `normal` under a row saying `vacated`, and no other row moves.
died(W, K, How, #{status := Status, model := Model, wrote := Wrote} = S) ->
    Ref = monitor(process, W),
    case How of
        kill -> exit(W, kill);
        normal -> W ! finish
    end,
    receive
        {'DOWN', Ref, process, W, _} -> ok
    end,
    _ = [
        receive
            {trace, Status, 'receive', {'DOWN', _, process, W, _}} -> ok
        after 1000 -> no_down
        end
     || lists:member(W, Wrote)
    ],
    {Class, Model1} =
        case {How, Model} of
            {normal, #{K := {W, #{vacated := true}, _}}} ->
                {ended_vacated, Model};
            {_, #{K := {W, #{vacated := Vacated}, _}}} ->
                Named = whereis(maps:get(K, ?NAMES)) =/= undefined,
                {
                    case {How, Vacated, Named} of
                        {normal, false, _} -> ended_not_vacated;
                        {kill, true, _} -> killed_vacated;
                        {kill, false, true} -> died_holding_the_row_unnamed;
                        {kill, false, false} -> died_with_its_row
                    end,
                    maps:remove(K, Model)
                };
            {_, #{}} ->
                {[died_after_a_newer_row || lists:member(W, Wrote)], Model}
        end,
    check(Class, [], observed(S#{model := Model1})).

%% `W` publishes and ends `normal` while the status process is suspended,
%% so its row is handled after it is gone (W78). A writer that holds the
%% slot's entry is still its writer; one that holds none is a stranger.
last_words(W, K, Inc, N, #{status := Status, model := Model, wrote := Wrote} = S) ->
    Row = row(K, Inc, N),
    View = view(Row),
    ok = sys:suspend(Status),
    ok = ask(W, fun() ->
        {Server, Msg} = chryso_slot_status:publication(K, Row, View),
        gen_server:cast(Server, Msg)
    end),
    Ref = monitor(process, W),
    W ! finish,
    receive
        {'DOWN', Ref, process, W, _} -> ok
    end,
    ok = sys:resume(Status),
    _ = [
        receive
            {trace, Status, 'receive', {'DOWN', _, process, W, _}} -> ok
        after 1000 -> no_down
        end
     || lists:member(W, Wrote)
    ],
    {Class, Model1} =
        case Model of
            #{K := {W, #{n := N0} = Row0, View0}} ->
                {Last, LastView} =
                    case N > N0 of
                        true -> {Row, View};
                        false -> {Row0, View0}
                    end,
                case Last of
                    #{vacated := true} -> {last_words_kept, Model#{K := {W, Last, LastView}}};
                    #{vacated := false} -> {last_words_dropped, maps:remove(K, Model)}
                end;
            #{} ->
                {last_words_unheard, Model}
        end,
    check(Class, [], observed(S#{model := Model1})).

observed(S) ->
    S#{last := observe()}.

observe() ->
    {chryso_slot_status:rows(), chryso_slot_status:views(), chryso_slot_status:routes()}.

%% What the three answers must be, from the model alone.
check(Class, More, #{model := Model, last := Got, seen := Seen} = S) ->
    Want = {
        #{K => Row || K := {_, Row, _} <- Model},
        #{K => View || K := {_, _, View} <- Model},
        lists:sort([{K, G} || K := {_, #{phase := ready, gen := G}, _} <- Model])
    },
    {_, _, Routes} = Want,
    Wrong = [{Class, Got, Want} || Got =/= Want] ++ [{What, G, W} || {What, G, W} <- More, G =/= W],
    S#{wrong := Wrong, seen := [routed || Routes =/= []] ++ lists:flatten([Class]) ++ Seen}.

%% A row is a function of who numbered it, so one number is one row.
row(K, Inc, N) ->
    Phase = lists:nth(
        1 + erlang:phash2({K, Inc, N}, 6),
        [ready, ready, starting, unassigned, unassigned, unassigned]
    ),
    #{
        vacated => Phase =:= unassigned andalso erlang:phash2({vacated, K, Inc, N}, 3) > 0,
        slot => K,
        inc => Inc,
        n => N,
        told => true,
        applied => N,
        phase => Phase,
        owner => {workload, K},
        gen => Inc + N,
        names => none,
        quarantines => 0
    }.

view(#{phase := Phase, gen := G, n := N}) ->
    #{life => #{phase => Phase, gen => G, now => N * 10}, told => true, applied => N}.

%% --- writers ----------------------------------------------------------------------

writer() ->
    spawn(fun loop/0).

loop() ->
    receive
        {run, From, Ref, F} ->
            From ! {Ref, F()},
            loop();
        finish ->
            ok
    end.

ask(W, F) ->
    Ref = make_ref(),
    W ! {run, self(), Ref, F},
    receive
        {Ref, Answer} -> Answer
    after 5000 -> exit({writer_silent, W})
    end.

%% --- generators -------------------------------------------------------------------

slot() -> range(0, 2).

actions() ->
    ?SIZED(Size, resize(Size * 2, list(action()))).

action() ->
    frequency([
        {5, {boot, slot(), dir()}},
        {14, {publish, slot(), range(1, 6)}},
        {4, {usurp, slot(), dir()}},
        {5, {lost_publish, slot(), range(1, 9)}},
        {3, {stranger, slot(), range(1, 9)}},
        {3, {kill, slot()}},
        {4, {finish, slot()}},
        {4, {last_words, slot(), range(1, 9)}},
        {4, {kill_lost, slot()}},
        {1, {junk, slot(), range(1, 6)}}
    ]).

%% A new writer's incarnation is above every one so far, or below them all.
dir() -> frequency([{4, up}, {1, down}]).
