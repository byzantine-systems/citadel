-module(chryso_root).
-moduledoc """
Root as one Mealy machine, the product of `chryso_root_policy` (per child),
`chryso_root_spec` and `chryso_root_command`, composed the way Root's
`main.c` composes the C units. It refreshes the spec, plans, commits and
publishes.

This is the BEAM's model of what Root does. It is checked four ways:
PropEr laws (`prop_root*`), replay of traces from the C units
(`prop_root_traces`), replay of the Quint spec's traces (`prop_root_quint`,
`specs/root`), and in-situ against Root's status rows (`chryso_ctl`'s
audit, on the guest).

Inputs are faults and framed commands. The spec page arrives as the codec
classifies it (`t:chryso_root_spec:page/0`), read at each refresh. Outputs
are the decision for a refresh and the reply for a command.

Laws:

- **noninterference**: deleting every BEAM-side input (commands other than
  an accepted `restart_child` of that driver, and refreshes that apply
  nothing) leaves the driver's decisions and record unchanged.
- **held**: a slot's fault never resumes it. It holds or quarantines the
  slot through `chryso_root_policy:slot_step/4`.
- **slot commands follow the table**: an accepted START, STOP or RECLAIM
  moves its slot along exactly one row of `slot_commands/0` and publishes
  once.
- **restart reply**: an accepted restart replies `[Kind, Reason, Lifetime,
  Seq]`, `Reason` the give-up reason (`RootGiveupReason`) or 0.
""".

-export([new/1, fault/4, command/6, observe/1, records/1, slot_commands/0]).
-export_type([config/0, root/0, decided/0, reply/0, slot_command/0, slot_state/0]).

-define(KIND_RESTART, 3).
-define(KIND_GIVEUP, 5).
%% RootGiveupReason in interfaces/orchestrator_abi.zig.
-define(REASON_BUDGET, 1).
-define(REASON_NO_ENTRY, 4).

-doc """
The image constants a Root starts from. A pool image adds its slot mask,
the slots' shared entry and the slot window.
""".
-type config() :: #{
    mapped := boolean(),
    now := non_neg_integer(),
    tokens := non_neg_integer(),
    refill := non_neg_integer(),
    hard_max := pos_integer(),
    entry := non_neg_integer(),
    pp := non_neg_integer(),
    beam := non_neg_integer(),
    present := non_neg_integer(),
    drivers := non_neg_integer(),
    compiled := [non_neg_integer()],
    generation := non_neg_integer(),
    incarnation := non_neg_integer(),
    seq := non_neg_integer(),
    abi := non_neg_integer(),
    cntfrq := non_neg_integer(),
    slots => non_neg_integer(),
    slot_entry => non_neg_integer(),
    window => #{faults := pos_integer(), leak := non_neg_integer()}
}.

-doc "One refresh-and-decide, as Root publishes it.".
-type decided() :: #{
    child := non_neg_integer(),
    action := plan_action(),
    record := chryso_root_policy:record(),
    spec := chryso_root_spec:result(),
    retained := chryso_root_spec:policy(),
    seq := non_neg_integer()
}.

-doc "One command's reply. `tokens` is absent when the frame was refused.".
-type reply() :: #{
    result := chryso_root_command:result(),
    values := [non_neg_integer()],
    tokens => non_neg_integer()
}.

-doc "An accepted slot command.".
-type slot_command() :: start_slot | stop_slot | reclaim_slot.

-doc "The slot states a command moves between.".
-type slot_state() :: stopped | live | quarantined.

-doc "What a fault or an accepted restart decides for one child.".
-type plan_action() :: chryso_root_policy:action() | chryso_root_policy:slot_action().

-doc "Root's whole modelled state.".
-opaque root() :: #{
    config := config(),
    records := #{non_neg_integer() => chryso_root_policy:record()},
    spec := chryso_root_spec:state(),
    command := chryso_root_command:state(),
    seq := non_neg_integer(),
    incarnation := non_neg_integer()
}.

-doc "Root at boot: every child live and every slot stopped, the compiled policy, a full bucket.".
-spec new(config()) -> root().
new(#{now := Now, tokens := Tokens, refill := Refill, compiled := Compiled, seq := Seq} = Config) ->
    #{incarnation := Incarnation} = Config,
    Children = lists:seq(0, length(Compiled) - 1),
    #{
        config => Config,
        records => maps:from_list([{C, boot_record(C, Config)} || C <- Children]),
        spec => chryso_root_spec:new(),
        command => chryso_root_command:new(chryso_root_bucket:new(Tokens, Refill, Now, true)),
        seq => Seq,
        incarnation => Incarnation
    }.

-doc "A child faulted at clock sample `Now`: refresh the spec from `Page`, decide, publish.".
-spec fault(root(), non_neg_integer(), chryso_root_spec:page(), non_neg_integer()) ->
    {decided(), root()}.
fault(Root, Child, Page, Now) ->
    decide(Root, Child, Page, Now).

-doc """
A PPC command. `Page` is what a refresh would read, used only when the
command reaches the restart path. Pass `none` when no refresh follows.
Returns the reply and, for an accepted restart, the decision it caused.
""".
-spec command(
    root(),
    non_neg_integer(),
    non_neg_integer(),
    [non_neg_integer()],
    non_neg_integer(),
    chryso_root_spec:page() | none
) -> {reply(), none | decided(), root()}.
command(#{config := #{pp := Pp}, command := Cmd} = Root, Op, Count, Args, Now, Page) ->
    case chryso_root_command:frame(Cmd, Pp, Pp, Op, Count) of
        {ok, Cmd1} ->
            {D, Cmd2} = chryso_root_command:decide(Cmd1, view(Root), Op, Args, Now, true),
            act(D, Root#{command := Cmd2}, Page, Now);
        {Refused, Cmd1} ->
            {#{result => Refused, values => [0, 0, 0, 0]}, none, Root#{command := Cmd1}}
    end.

-doc """
What Root publishes and holds, which is the per-child records, the retained
policy, the `seq`, the BEAM incarnation, the command tallies and the tokens.
""".
-spec observe(root()) ->
    #{
        records := #{non_neg_integer() => chryso_root_policy:record()},
        retained := chryso_root_spec:policy(),
        seq := non_neg_integer(),
        incarnation := non_neg_integer(),
        tallies := {non_neg_integer(), non_neg_integer(), non_neg_integer()},
        tokens := non_neg_integer()
    }.
observe(#{records := Records, spec := Spec, seq := Seq, incarnation := I, command := Cmd}) ->
    #{
        records => Records,
        retained => chryso_root_spec:retained(Spec),
        seq => Seq,
        incarnation => I,
        tallies => chryso_root_command:tallies(Cmd),
        tokens => chryso_root_command:tokens(Cmd)
    }.

-doc "Per-child records.".
-spec records(root()) -> #{non_neg_integer() => chryso_root_policy:record()}.
records(#{records := Records}) ->
    Records.

-doc """
The slot transitions an accepted command makes, as Root's `main.c`
performs them: `{Command, From, To}`. No other slot move follows a command.
""".
-spec slot_commands() -> [{slot_command(), slot_state(), slot_state()}].
slot_commands() ->
    [
        {start_slot, stopped, live},
        {stop_slot, live, stopped},
        {reclaim_slot, quarantined, stopped}
    ].

-spec act(
    chryso_root_command:decision(), root(), chryso_root_spec:page() | none, non_neg_integer()
) ->
    {reply(), none | decided(), root()}.
act(#{action := none, result := Result, values := Values}, #{command := Cmd} = Root, _Page, _Now) ->
    {#{result => Result, values => Values, tokens => chryso_root_command:tokens(Cmd)}, none, Root};
act(#{action := {restart, _}}, _Root, none, _Now) ->
    error(missing_spec_view);
act(#{action := {restart, Child}} = D, Root, Page, Now) ->
    {Decided, Root1} = decide(Root, Child, Page, Now),
    #{command := Cmd} = Root1,
    case Decided of
        #{action := ignore_gone} ->
            Reply = #{result => refused, values => maps:get(values, D)},
            {Reply#{tokens => chryso_root_command:tokens(Cmd)}, Decided, Root1};
        #{action := Action, record := #{lifetime := Lifetime}, seq := Seq} ->
            Values = [kind(Action), giveup_reason(Action), Lifetime, Seq],
            Cmd1 = chryso_root_command:complete(Cmd, D#{values := Values}),
            Reply = #{result => ok, values => Values, tokens => chryso_root_command:tokens(Cmd1)},
            {Reply, Decided, Root1#{command := Cmd1}}
    end;
act(#{action := {start_slot, Child, Gen}} = D, Root, _Page, _Now) ->
    slot_act(start_slot, Child, fun(R) -> R#{slot_generation => Gen} end, D, Root);
act(#{action := {stop_slot, Child}} = D, Root, _Page, _Now) ->
    slot_act(stop_slot, Child, fun(R) -> R end, D, Root);
act(#{action := {reclaim_slot, Child}} = D, Root, _Page, _Now) ->
    slot_act(reclaim_slot, Child, fun chryso_root_policy:reclaim/1, D, Root).

%% An accepted slot command moves its slot along its row of slot_commands/0,
%% publishes once and replies {slot generation, seq, lifetime, 0}. A record
%% off the table is a bug in the decision, so the match crashes.
-spec slot_act(
    slot_command(),
    non_neg_integer(),
    fun((chryso_root_policy:record()) -> chryso_root_policy:record()),
    chryso_root_command:decision(),
    root()
) -> {reply(), none, root()}.
slot_act(Command, Child, Effect, D, Root) ->
    #{records := Records, seq := Seq, command := Cmd, config := #{mapped := Mapped}} = Root,
    #{state := From} = Record0 = maps:get(Child, Records),
    [To] = [T || {C, F, T} <- slot_commands(), C =:= Command, F =:= From],
    Record = (Effect(Record0))#{state := To},
    Seq1 = publish(Seq, Mapped),
    #{lifetime := Lifetime} = Record,
    Values = [maps:get(slot_generation, Record, 0), Seq1, Lifetime, 0],
    Cmd1 = chryso_root_command:complete(Cmd, D#{values := Values}),
    Reply = #{result => ok, values => Values, tokens => chryso_root_command:tokens(Cmd1)},
    {Reply, none, Root#{records := Records#{Child := Record}, seq := Seq1, command := Cmd1}}.

-spec decide(root(), non_neg_integer(), chryso_root_spec:page(), non_neg_integer()) ->
    {decided(), root()}.
decide(Root, Child, Page, Now) ->
    #{config := Config, records := Records, spec := Spec, seq := Seq} = Root,
    #{hard_max := HardMax, compiled := Compiled, mapped := Mapped, beam := Beam} = Config,
    #{incarnation := Incarnation} = Root,
    {SpecResult, Spec1} = chryso_root_spec:consume(Page, Spec),
    Budget = chryso_root_spec:budget(Spec1, Child, lists:nth(Child + 1, Compiled), HardMax),
    {Action, Record} = plan(Config, Child, maps:get(Child, Records), Budget, Now),
    %% Every decision publishes while the status page is mapped.
    Seq1 = publish(Seq, Mapped),
    Decided = #{
        child => Child,
        action => Action,
        record => Record,
        spec => SpecResult,
        retained => chryso_root_spec:retained(Spec1),
        seq => Seq1
    },
    %% A resumed BEAM is a new BEAM incarnation.
    Incarnation1 =
        case {Child, Action} of
            {Beam, resume} -> Incarnation + 1;
            _ -> Incarnation
        end,
    {Decided, Root#{
        records := Records#{Child := Record},
        spec := Spec1,
        seq := Seq1,
        incarnation := Incarnation1
    }}.

%% A slot is held or quarantined, never resumed. Root's clock is always
%% available here, as the production image's is.
-spec plan(
    config(), non_neg_integer(), chryso_root_policy:record(), non_neg_integer(), non_neg_integer()
) ->
    {plan_action(), chryso_root_policy:record()}.
plan(Config, Child, Record, Budget, Now) ->
    case is_slot(Child, Config) of
        true ->
            #{slot_entry := Entry, window := #{faults := Faults, leak := Leak}} = Config,
            Window = #{faults => Faults, leak => Leak, clock => true, now => Now},
            chryso_root_policy:slot_step(Record, Budget, Entry, Window);
        false ->
            #{entry := Entry} = Config,
            chryso_root_policy:step(Record, Budget, Entry)
    end.

-spec boot_record(non_neg_integer(), config()) -> chryso_root_policy:record().
boot_record(Child, Config) ->
    Record = chryso_root_policy:new(),
    case is_slot(Child, Config) of
        true -> Record#{state := stopped, slot_generation => 0};
        false -> Record
    end.

-spec is_slot(non_neg_integer(), config()) -> boolean().
is_slot(Child, Config) ->
    (maps:get(slots, Config, 0) bsr Child) band 1 =:= 1.

-spec publish(non_neg_integer(), boolean()) -> non_neg_integer().
publish(Seq, true) -> Seq + 2;
publish(Seq, false) -> Seq.

-spec kind(plan_action()) -> pos_integer().
kind(resume) -> ?KIND_RESTART;
kind(_) -> ?KIND_GIVEUP.

-spec giveup_reason(plan_action()) -> non_neg_integer().
giveup_reason(giveup_budget) -> ?REASON_BUDGET;
giveup_reason(giveup_no_entry) -> ?REASON_NO_ENTRY;
giveup_reason(_) -> 0.

-spec view(root()) -> chryso_root_command:view().
view(#{config := Config, records := Records, seq := Seq, incarnation := Incarnation}) ->
    Slots = maps:with([slots, slot_entry], Config),
    Slots#{
        abi => maps:get(abi, Config),
        generation => maps:get(generation, Config),
        incarnation => Incarnation,
        cntfrq => maps:get(cntfrq, Config),
        seq => Seq,
        publishing => maps:get(mapped, Config),
        present => maps:get(present, Config),
        drivers => maps:get(drivers, Config),
        records => Records
    }.
