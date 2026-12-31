-module(slot_trees).
-moduledoc """
What runs under `chryso_slot_tree_sup`, for the suites: asked as requests,
so a supervisor that is down or restarting reads as no children.
""".

-export([trees/0, controllers/0, lifecycles/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

%% Every slot tree.
trees() ->
    case whereis(chryso_slot_tree_sup) of
        undefined -> [];
        Sup -> [Pid || {_, Pid} <- under(Sup)]
    end.

%% Every slot's liveness controller.
controllers() -> children(live).

%% Every slot's lifecycle.
lifecycles() -> children(life).

children(Id) ->
    [Pid || Tree <- trees(), {I, Pid} <- under(Tree), I =:= Id].

under(Sup) ->
    Asked = gen_server:send_request(Sup, which_children),
    case gen_server:receive_response(Asked, 5000) of
        {reply, Children} -> [{Id, Pid} || {Id, Pid, _, _} <- Children, is_pid(Pid)];
        timeout -> [];
        {error, {_Reason, _Ref}} -> []
    end.
