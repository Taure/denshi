-module(denshi_consumer).

-moduledoc """
Behaviour for modules that handle Discord gateway events.

A consumer declares the events it wants with `events/0`, optionally seeds state
with `init/0`, and receives each matching event in `handle_event/3`. List
consumers under the `consumers` application environment key or pass them to
`denshi_dispatcher:start_link/1`. A crashed handler is logged and the consumer
retains its previous state.
""".

-doc "Initialise the consumer state. Optional; when omitted the initial state is an empty map.".
-callback init() -> {ok, State :: term()}.

-doc "Return the event names (atoms such as `message_create`) this consumer receives.".
-callback events() -> [atom()].

-doc "Handle one event and return the updated consumer state.".
-callback handle_event(Event :: atom(), Data :: map(), State :: term()) ->
    {ok, NewState :: term()}.

-optional_callbacks([init/0]).
