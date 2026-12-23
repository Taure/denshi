-module(denshi_gateway_test).
-include_lib("eunit/include/eunit.hrl").

failed_url_lookup_backs_off_test() ->
    Self = self(),
    ok = stunt:new(denshi_rest, [passthrough]),
    ok = stunt:expect(denshi_rest, get_gateway_bot, fun(_Token) ->
        Self ! lookup,
        {error, nxdomain}
    end),
    {ok, Pid} = denshi_gateway:start_link(#{token => ~"token", intents => []}),
    try
        receive
            lookup -> ok
        after 1000 -> error(no_first_attempt)
        end,
        receive
            lookup -> error(retried_without_backoff)
        after 150 -> ok
        end
    after
        stop(Pid),
        stunt:unload(denshi_rest)
    end.

stop(Pid) ->
    Ref = monitor(process, Pid),
    unlink(Pid),
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    end.
