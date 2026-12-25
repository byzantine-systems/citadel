-module(chryso_slot_tree_sup).
-moduledoc """
The slot trees, a dynamic supervisor: each child is one slot's
`chryso_slot_tree`, started by `chryso_slot_keeper` with the slot's number.

Trees are `temporary`, so this supervisor never restarts one and never
spends an intensity. A tree that ends is the pool operator's to bring back,
which backs off and quarantines per slot (`chryso_pool_set`).

`init/1` first reaps every tree, lifecycle and controller a killed
incarnation left (`chryso_orphans`), so the keeper started after it adopts
none of them.
""".
-behaviour(supervisor).

-export([start_link/1, init/1]).
-export_type([lives/0]).

-doc "Each slot's lifecycle, as the child its tree runs.".
-type lives() :: #{chryso_slots:slot() => supervisor:child_spec()}.

-doc "Start the supervisor; each child is `chryso_slot_tree:start_link(Lives, K)`.".
-spec start_link(Lives :: lives()) -> supervisor:startlink_ret().
start_link(Lives) ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, Lives).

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
