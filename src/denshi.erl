-module(denshi).

-moduledoc """
Ergonomic REST helpers for a running denshi node.

Start denshi with `start/1` (or as an OTP application), then use these functions
to send messages, register application commands and respond to interactions.
The bot token is read from the gateway session, so the gateway must be connected
before calling them.
""".

-export([start/1, stop/0]).
-export([send_message/2, create_command/2, create_guild_command/3]).
-export([respond/2, defer/1, edit_response/2]).

-include("denshi.hrl").

-doc """
Start the denshi supervision tree from `Config`.

`Config` must contain `token` and `intents`; optional keys include `consumers`
and `gateway_url`. Ensures gun is started first.
""".
-spec start(map()) -> supervisor:startlink_ret().
start(#{token := _} = Config) ->
    {ok, _} = application:ensure_all_started(gun),
    denshi_sup:start_link(Config).

-doc "Stop the denshi supervision tree if it is running.".
-spec stop() -> ok.
stop() ->
    case whereis(denshi_sup) of
        undefined ->
            ok;
        Pid ->
            exit(Pid, shutdown),
            ok
    end.

-doc """
Send a message to a channel.

A binary is sent as the message `content`; a map is passed through as the full
Discord message payload.
""".
-spec send_message(binary(), binary() | map()) -> {ok, map()} | {error, term()}.
send_message(ChannelId, Content) when is_binary(Content) ->
    send_message(ChannelId, #{~"content" => Content});
send_message(ChannelId, Message) when is_map(Message) ->
    Token = get_token(),
    denshi_rest:send_message(ChannelId, Message, Token).

-doc "Register a global application command for `AppId`.".
-spec create_command(binary(), map()) -> {ok, map()} | {error, term()}.
create_command(AppId, Command) ->
    Token = get_token(),
    denshi_rest:create_global_command(AppId, Command, Token).

-doc "Register a guild-scoped application command for `AppId` in `GuildId`.".
-spec create_guild_command(binary(), binary(), map()) -> {ok, map()} | {error, term()}.
create_guild_command(AppId, GuildId, Command) ->
    Token = get_token(),
    denshi_rest:create_guild_command(AppId, GuildId, Command, Token).

-doc """
Respond to an interaction with a payload from `denshi_interaction` (for example
`message/1` or `pong/0`).
""".
-spec respond(#denshi_interaction{}, map()) -> {ok, map() | binary()} | {error, term()}.
respond(#denshi_interaction{id = Id, token = IToken}, Response) ->
    Token = get_token(),
    denshi_rest:create_interaction_response(Id, IToken, Response, Token).

-doc """
Acknowledge an interaction with a deferred response.

Use `edit_response/2` later to supply the actual reply.
""".
-spec defer(#denshi_interaction{}) -> {ok, map() | binary()} | {error, term()}.
defer(Interaction) ->
    respond(Interaction, denshi_interaction:deferred_message()).

-doc "Edit the original response of a deferred or earlier interaction.".
-spec edit_response(#denshi_interaction{}, map()) -> {ok, map()} | {error, term()}.
edit_response(#denshi_interaction{application_id = AppId, token = IToken}, Message) ->
    Token = get_token(),
    denshi_rest:edit_original_response(AppId, IToken, Message, Token).

%% Internal

get_token() ->
    {ok, Session} = denshi_gateway:get_session(),
    Session#denshi_session.token.
