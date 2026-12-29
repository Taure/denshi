-module(denshi_gateway_sup).
-behaviour(supervisor).

-moduledoc """
Supervisor for the gateway connection and its heartbeat process.

Uses `rest_for_one` so a gateway crash also restarts the heartbeat bound to it.
""".

-export([start_link/1]).
-export([init/1]).

-doc "Start the gateway supervisor registered locally, passing `Config` to `denshi_gateway`.".
-spec start_link(map()) -> supervisor:startlink_ret().
start_link(Config) ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, Config).

init(Config) ->
    SupFlags = #{
        strategy => rest_for_one,
        intensity => 5,
        period => 10
    },
    Children = [
        #{
            id => denshi_gateway,
            start => {denshi_gateway, start_link, [Config]},
            restart => permanent,
            type => worker
        },
        #{
            id => denshi_heartbeat,
            start => {denshi_heartbeat, start_link, []},
            restart => permanent,
            type => worker
        }
    ],
    {ok, {SupFlags, Children}}.
