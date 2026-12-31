-module(pool_test_config).
-moduledoc """
The shipped pool config over the fake device, for a suite to override: the
application's defaults through `validate/1`, with the port's scan tick off.
A suite that starts the pool outside the application forgets the admitter's
kept table when it is done (`forget/0`), as the application's stop does.
""".

-export([base/1, own/1, forget/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

%% `Layout` is `{Small, Large, ChildBase}`, as `pool_layout` spells it.
base(Layout) ->
    {ok, #{pool := Pool}} = chryso_orchestrator_app:validate(
        (chryso_orchestrator_app:config())#{
            pool := on, pool_device := chryso_fake_pool, pool_layout := Layout
        }
    ),
    Pool#{scan_ms := 0}.

%% A kept table that gives each slot an owner, for the next pool to recall: an
%% owned slot never vacates, so its controller stays.
%% `chryso_fake_pool:hold_commits/0` keeps its lifecycle from moving an identity
%% the test wrote.
own(Slots) ->
    persistent_term:put({chryso_slots, table}, #{K => {1, {bound, 100 + K}} || K <- Slots}).

%% The admitter's table outlives its process: the next pool would recall it.
forget() ->
    _ = persistent_term:erase({chryso_slots, table}),
    ok.
