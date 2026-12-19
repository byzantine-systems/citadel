-module(prop_raises).
-moduledoc """
Laws of `raises:outcome/1`, the helper the other laws observe a raise or an
exit through.

- X1 (return): a function that returns `V` is `{returned, V}`.
- X2 (raise): `error(R)` is `{raised, R}`.
- X3 (exit): `exit(R)` is `{exited, R}`, `normal` included, and the call
  comes back.

Planted defects, each applied to a copy of the tree:

| Defect | Killed by |
|---|---|
| a returned value dropped for `ok` | prop_a_return_is_returned |
| a raise reported as an exit | prop_an_error_is_raised |
| an exit reported as a raise | prop_an_exit_is_exited |
| no clause for an exit (the caller waits for ever) | prop_an_exit_is_exited |
| a normal exit waited on for its value | prop_an_exit_is_exited |
""".

-include_lib("proper/include/proper.hrl").

-export([prop_a_return_is_returned/0, prop_an_error_is_raised/0, prop_an_exit_is_exited/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(WAIT, 5000).

%% Their subject is a fun that never returns, which Dialyzer rightly reports.
-dialyzer({nowarn_function, [prop_an_error_is_raised/0, prop_an_exit_is_exited/0]}).

prop_a_return_is_returned() ->
    ?FORALL(V, term(), equals({returned, V}, raises:outcome(fun() -> V end))).

prop_an_error_is_raised() ->
    ?FORALL(R, reason(), equals({raised, R}, raises:outcome(fun() -> error(R) end))).

prop_an_exit_is_exited() ->
    ?FORALL(
        R,
        oneof([normal, shutdown, {noproc, {gen_statem, call, [name, read, 1000]}}, reason()]),
        ?TIMEOUT(?WAIT, equals({exited, R}, raises:outcome(fun() -> exit(R) end)))
    ).

%% Not a pair ending in a list, which an exit and a raise share.
reason() ->
    oneof([atom(), integer(), {atom(), integer()}, {atom(), atom(), [integer()]}, binary()]).
