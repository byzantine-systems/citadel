-module(chryso_truth).
-moduledoc """
Three-valued truth: `true`, `false`, or `unknown` for a fact that could not
be read. The order is `false < unknown < true`.

Laws (`prop_truth`):

- T1 `conj/2` is the meet and `disj/2` the join of that order
- T2 `neg/1` reverses the order, so it is an involution and De Morgan holds
- T3 on booleans they are `andalso`, `orelse` and `not`
- T4 `all/1` folds `conj/2` from `true`, so `all([])` is `true`
- T5 `then/2` judges its second fact only once the first is `true`. It is
  not `conj/2`, which lets a `false` second fact decide beside an unknown first
- T6 `certain/1` and `possible/1` read `unknown` as `false` and as `true`
""".

-export([conj/2, disj/2, neg/1, all/1, then/2, certain/1, possible/1]).
-export_type([truth/0]).

-doc "A fact's value.".
-type truth() :: true | false | unknown.

-define(IS_TRUTH(T), (T =:= true orelse T =:= false orelse T =:= unknown)).

-doc "Both facts hold. A `false` side decides whatever the other is.".
-spec conj(truth(), truth()) -> truth().
conj(false, B) when ?IS_TRUTH(B) -> false;
conj(true, B) when ?IS_TRUTH(B) -> B;
conj(unknown, false) -> false;
conj(unknown, B) when ?IS_TRUTH(B) -> unknown.

-doc "Either fact holds. A `true` side decides whatever the other is.".
-spec disj(truth(), truth()) -> truth().
disj(true, B) when ?IS_TRUTH(B) -> true;
disj(false, B) when ?IS_TRUTH(B) -> B;
disj(unknown, true) -> true;
disj(unknown, B) when ?IS_TRUTH(B) -> unknown.

-doc "The fact does not hold. Unknown stays unknown.".
-spec neg(truth()) -> truth().
neg(true) -> false;
neg(false) -> true;
neg(unknown) -> unknown.

-doc "Every fact holds. An empty list is `true`.".
-spec all([truth()]) -> truth().
all(Facts) ->
    lists:foldl(fun conj/2, true, Facts).

-doc "`Second`, judged only once `First` is `true`, else `First`.".
-spec then(First :: truth(), Second :: truth()) -> truth().
then(true, B) when ?IS_TRUTH(B) -> B;
then(A, B) when ?IS_TRUTH(A), ?IS_TRUTH(B) -> A.

-doc "Whether the fact is known to hold.".
-spec certain(truth()) -> boolean().
certain(T) when ?IS_TRUTH(T) -> T =:= true.

-doc "Whether the fact may hold.".
-spec possible(truth()) -> boolean().
possible(T) when ?IS_TRUTH(T) -> T =/= false.
