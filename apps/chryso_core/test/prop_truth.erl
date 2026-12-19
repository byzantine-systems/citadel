-module(prop_truth).
-moduledoc """
Laws of `chryso_truth`. The domain is three values, so each law draws from
all of it 1000 times. The reference is the order `false < unknown < true`
as ranks 0, 1, 2 (meet is `min`, join is `max`, negation is `2 - N`), which
shares no clause with the module.

| Planted defect | Caught by |
|---|---|
| `conj(unknown, false)` is `unknown` | prop_conj_is_the_meet |
| `disj(unknown, true)` is `unknown` | prop_disj_is_the_join |
| `neg(unknown)` is `false` | prop_neg_reverses_the_order |
| `all([])` is `unknown` | prop_all_folds_conj |
| `then/2` written as `conj/2` | prop_then_waits_for_its_first_fact |
| `possible(unknown)` is `false` | prop_certain_and_possible_are_the_bounds |
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([
    prop_conj_is_the_meet/0,
    prop_disj_is_the_join/0,
    prop_neg_reverses_the_order/0,
    prop_booleans_are_unchanged/0,
    prop_all_folds_conj/0,
    prop_then_waits_for_its_first_fact/0,
    prop_certain_and_possible_are_the_bounds/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(RUNS, 1000).

%% --- laws -----------------------------------------------------------------

%% T1: conj is the meet, so it is commutative, associative and idempotent,
%% with `true` its identity and `false` its absorber.
prop_conj_is_the_meet() ->
    numtests(
        ?RUNS,
        ?FORALL(
            {A, B, C},
            {truth(), truth(), truth()},
            conjunction([
                {meet, equal(value(min(rank(A), rank(B))), chryso_truth:conj(A, B))},
                {commutes, equal(chryso_truth:conj(A, B), chryso_truth:conj(B, A))},
                {associates,
                    equal(
                        chryso_truth:conj(A, chryso_truth:conj(B, C)),
                        chryso_truth:conj(chryso_truth:conj(A, B), C)
                    )},
                {idempotent, equal(A, chryso_truth:conj(A, A))},
                {identity, equal(A, chryso_truth:conj(true, A))},
                {absorber, equal(false, chryso_truth:conj(A, false))}
            ])
        )
    ).

%% T1: disj is the join, with `false` its identity and `true` its absorber,
%% and each absorbs the other.
prop_disj_is_the_join() ->
    numtests(
        ?RUNS,
        ?FORALL(
            {A, B, C},
            {truth(), truth(), truth()},
            conjunction([
                {join, equal(value(max(rank(A), rank(B))), chryso_truth:disj(A, B))},
                {commutes, equal(chryso_truth:disj(A, B), chryso_truth:disj(B, A))},
                {associates,
                    equal(
                        chryso_truth:disj(A, chryso_truth:disj(B, C)),
                        chryso_truth:disj(chryso_truth:disj(A, B), C)
                    )},
                {identity, equal(A, chryso_truth:disj(false, A))},
                {absorber, equal(true, chryso_truth:disj(A, true))},
                {absorption, equal(A, chryso_truth:conj(A, chryso_truth:disj(A, B)))},
                {distributes,
                    equal(
                        chryso_truth:conj(A, chryso_truth:disj(B, C)),
                        chryso_truth:disj(chryso_truth:conj(A, B), chryso_truth:conj(A, C))
                    )}
            ])
        )
    ).

%% T2: neg reverses the order, so it is an involution and De Morgan holds.
prop_neg_reverses_the_order() ->
    numtests(
        ?RUNS,
        ?FORALL(
            {A, B},
            {truth(), truth()},
            conjunction([
                {reverses, equal(value(2 - rank(A)), chryso_truth:neg(A))},
                {involution, equal(A, chryso_truth:neg(chryso_truth:neg(A)))},
                {de_morgan,
                    equal(
                        chryso_truth:neg(chryso_truth:conj(A, B)),
                        chryso_truth:disj(chryso_truth:neg(A), chryso_truth:neg(B))
                    )}
            ])
        )
    ).

%% T3: on booleans the three are `andalso`, `orelse` and `not`.
prop_booleans_are_unchanged() ->
    ?FORALL(
        {A, B},
        {boolean(), boolean()},
        conjunction([
            {conj, equal(A andalso B, chryso_truth:conj(A, B))},
            {disj, equal(A orelse B, chryso_truth:disj(A, B))},
            {neg, equal(not A, chryso_truth:neg(A))},
            {then, equal(A andalso B, chryso_truth:then(A, B))}
        ])
    ).

%% T4: all folds conj from `true`, so it maps `++` to conj and an empty list
%% to `true`. The reference is the lowest rank present.
prop_all_folds_conj() ->
    ?FORALL(
        {Xs, Ys},
        {list(mostly_true()), list(mostly_true())},
        collect(
            {length(Xs) =:= 0, chryso_truth:all(Xs)},
            conjunction([
                {lowest, equal(value(lists:min([2 | [rank(X) || X <- Xs]])), chryso_truth:all(Xs))},
                {append,
                    equal(
                        chryso_truth:conj(chryso_truth:all(Xs), chryso_truth:all(Ys)),
                        chryso_truth:all(Xs ++ Ys)
                    )},
                {empty, equal(true, chryso_truth:all([]))}
            ])
        )
    ).

%% T5: then judges its second fact only once the first is `true`. It is
%% associative with identity `true`, is true only when its first fact is,
%% agrees with conj wherever it is known, and is not conj.
prop_then_waits_for_its_first_fact() ->
    numtests(
        ?RUNS,
        ?FORALL(
            {A, B, C},
            {truth(), truth(), truth()},
            begin
                Then = chryso_truth:then(A, B),
                Want =
                    case A of
                        true -> B;
                        _ -> A
                    end,
                collect(
                    {then, Then, conj, chryso_truth:conj(A, B)},
                    conjunction([
                        {waits, equal(Want, Then)},
                        {associates,
                            equal(
                                chryso_truth:then(A, chryso_truth:then(B, C)),
                                chryso_truth:then(chryso_truth:then(A, B), C)
                            )},
                        {identity,
                            equal({A, A}, {chryso_truth:then(true, A), chryso_truth:then(A, true)})},
                        {implies, Then =/= true orelse A =:= true},
                        {refined_by_conj, Then =:= unknown orelse Then =:= chryso_truth:conj(A, B)},
                        {not_conj,
                            equal(
                                {unknown, false},
                                {
                                    chryso_truth:then(unknown, false),
                                    chryso_truth:conj(unknown, false)
                                }
                            )}
                    ])
                )
            end
        )
    ).

%% T6: certain and possible are the two readings of unknown as a boolean.
%% certain maps conj to `andalso` and possible maps disj to `orelse`, and
%% negation swaps them.
prop_certain_and_possible_are_the_bounds() ->
    numtests(
        ?RUNS,
        ?FORALL(
            {A, B, Xs},
            {truth(), truth(), list(truth())},
            conjunction([
                {certain, equal(rank(A) =:= 2, chryso_truth:certain(A))},
                {possible, equal(rank(A) >= 1, chryso_truth:possible(A))},
                {ordered, (not chryso_truth:certain(A)) orelse chryso_truth:possible(A)},
                {dual,
                    equal(
                        chryso_truth:possible(A), not chryso_truth:certain(chryso_truth:neg(A))
                    )},
                {certain_conj,
                    equal(
                        chryso_truth:certain(A) andalso chryso_truth:certain(B),
                        chryso_truth:certain(chryso_truth:conj(A, B))
                    )},
                {possible_disj,
                    equal(
                        chryso_truth:possible(A) orelse chryso_truth:possible(B),
                        chryso_truth:possible(chryso_truth:disj(A, B))
                    )},
                {certain_all,
                    equal(
                        lists:all(fun(X) -> X =:= true end, Xs),
                        chryso_truth:certain(chryso_truth:all(Xs))
                    )}
            ])
        )
    ).

%% --- generators and the reference -------------------------------------------

truth() -> oneof([true, false, unknown]).

%% Weighted so that a list with no false in it is common.
mostly_true() -> frequency([{6, true}, {1, false}, {1, unknown}]).

rank(false) -> 0;
rank(unknown) -> 1;
rank(true) -> 2.

value(0) -> false;
value(1) -> unknown;
value(2) -> true.

equal(Want, Got) ->
    ?WHENFAIL(?LOG_ERROR("want ~p~ngot  ~p", [Want, Got]), Want =:= Got).
