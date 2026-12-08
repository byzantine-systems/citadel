-module(chryso_itf).
-moduledoc """
Reads an ITF trace (Apalache ADR-015, as `quint run --out-itf` writes it)
into plain terms for the spec replays. The file is untrusted input, so a
malformed one is `{error, Reason}` and no atom is ever made from its text.

Values decode as `#bigint` to an integer, `#set` to a sorted list, `#map`
to a map, `#tup` to a tuple, a `{tag, value}` object to `{variant, Tag,
Value}` with `Tag` a binary, any other object to a map with binary keys,
and a JSON array to a list. Each state keeps only the variables named under
`Prefix`, with the prefix dropped, so `mbt::` metadata and `#meta` go.
""".

-export([read/2]).
-export_type([value/0, state/0]).

-define(MAX_BYTES, 16 * 1024 * 1024).
%% Every number a trace carries fits 64 bits, which is at most 20 digits.
-define(MAX_DIGITS, 20).

-doc "A decoded ITF value.".
-type value() ::
    integer()
    | boolean()
    | binary()
    | [value()]
    | tuple()
    | {variant, binary(), value()}
    | #{value() => value()}.

-doc "One state: variable name, without the prefix, to its value.".
-type state() :: #{binary() => value()}.

-doc "The states of the trace in `File`, keeping the variables under `Prefix`.".
-spec read(file:filename_all(), binary()) -> {ok, [state()]} | {error, term()}.
read(File, Prefix) ->
    maybe
        {ok, Bin} ?= tagged(read, file:read_file(File)),
        ok ?= bounded(Bin),
        {ok, #{<<"states">> := States}} ?= json(Bin),
        true ?= is_list(States) orelse {error, no_states},
        all([state(S, Prefix) || S <- States])
    else
        {error, _} = E -> E;
        {ok, _} -> {error, no_states}
    end.

%% A trace is a few hundred KiB, so anything far larger is refused unread.
-spec bounded(binary()) -> ok | {error, term()}.
bounded(Bin) when byte_size(Bin) =< ?MAX_BYTES -> ok;
bounded(Bin) -> {error, {too_large, byte_size(Bin)}}.

-spec tagged(atom(), {ok, binary()} | {error, term()}) -> {ok, binary()} | {error, term()}.
tagged(_Stage, {ok, _} = Ok) -> Ok;
tagged(Stage, {error, Reason}) -> {error, {Stage, Reason}}.

-spec json(binary()) -> {ok, term()} | {error, term()}.
json(Bin) ->
    case raises:outcome(fun() -> json:decode(Bin) end) of
        {returned, Term} -> {ok, Term};
        {raised, Reason} -> {error, {json, Reason}}
    end.

-spec state(term(), binary()) -> {ok, state()} | {error, term()}.
state(Raw, Prefix) when is_map(Raw) ->
    Size = byte_size(Prefix),
    %% `#meta` holds the state's plain JSON index, outside ITF's value forms.
    Named = [
        {Name, V}
     || {<<P:Size/binary, Name/binary>>, V} <- maps:to_list(maps:remove(<<"#meta">>, Raw)),
        P =:= Prefix
    ],
    case all([value(V) || {_, V} <- Named]) of
        {ok, Values} -> {ok, maps:from_list(lists:zip([N || {N, _} <- Named], Values))};
        {error, _} = E -> E
    end;
state(Raw, _Prefix) ->
    {error, {not_a_state, Raw}}.

-spec value(term()) -> {ok, value()} | {error, term()}.
value(#{<<"#bigint">> := Digits} = Raw) when map_size(Raw) =:= 1 ->
    bigint(Digits);
value(#{<<"#set">> := Items} = Raw) when map_size(Raw) =:= 1, is_list(Items) ->
    fmap(fun lists:sort/1, all([value(I) || I <- Items]));
value(#{<<"#tup">> := Items} = Raw) when map_size(Raw) =:= 1, is_list(Items) ->
    fmap(fun erlang:list_to_tuple/1, all([value(I) || I <- Items]));
value(#{<<"#map">> := Pairs} = Raw) when map_size(Raw) =:= 1, is_list(Pairs) ->
    fmap(fun maps:from_list/1, all([pair(P) || P <- Pairs]));
value(#{<<"tag">> := Tag, <<"value">> := V} = Raw) when map_size(Raw) =:= 2, is_binary(Tag) ->
    fmap(fun(Inner) -> {variant, Tag, Inner} end, value(V));
value(Raw) when is_map(Raw) ->
    Fields = maps:to_list(Raw),
    case [K || {<<"#", _/binary>> = K, _} <- Fields] of
        [] ->
            fmap(
                fun(Vs) -> maps:from_list(lists:zip([K || {K, _} <- Fields], Vs)) end,
                all([value(V) || {_, V} <- Fields])
            );
        Unknown ->
            {error, {unknown_form, Unknown}}
    end;
value(Items) when is_list(Items) ->
    all([value(I) || I <- Items]);
value(B) when is_boolean(B); is_binary(B) ->
    {ok, B};
value(Other) ->
    {error, {unknown_value, Other}}.

-spec pair(term()) -> {ok, {value(), value()}} | {error, term()}.
pair([K, V]) ->
    case all([value(K), value(V)]) of
        {ok, [Key, Val]} -> {ok, {Key, Val}};
        {error, _} = E -> E
    end;
pair(Other) ->
    {error, {not_a_pair, Other}}.

%% Digits are checked before conversion, so a bad #bigint is a refusal.
-spec bigint(term()) -> {ok, integer()} | {error, term()}.
bigint(<<"-", Digits/binary>>) when Digits =/= <<>> ->
    fmap(fun(N) -> -N end, digits(Digits));
bigint(Digits) when is_binary(Digits), Digits =/= <<>> ->
    digits(Digits);
bigint(Other) ->
    {error, {bad_bigint, Other}}.

-spec digits(binary()) -> {ok, non_neg_integer()} | {error, term()}.
digits(Digits) when byte_size(Digits) > ?MAX_DIGITS ->
    {error, {bad_bigint, Digits}};
digits(Digits) ->
    case lists:all(fun(C) -> C >= $0 andalso C =< $9 end, binary_to_list(Digits)) of
        true -> {ok, binary_to_integer(Digits)};
        false -> {error, {bad_bigint, Digits}}
    end.

-spec all([{ok, A} | {error, term()}]) -> {ok, [A]} | {error, term()}.
all(Results) ->
    case [E || {error, _} = E <- Results] of
        [] -> {ok, [V || {ok, V} <- Results]};
        [E | _] -> E
    end.

-spec fmap(fun((A) -> B), {ok, A} | {error, term()}) -> {ok, B} | {error, term()}.
fmap(F, {ok, V}) -> {ok, F(V)};
fmap(_F, {error, _} = E) -> E.
