-module(denshi_gateway).
-behaviour(gen_statem).

-moduledoc """
Discord gateway websocket connection as a `gen_statem`.

Manages the connection lifecycle: resolving the gateway URL, upgrading the
gun websocket, identifying or resuming the session, and handling the Dispatch,
Heartbeat, Reconnect, Invalid Session and Hello opcodes. Reconnects back off
exponentially with jitter, and `get_session/0` exposes the current token and
session details to the REST helpers.

The states are `disconnected` (waiting to reconnect), `connecting` (websocket
upgrade in progress), `connected` (awaiting Hello), `identified` (normal
dispatch traffic) and `resuming` (recovering an existing session).
""".

-export([start_link/1, get_session/0]).
-export([init/1, callback_mode/0, terminate/3]).
-export([disconnected/3, connecting/3, connected/3, identified/3, resuming/3]).

-include("denshi.hrl").
-include_lib("kernel/include/logger.hrl").

-record(data, {
    config :: map(),
    session :: #denshi_session{},
    gun_pid :: pid() | undefined,
    gun_ref :: reference() | undefined,
    stream_ref :: reference() | undefined,
    reconnect_attempts = 0 :: non_neg_integer(),
    gateway_url :: binary() | undefined
}).

-define(MAX_RECONNECT_DELAY, 60_000).
-define(GATEWAY_VERSION, ~"10").
-define(GATEWAY_ENCODING, ~"json").

%% API

-doc """
Start the gateway state machine, registered locally.

`Config` must contain `token` and `intents`; `gateway_url` is optional and
skips the initial gateway lookup when present.
""".
-spec start_link(map()) -> gen_statem:start_ret().
start_link(Config) ->
    gen_statem:start_link({local, ?MODULE}, ?MODULE, Config, []).

-doc """
Return the current gateway session (token, intents, sequence, session id and
resume URL), or `{error, not_connected}` until the gateway is identified.
""".
-spec get_session() -> {ok, #denshi_session{}} | {error, not_connected}.
get_session() ->
    gen_statem:call(?MODULE, get_session).

%% gen_statem callbacks

callback_mode() ->
    [state_functions, state_enter].

init(#{token := Token, intents := Intents} = Config) ->
    IntentBitmask = denshi_intent:combine(Intents),
    Session = #denshi_session{
        token = Token,
        intents = IntentBitmask
    },
    GatewayUrl = maps:get(gateway_url, Config, undefined),
    {ok, disconnected, #data{
        config = Config,
        session = Session,
        gateway_url = GatewayUrl
    }}.

terminate(_Reason, _State, #data{gun_pid = undefined}) ->
    ok;
terminate(_Reason, _State, #data{gun_pid = GunPid, gun_ref = GunRef}) ->
    demonitor(GunRef, [flush]),
    gun:close(GunPid),
    ok.

%% State: disconnected

-doc """
Gateway state before a websocket connection is open.

Schedules connection attempts with exponential backoff and jitter and rejects
session queries with `{error, not_connected}`.
""".
disconnected(enter, _OldState, #data{reconnect_attempts = 0} = Data) ->
    {keep_state, Data, [{state_timeout, 0, connect}]};
disconnected(enter, _OldState, #data{reconnect_attempts = N} = Data) ->
    Delay = min(?MAX_RECONNECT_DELAY, (1 bsl min(N, 10)) * 100),
    Jitter = rand:uniform(max(1, Delay div 2)),
    ?LOG_INFO(#{event => gateway_reconnect_scheduled, delay_ms => Delay + Jitter, attempt => N}),
    {keep_state, Data, [{state_timeout, Delay + Jitter, connect}]};
disconnected(state_timeout, connect, Data) ->
    case resolve_gateway_url(Data) of
        {ok, Url, Data1} ->
            case open_websocket(Url) of
                {ok, GunPid, GunRef, StreamRef} ->
                    {next_state, connecting, Data1#data{
                        gun_pid = GunPid,
                        gun_ref = GunRef,
                        stream_ref = StreamRef
                    }};
                {error, Reason} ->
                    ?LOG_ERROR(#{event => gateway_connect_failed, reason => Reason}),
                    retry(Data1)
            end;
        {error, Reason} ->
            ?LOG_ERROR(#{event => gateway_url_resolve_failed, reason => Reason}),
            retry(Data)
    end;
disconnected({call, From}, get_session, _Data) ->
    {keep_state_and_data, [{reply, From, {error, not_connected}}]};
disconnected(info, _, _Data) ->
    keep_state_and_data.

%% State: connecting

-doc """
Gateway state while the websocket upgrade is in progress.

Aborts the attempt after 15 seconds or on a failed upgrade and returns to
`disconnected` for the next retry.
""".
connecting(enter, _OldState, _Data) ->
    {keep_state_and_data, [{state_timeout, 15_000, upgrade_timeout}]};
connecting(
    info,
    {gun_upgrade, GunPid, StreamRef, [~"websocket"], _Headers},
    #data{gun_pid = GunPid, stream_ref = StreamRef} = Data
) ->
    ?LOG_DEBUG(#{event => gateway_websocket_upgraded}),
    {next_state, connected, Data};
connecting(
    info,
    {gun_response, GunPid, StreamRef, _, Status, _Headers},
    #data{gun_pid = GunPid, stream_ref = StreamRef} = Data
) ->
    ?LOG_ERROR(#{event => gateway_upgrade_failed, status => Status}),
    close_connection(Data),
    N = Data#data.reconnect_attempts,
    {next_state, disconnected, Data#data{
        gun_pid = undefined,
        gun_ref = undefined,
        stream_ref = undefined,
        reconnect_attempts = N + 1
    }};
connecting(
    info,
    {gun_error, GunPid, _StreamRef, Reason},
    #data{gun_pid = GunPid} = Data
) ->
    ?LOG_ERROR(#{event => gateway_gun_error_during_upgrade, reason => Reason}),
    close_connection(Data),
    N = Data#data.reconnect_attempts,
    {next_state, disconnected, Data#data{
        gun_pid = undefined,
        gun_ref = undefined,
        stream_ref = undefined,
        reconnect_attempts = N + 1
    }};
connecting(
    info,
    {'DOWN', GunRef, process, GunPid, Reason},
    #data{gun_pid = GunPid, gun_ref = GunRef} = Data
) ->
    ?LOG_ERROR(#{event => gateway_gun_down_during_upgrade, reason => Reason}),
    N = Data#data.reconnect_attempts,
    {next_state, disconnected, Data#data{
        gun_pid = undefined,
        gun_ref = undefined,
        stream_ref = undefined,
        reconnect_attempts = N + 1
    }};
connecting(state_timeout, upgrade_timeout, Data) ->
    ?LOG_ERROR(#{event => gateway_upgrade_timeout}),
    close_connection(Data),
    N = Data#data.reconnect_attempts,
    {next_state, disconnected, Data#data{
        gun_pid = undefined,
        gun_ref = undefined,
        stream_ref = undefined,
        reconnect_attempts = N + 1
    }};
connecting({call, From}, get_session, _Data) ->
    {keep_state_and_data, [{reply, From, {error, not_connected}}]};
connecting(info, _, _Data) ->
    keep_state_and_data.

%% State: connected (waiting for Hello)

-doc """
Gateway state after the websocket opens, waiting for the Hello frame.

Hello starts heartbeating and then identifies a fresh session or resumes the
stored one. Times out back to `disconnected` if Hello never arrives.
""".
connected(enter, _OldState, _Data) ->
    {keep_state_and_data, [{state_timeout, 10_000, hello_timeout}]};
connected(
    info,
    {gun_ws, GunPid, StreamRef, {text, Frame}},
    #data{gun_pid = GunPid, stream_ref = StreamRef} = Data
) ->
    Event = denshi_event:parse(denshi_codec:decode(Frame)),
    case Event#denshi_event.op of
        10 ->
            denshi_heartbeat:start_beating(self(), heartbeat_interval(Event#denshi_event.data)),
            Session = Data#data.session,
            case Session#denshi_session.session_id of
                undefined ->
                    send_identify(Data),
                    {next_state, identified, Data#data{reconnect_attempts = 0}};
                _SessionId ->
                    send_resume(Data),
                    {next_state, resuming, Data#data{reconnect_attempts = 0}}
            end;
        _ ->
            ?LOG_WARNING(#{
                event => gateway_unexpected_op,
                op => Event#denshi_event.op,
                state => connected
            }),
            keep_state_and_data
    end;
connected(state_timeout, hello_timeout, Data) ->
    ?LOG_ERROR(#{event => gateway_hello_timeout}),
    close_connection(Data),
    {next_state, disconnected, Data#data{
        gun_pid = undefined, gun_ref = undefined, stream_ref = undefined
    }};
connected(info, Msg, Data) ->
    handle_common_info(Msg, connected, Data).

%% State: identified (normal operation)

-doc """
Gateway state for a normal identified session.

Handles dispatch frames, heartbeat requests and zombie notifications from
`denshi_heartbeat`, and answers `get_session/0`.
""".
identified(enter, _OldState, _Data) ->
    keep_state_and_data;
identified(
    info,
    {gun_ws, GunPid, StreamRef, {text, Frame}},
    #data{gun_pid = GunPid, stream_ref = StreamRef} = Data
) ->
    Event = denshi_event:parse(denshi_codec:decode(Frame)),
    handle_gateway_event(Event, Data);
identified(info, send_heartbeat, Data) ->
    send_heartbeat(Data),
    keep_state_and_data;
identified(info, zombie_connection, Data) ->
    ?LOG_WARNING(#{event => gateway_zombie_connection}),
    close_connection(Data),
    {next_state, disconnected, Data#data{
        gun_pid = undefined, gun_ref = undefined, stream_ref = undefined
    }};
identified({call, From}, get_session, #data{session = Session}) ->
    {keep_state_and_data, [{reply, From, {ok, Session}}]};
identified(info, Msg, Data) ->
    handle_common_info(Msg, identified, Data).

%% State: resuming

-doc """
Gateway state while resuming a previous session.

Returns to `identified` on RESUMED, or falls back to a fresh identify when the
session is invalidated or the resume times out.
""".
resuming(enter, _OldState, _Data) ->
    {keep_state_and_data, [{state_timeout, 15_000, resume_timeout}]};
resuming(
    info,
    {gun_ws, GunPid, StreamRef, {text, Frame}},
    #data{gun_pid = GunPid, stream_ref = StreamRef} = Data
) ->
    Event = denshi_event:parse(denshi_codec:decode(Frame)),
    case Event of
        #denshi_event{op = 0, name = resumed} ->
            ?LOG_INFO(#{event => gateway_resumed}),
            {next_state, identified, Data};
        #denshi_event{op = 9} ->
            ?LOG_WARNING(#{event => gateway_invalid_session_during_resume}),
            Session = Data#data.session,
            NewSession = Session#denshi_session{session_id = undefined, resume_url = undefined},
            send_identify(Data#data{session = NewSession}),
            {next_state, identified, Data#data{session = NewSession}};
        _ ->
            handle_gateway_event(Event, Data)
    end;
resuming(state_timeout, resume_timeout, Data) ->
    ?LOG_WARNING(#{event => gateway_resume_timeout}),
    Session = Data#data.session,
    NewSession = Session#denshi_session{session_id = undefined, resume_url = undefined},
    send_identify(Data#data{session = NewSession}),
    {next_state, identified, Data#data{session = NewSession}};
resuming(info, send_heartbeat, Data) ->
    send_heartbeat(Data),
    keep_state_and_data;
resuming({call, From}, get_session, _Data) ->
    {keep_state_and_data, [{reply, From, {error, not_connected}}]};
resuming(info, Msg, Data) ->
    handle_common_info(Msg, resuming, Data).

%% Internal: event handling

handle_gateway_event(#denshi_event{op = 0, name = Name, data = EventData, sequence = Seq}, Data) ->
    Session = Data#data.session,
    NewSession =
        case Seq of
            undefined -> Session;
            _ -> Session#denshi_session{sequence = Seq}
        end,
    NewData =
        case Name of
            ready ->
                SessId = maps:get(~"session_id", EventData, undefined),
                ResumeUrl = maps:get(~"resume_gateway_url", EventData, undefined),
                ?LOG_INFO(#{event => gateway_ready, session_id => SessId}),
                Data#data{
                    session = NewSession#denshi_session{
                        session_id = SessId,
                        resume_url = ResumeUrl
                    }
                };
            _ ->
                Data#data{session = NewSession}
        end,
    denshi_dispatcher:dispatch(Name, EventData),
    {keep_state, NewData};
handle_gateway_event(#denshi_event{op = 1}, Data) ->
    send_heartbeat(Data),
    keep_state_and_data;
handle_gateway_event(#denshi_event{op = 7}, Data) ->
    ?LOG_INFO(#{event => gateway_server_requested_reconnect}),
    close_connection(Data),
    {next_state, disconnected, Data#data{
        gun_pid = undefined, gun_ref = undefined, stream_ref = undefined
    }};
handle_gateway_event(#denshi_event{op = 9, data = Resumable}, Data) ->
    Session = Data#data.session,
    case Resumable of
        false ->
            ?LOG_WARNING(#{event => gateway_invalid_session, resumable => false}),
            NewSession = Session#denshi_session{session_id = undefined, resume_url = undefined},
            timer:sleep(1000 + rand:uniform(4000)),
            send_identify(Data#data{session = NewSession}),
            {keep_state, Data#data{session = NewSession}};
        _ ->
            ?LOG_INFO(#{event => gateway_invalid_session, resumable => true}),
            timer:sleep(1000 + rand:uniform(4000)),
            send_resume(Data),
            {next_state, resuming, Data}
    end;
handle_gateway_event(#denshi_event{op = 11}, _Data) ->
    denshi_heartbeat:ack(),
    keep_state_and_data;
handle_gateway_event(#denshi_event{op = Op}, _Data) ->
    ?LOG_DEBUG(#{event => gateway_unhandled_op, op => Op}),
    keep_state_and_data.

handle_common_info(
    {'DOWN', GunRef, process, GunPid, Reason},
    _StateName,
    #data{gun_pid = GunPid, gun_ref = GunRef} = Data
) ->
    ?LOG_ERROR(#{event => gateway_gun_down, reason => Reason}),
    denshi_heartbeat:stop_beating(),
    {next_state, disconnected, Data#data{
        gun_pid = undefined, gun_ref = undefined, stream_ref = undefined
    }};
handle_common_info(
    {gun_ws, GunPid, _StreamRef, {close, Code, Reason}},
    _StateName,
    #data{gun_pid = GunPid} = Data
) ->
    ?LOG_WARNING(#{event => gateway_websocket_closed, code => Code, reason => Reason}),
    denshi_heartbeat:stop_beating(),
    close_connection(Data),
    {next_state, disconnected, Data#data{
        gun_pid = undefined, gun_ref = undefined, stream_ref = undefined
    }};
handle_common_info(
    {gun_error, GunPid, _StreamRef, Reason},
    _StateName,
    #data{gun_pid = GunPid} = Data
) ->
    ?LOG_ERROR(#{event => gateway_gun_error, reason => Reason}),
    denshi_heartbeat:stop_beating(),
    close_connection(Data),
    {next_state, disconnected, Data#data{
        gun_pid = undefined, gun_ref = undefined, stream_ref = undefined
    }};
handle_common_info(_Msg, _StateName, _Data) ->
    keep_state_and_data.

%% Internal: connection helpers

retry(#data{reconnect_attempts = N} = Data) ->
    {repeat_state, Data#data{reconnect_attempts = N + 1}}.

resolve_gateway_url(#data{gateway_url = undefined, session = Session} = Data) ->
    case denshi_rest:get_gateway_bot(Session#denshi_session.token) of
        {ok, #{~"url" := Url}} ->
            {ok, Url, Data#data{gateway_url = Url}};
        {error, _} = Error ->
            Error
    end;
resolve_gateway_url(#data{session = #denshi_session{resume_url = ResumeUrl}} = Data) when
    ResumeUrl =/= undefined
->
    {ok, ResumeUrl, Data};
resolve_gateway_url(#data{gateway_url = Url} = Data) ->
    {ok, Url, Data}.

open_websocket(Url) ->
    #{host := Host} = uri_string:parse(Url),
    Port = 443,
    Path = iolist_to_binary([
        ~"/?v=",
        ?GATEWAY_VERSION,
        ~"&encoding=",
        ?GATEWAY_ENCODING
    ]),
    case
        gun:open(hostname(Host), Port, #{
            protocols => [http],
            transport => tls,
            tls_opts => [
                {verify, verify_peer},
                {cacerts, public_key:cacerts_get()},
                {alpn_advertised_protocols, [<<"http/1.1">>]}
            ]
        })
    of
        {ok, GunPid} ->
            GunRef = monitor(process, GunPid),
            case gun:await_up(GunPid, 10_000) of
                {ok, _Protocol} ->
                    StreamRef = gun:ws_upgrade(GunPid, Path, []),
                    {ok, GunPid, GunRef, StreamRef};
                {error, Reason} ->
                    demonitor(GunRef, [flush]),
                    gun:close(GunPid),
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

-spec hostname(unicode:chardata()) -> string().
hostname(Host) when is_binary(Host) ->
    binary_to_list(Host).

-spec heartbeat_interval(term()) -> non_neg_integer().
heartbeat_interval(#{~"heartbeat_interval" := Interval}) when is_integer(Interval), Interval >= 0 ->
    Interval.

close_connection(#data{gun_pid = undefined}) ->
    ok;
close_connection(#data{gun_pid = GunPid, gun_ref = GunRef}) ->
    demonitor(GunRef, [flush]),
    gun:close(GunPid),
    ok.

send_identify(#data{session = Session} = Data) ->
    Payload = #{
        ~"token" => Session#denshi_session.token,
        ~"intents" => Session#denshi_session.intents,
        ~"properties" => #{
            ~"os" => iolist_to_binary([
                atom_to_list(element(1, os:type())), "/", atom_to_list(element(2, os:type()))
            ]),
            ~"browser" => ~"denshi",
            ~"device" => ~"denshi"
        }
    },
    send_frame(Data, denshi_codec:gateway_frame(2, Payload)).

send_resume(#data{session = Session} = Data) ->
    Payload = #{
        ~"token" => Session#denshi_session.token,
        ~"session_id" => Session#denshi_session.session_id,
        ~"seq" => Session#denshi_session.sequence
    },
    send_frame(Data, denshi_codec:gateway_frame(6, Payload)).

send_heartbeat(Data) ->
    Seq = (Data#data.session)#denshi_session.sequence,
    send_frame(Data, denshi_codec:gateway_frame(1, Seq)).

send_frame(#data{gun_pid = GunPid, stream_ref = StreamRef}, Frame) ->
    gun:ws_send(GunPid, StreamRef, {text, Frame}).
