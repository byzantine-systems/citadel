-module(pool_test_config).
-moduledoc """
The shipped pool config over the fake device, for a suite to override: the
application's defaults through `validate/1`, with the port's scan tick off.
A suite that starts the pool outside the application forgets the admitter's
kept table when it is done (`forget/0`), as the application's stop does.
""".

-export([base/1, forget/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

%% `Layout` is `{Small, Large, ChildBase}`, as `pool_layout` spells it.
base(Layout) ->
    {ok, #{pool := Pool}} = chryso_orchestrator_app:validate(
        (chryso_orchestrator_app:config())#{
            pool := on, pool_device := chryso_fake_pool, pool_layout := Layout
        }
    ),
    Pool#{scan_ms := 0}.

%% The admitter's table outlives its process: the next pool would recall it.
forget() ->
    _ = persistent_term:erase({chryso_slots, table}),
    ok.
