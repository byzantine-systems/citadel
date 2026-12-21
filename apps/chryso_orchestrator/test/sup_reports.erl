-module(sup_reports).
-moduledoc """
A logger handler that sends each supervisor report to one process, so a law
can count what a crash cost a supervisor: `watch/0`, then `taken/1` for the
reports of one supervisor since, and `unwatch/0`.
""".

-export([watch/0, unwatch/0, taken/1, log/2]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

watch() ->
    _ = unwatch(),
    logger:add_handler(?MODULE, ?MODULE, #{level => all, config => #{to => self()}}).

unwatch() ->
    logger:remove_handler(?MODULE).

%% The labels `Sup` reported, oldest first: `child_terminated`,
%% `start_error`, `shutdown`.
taken(Sup) ->
    receive
        {?MODULE, Name, Label} -> [Label || Name =:= Sup] ++ taken(Sup)
    after 0 -> []
    end.

log(#{msg := {report, #{label := {supervisor, Label}, report := R}}}, #{config := #{to := To}}) ->
    _ = [To ! {?MODULE, Name, Label} || {local, Name} <- [proplists:get_value(supervisor, R)]],
    ok;
log(_Event, _Config) ->
    ok.
