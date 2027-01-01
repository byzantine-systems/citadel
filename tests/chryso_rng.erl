-module(chryso_rng).
-moduledoc """
Probes for `/dev/urandom` and `/dev/chrysorng` (`rng_dev.c`). They print digests
and counters, never a random byte.

`/dev/urandom` has no EOF, so every read is bounded and `file:read_file/1` on it
would loop forever.
""".

-include("orchestrator_abi.hrl").

-export([device/1, sample/1, status/1, drain/2]).

-define(URANDOM, "/dev/urandom").
-define(STATUS, "/dev/chrysorng").
-define(SIZE, ?CHRYSO_RNG_STATUS_SIZE).
%% One read's ask, over the 64 KiB a DRBG request may give.
-define(ASK, 100000).

-doc """
Check the status device's local errors, then its record: a short read is
`emsgsize`, a second read is `eof` and opening for write is `eacces`.
""".
-spec device(atom()) -> ok.
device(Tag) ->
    {ok, Short} = file:open(?STATUS, [read, raw, binary]),
    U1 = chryso_test:step(short_read, {error, emsgsize}, file:read(Short, ?SIZE - 1)),
    ok = file:close(Short),
    {ok, Once} = file:open(?STATUS, [read, raw, binary]),
    {ok, First} = file:read(Once, ?SIZE),
    U2 = chryso_test:step(size, ?SIZE, byte_size(First)),
    U3 = chryso_test:step(
        magic, ?CHRYSO_MAGIC_RNG, binary:part(First, ?CHRYSO_RNG_STATUS_MAGIC_OFFSET, 8)
    ),
    U4 = chryso_test:step(second_read, eof, file:read(Once, ?SIZE)),
    ok = file:close(Once),
    U5 = chryso_test:step(open_write, {error, eacces}, file:open(?STATUS, [write, raw])),
    chryso_test:steps("RNG_DEV." ++ chryso_test:tag(Tag), [U1, U2, U3, U4, U5], []).

-doc "Print the digests of three values that depend on the boot's entropy.".
-spec sample(atom()) -> ok.
sample(Tag) ->
    {ok, Fd} = file:open(?URANDOM, [read, binary, raw]),
    {ok, Urandom} = file:read(Fd, 32),
    ok = file:close(Fd),
    Fields = [
        {rand, digest(rand:bytes(32))},
        {ref, digest(term_to_binary(make_ref()))},
        {urandom, digest(Urandom)}
    ],
    chryso_test:emit_run("RNG_SAMPLE." ++ chryso_test:tag(Tag), [{sample, Fields}], 0).

-doc "Print the status record.".
-spec status(atom()) -> ok.
status(Tag) ->
    chryso_test:emit_run("RNG_STATUS." ++ chryso_test:tag(Tag), [{status, record()}], 0).

-doc """
Read at least `Bytes` from `/dev/urandom`, discard them, and print the total
with the status before and after.
""".
-spec drain(atom(), pos_integer()) -> ok.
drain(Tag, Bytes) ->
    Before = record(),
    {ok, Fd} = file:open(?URANDOM, [read, binary, raw]),
    Drained = drain_fd(Fd, Bytes, 0),
    ok = file:close(Fd),
    Records = [{before, Before}, {drained, [{total, Drained}]}, {later, record()}],
    chryso_test:emit_run("RNG_DRAIN." ++ chryso_test:tag(Tag), Records, 0).

-spec drain_fd(file:fd(), pos_integer(), non_neg_integer()) -> non_neg_integer().
drain_fd(_Fd, Bytes, Total) when Total >= Bytes ->
    Total;
drain_fd(Fd, Bytes, Total) ->
    {ok, Read} = file:read(Fd, ?ASK),
    drain_fd(Fd, Bytes, Total + byte_size(Read)).

-spec record() -> [{atom(), non_neg_integer()}].
record() ->
    {ok, Fd} = file:open(?STATUS, [read, raw, binary]),
    {ok, Bin} = file:read(Fd, ?SIZE),
    ok = file:close(Fd),
    Reports = ?CHRYSO_RNG_STATUS_REPORTS_OFFSET,
    [
        {quality, field(Bin, ?CHRYSO_RNG_STATUS_QUALITY_OFFSET, 16)},
        {source, field(Bin, ?CHRYSO_RNG_STATUS_SOURCE_OFFSET, 16)},
        {health, field(Bin, ?CHRYSO_RNG_STATUS_HEALTH_OFFSET, 16)},
        {incarnation, field(Bin, ?CHRYSO_RNG_STATUS_INCARNATION_OFFSET, 64)},
        {accepted, field(Bin, Reports, 64)},
        {overrun, field(Bin, Reports + 8, 64)},
        {unhealthy, field(Bin, Reports + 16, 64)},
        {empty, field(Bin, Reports + 24, 64)},
        {short, field(Bin, Reports + 32, 64)},
        {requests, field(Bin, ?CHRYSO_RNG_STATUS_REQUESTS_OFFSET, 64)},
        {bytes, field(Bin, ?CHRYSO_RNG_STATUS_BYTES_OFFSET, 64)},
        {until_reseed, field(Bin, ?CHRYSO_RNG_STATUS_UNTIL_RESEED_OFFSET, 64)}
    ].

-spec field(binary(), non_neg_integer(), pos_integer()) -> non_neg_integer().
field(Bin, Offset, Bits) ->
    <<_:Offset/binary, Value:Bits/little, _/binary>> = Bin,
    Value.

-spec digest(binary()) -> binary().
digest(Bin) ->
    binary:encode_hex(erlang:md5(Bin)).
