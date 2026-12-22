-module(slot_world).
-moduledoc """
One slot's Root row, identity and worker page, as the laws of
`chryso_slot_unit` and the split fleet simulate them: Root's row moves on an
accepted START, STOP or RECLAIM, a fault and a quarantine, and a commit
writes the identity. `lifetime` counts Root's charges, so a quarantine has
a number that only rises.
""".

-export([new/2, fact/2, answer/3, fault/1, quarantine/1, gone/1, state/1, config/0, crc/2]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

%% `{State, G, W}`: Root's row and the workload the identity names, or none.
new(K, {State, G, W}) ->
    #{
        slot => K,
        state => State,
        gen => G,
        lifetime =>
            case State of
                quarantined -> 3;
                _ -> 0
            end,
        identity =>
            case W of
                none -> none;
                _ -> #{generation => G, workload => W}
            end
    }.

state(#{state := State, gen := G}) -> {State, G}.

%% What one read of the slot shows.
fact(Seq, #{slot := K, state := State, gen := G, lifetime := N, identity := Id}) ->
    #{
        slot => K,
        fence => #{root_generation => 1, seq => Seq},
        identity => Id,
        root => #{state => State, slot_generation => G, lifetime => N},
        worker =>
            case State of
                live ->
                    #{
                        generation => G,
                        phase => ready,
                        identity_crc => crc(K, G),
                        reason => none,
                        progress => 0,
                        heartbeat_ticks => 0,
                        round_echo => 0
                    };
                _ ->
                    dormant
            end
    }.

%% The command out, answered as Root and the pool device would: a commit
%% only to a stopped slot, a START only from stopped, a RECLAIM only of a
%% quarantined one, and nothing for a slot Root gave up on.
answer(none, _Owner, S) ->
    {none, S};
answer({Kind, Ref, _G}, _Owner, #{state := gone} = S) when
    Kind =:= start; Kind =:= stop; Kind =:= reclaim
->
    {{deadline, Ref}, S};
answer({commit, Ref, G}, Owner, #{slot := K, state := State} = S) when
    State =:= stopped; State =:= unset
->
    {{committed, Ref, crc(K, G)}, S#{identity := #{generation => G, workload => Owner}}};
answer({commit, Ref, _G}, _Owner, S) ->
    {{commit_refused, Ref, not_stopped}, S};
answer({start, Ref, G}, _Owner, #{state := State} = S) when State =:= stopped; State =:= unset ->
    {{root_reply, Ref, acted}, S#{state := live, gen := G}};
answer({start, Ref, _G}, _Owner, S) ->
    {{root_reply, Ref, {refused, not_stopped}}, S};
answer({stop, Ref, G}, _Owner, #{state := live, gen := G} = S) ->
    {{root_reply, Ref, acted}, S#{state := stopped}};
answer({stop, Ref, _G}, _Owner, S) ->
    {{root_reply, Ref, acted}, S};
answer({reclaim, Ref, G}, _Owner, #{state := quarantined} = S) ->
    {{root_reply, Ref, acted}, S#{state := stopped, gen := G}};
answer({reclaim, Ref, _G}, _Owner, S) ->
    {{root_reply, Ref, {refused, not_quarantined}}, S};
answer({_Notice, Ref, _G}, _Owner, S) ->
    {{answered, Ref}, S}.

%% Root stops a worker that faulted, and charges it.
fault(#{state := live, lifetime := N} = S) -> S#{state := stopped, lifetime := N + 1};
fault(S) -> S.

%% The charge that fills the window.
quarantine(#{state := live, lifetime := N} = S) -> S#{state := quarantined, lifetime := N + 1};
quarantine(S) -> S.

%% Root gives up on the slot for good.
gone(S) -> S#{state := gone}.

crc(K, G) -> 1000 * (K + 1) + G.

config() ->
    #{
        start_deadline_ms => 400,
        drain_deadline_ms => 30000,
        settle_deadline_ms => 5000,
        command_ms => 30,
        backoff => #{
            first_ms => 10,
            cap_ms => 40,
            jitter => none,
            clear_ms => infinity,
            budget => 3,
            window_ms => 100000,
            reset_on_success => false,
            seed => 7
        }
    }.
