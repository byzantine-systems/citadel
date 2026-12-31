-module(chryso_slot_tree_sup).
-moduledoc """
The slot trees, a dynamic supervisor: each child is one slot's
`chryso_slot_tree`, started with the slot's number.

`start_link/1` starts every slot's tree before it returns, so whatever
starts after this supervisor finds each slot's lifecycle running. A tree
that refuses to start is left out and costs nothing here.

Trees are `temporary`, so this supervisor never restarts one and never
spends an intensity. A tree that ends, or never started, is the pool
operator's to bring back through `chryso_slot_keeper`, which backs off and
quarantines per slot (`chryso_pool_set`).

`init/1` first reaps every tree, lifecycle and controller a killed
incarnation left (`chryso_orphans`), so the keeper started after it adopts
none of them.
""".
-behaviour(supervisor).

-export([start_link/1, init/1]).
-export_type([lives/0]).

-doc "Each slot's lifecycle, as the child its tree runs.".
-type lives() :: #{chryso_slots:slot() => supervisor:child_spec()}.

-doc "Start the supervisor and every slot's tree, `chryso_slot_tree:start_link(Lives, K)`.".
-spec start_link(Lives :: lives()) -> supervisor:startlink_ret().
start_link(Lives) ->
    maybe
        {ok, Sup} ?= supervisor:start_link({local, ?MODULE}, ?MODULE, Lives),
        %% A refusal is the operator's to retry, never this start's failure.
        _ = [supervisor:start_child(Sup, [K]) || K <- lists:sort(maps:keys(Lives))],
        {ok, Sup}
    end.

-doc false.
-spec init(lives()) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init(Lives) ->
    ok = chryso_orphans:reap([
        N
     || K <- lists:sort(maps:keys(Lives)),
        N <- [chryso_slots:tree(K), chryso_slots:life(K), chryso_slots:name(K)]
    ]),
    Flags = #{strategy => simple_one_for_one, intensity => 0, period => 1},
    Tree = #{
        id => chryso_slot_tree,
        start => {chryso_slot_tree, start_link, [Lives]},
        restart => temporary,
        type => supervisor,
        shutdown => infinity
    },
    {ok, {Flags, [Tree]}}.
