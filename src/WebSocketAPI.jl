module WebSocketAPI

    using HTTP, JSON, Dates, SHA, URIs, UUIDs
    import HTTP.WebSockets

    using ..Config, ..Signature, ..Types, ..Filters, ..RESTAPI, ..RateLimiter, ..Account, ..Events, ..Errors
    using ..RateLimiter: backoff_delay, EndpointCost, ws_method_cost

    # Binance pings the WebSocket API connection roughly every 20 seconds, and the
    # client additionally sends its own ping frame every `heartbeat_interval`
    # (60s) which the server answers with a pong. 180 seconds of complete inbound
    # silence therefore means the connection is dead — HTTP.jl reports the idle
    # timeout as a 1006 close so the reconnect loop can re-dial instead of
    # blocking forever on a socket that will never produce another frame. Kept at
    # 3× the heartbeat so a single delayed pong cannot tear down a healthy session.
    const WS_READ_IDLE_TIMEOUT = 180

    # ✨✨ 关键步骤 ✨✨
    # 使用 import 关键字，将 RESTAPI.place_order 函数本身引入当前作用域, 为它添加新方法，
    # 而不是创建一个新函数, 只导出自己的类型，不要导出 place_order，因为它不属于这里
    import ..RESTAPI: place_order, cancel_order

    const EVENT_TYPE_MAP = Dict{String,Type}(
        "outboundAccountPosition" => OutboundAccountPosition,
        "executionReport" => ExecutionReport,
        "balanceUpdate" => BalanceUpdate,
        "listStatus" => ListStatus,
        "eventStreamTerminated" => EventStreamTerminated,
        "serverShutdown" => ServerShutdown
    )

    struct EventCallback{F}
        callback::F
    end

    @inline (callback::EventCallback{F})(event) where {F} = callback.callback(event)

    kline_row(k::Kline) = (
        open_time = floor(k.open_time, Second),
        open = k.open,
        high = k.high,
        low = k.low,
        close = k.close,
        base_volume = k.base_volume,
        close_time = floor(k.close_time, Second),
        quote_volume = k.quote_volume,
        number_of_trades = k.number_of_trades,
        taker_base_volume = k.taker_base_volume,
        taker_quote_volume = k.taker_quote_volume,
        ignore = k.ignore,
    )

    kline_rows(klines::Vector{Kline}) = [kline_row(kline) for kline in klines]

    # Client and Connection
    export WebSocketClient, connect!, disconnect!, on_event, ensure_connected!,
           remove_event_handler, clear_event_handlers, get_rate_limit_status, 
           get_order_rate_limits

    # Session Management
    export session_logon, session_status, session_logout

    # General Methods
    export ping, time, exchangeInfo

    # Market Data
    export depth, trades_recent, trades_historical, block_trades_historical,
        trades_aggregate, klines, ui_klines,
        avg_price, ticker_24hr, ticker_trading_day, ticker, ticker_price, ticker_book,
        execution_rules, reference_price, reference_price_calculation

    # Trading
    export test_order, order_status, cancel_replace_order,
        amend_order, cancel_all_orders

    # Order Lists
    export place_oco_order, place_oto_order, place_otoco_order, place_opo_order, place_opoco_order,
        cancel_order_list, order_list_status, open_order_lists_status, all_order_lists

    # SOR (Smart Order Routing)
    export place_sor_order, test_sor_order

    # Account
    export account_status, account_rate_limits_orders, orders_open, all_orders, my_trades,
        open_orders_status, all_orders, my_prevented_matches, my_allocations,
        account_commission, order_amendments, my_filters

    # User Data Stream
    export user_data_stream_start, user_data_stream_ping, user_data_stream_stop,
        userdata_stream_subscribe, userdata_stream_unsubscribe, session_subscriptions,
        userdata_stream_subscribe_signature, userdata_stream_filter, userdata_stream_filter_json,
        userdata_stream_signature_payload

    mutable struct WebSocketClient
        config::BinanceConfig
        signer::Signature.BinanceSigner
        base_url::String
        ws_connection::Union{WebSockets.WebSocket,Nothing}  # Typed WebSocket connection
        rate_limiter::BinanceRateLimit
        # `JSON.parse` always yields this concrete instantiation for a JSON object;
        # naming it keeps the channel element type concrete.
        responses::Dict{String,Channel{JSON.Object{String,Any}}}
        responses_lock::ReentrantLock
        ws_callbacks::Dict{String,EventCallback} # For user data stream events
        callbacks_lock::ReentrantLock
        time_offset::Int64
        is_authenticated::Bool
        should_reconnect::Bool
        reconnect_task::Union{Task,Nothing}
        reconnect_lock::ReentrantLock
        heartbeat_task::Union{Task,Nothing}
        heartbeat_interval::Int # Interval in seconds for heartbeat pings
        # Filter of the last successful `userdata_stream_subscribe`, in canonical
        # form, so the automatic re-subscribe after a reconnect keeps it.
        user_data_filter::Union{Nothing,Vector{Pair{String,Vector{String}}}}

        function WebSocketClient(config_path::String="config.toml")
            config = from_toml(config_path)

            signer = Signature.create_signer(config)

            base_url = config.testnet ? "wss://ws-api.testnet.binance.vision/ws-api/v3" : "wss://ws-api.binance.com:443/ws-api/v3"
            if !config.ws_return_rate_limits
                base_url *= "?returnRateLimits=false"
            end

            rate_limiter = shared_rate_limiter(config)
            client = new(
                config, signer, base_url, nothing, rate_limiter,
                Dict{String,Channel{JSON.Object{String,Any}}}(), ReentrantLock(),
                Dict{String,EventCallback}(), ReentrantLock(), 0, false, true, nothing,
                ReentrantLock(), nothing, 60, nothing,
            )

            # Initialize time offset to 0. This will be synchronized with the server after the WebSocket connection is established.
            # We don't assume any timezone offset, letting the synchronization handle the actual difference
            client.time_offset = 0

            return client
        end
    end

    @inline function network_timeout(client::WebSocketClient)
        return max(client.config.timeout, 1)
    end

    function take_response!(response_channel::Channel, timeout::Real, method::String, request_id::String)
        timeout >= 0 || throw(ArgumentError("timeout must be non-negative"))
        isready(response_channel) && return take!(response_channel)
        # Block on the channel instead of polling it. `put!` from the socket reader
        # wakes this task immediately, whereas the previous 50 ms poll loop added
        # up to 50 ms to every request round-trip. A timer bounds the wait by
        # closing the channel, which makes the blocked `take!` throw
        # `InvalidStateException` (a closed-but-non-empty channel still yields its
        # buffered response first, so a reply racing the deadline is not lost).
        timer = Timer(_ -> close(response_channel), timeout)
        try
            return take!(response_channel)
        catch err
            if err isa InvalidStateException && !isopen(response_channel)
                error("Timed out after $timeout seconds waiting for WebSocket API response to '$method' (id=$request_id)")
            end
            rethrow()
        finally
            close(timer)
        end
    end

    function get_response_channel(client::WebSocketClient, request_id::String)
        return lock(client.responses_lock) do
            get(client.responses, request_id, nothing)
        end
    end

    function get_event_callback(client::WebSocketClient, event_type::String)
        return lock(client.callbacks_lock) do
            get(client.ws_callbacks, event_type, nothing)
        end
    end

    function has_event_callbacks(client::WebSocketClient)
        return lock(client.callbacks_lock) do
            !isempty(client.ws_callbacks)
        end
    end

    """
        get_rate_limit_status(client::WebSocketClient)
    
    Get current rate limit status from the exchange.
    
    Returns the current usage for all rate limit types.
    """
    function get_rate_limit_status(client::WebSocketClient)
        # Use exchangeInfo to get current limits
        response = send_request(client, "exchangeInfo", Dict{String,Any}(); return_full_response=true)
        
        if haskey(response, :rateLimits)
            return response.rateLimits
        else
            @warn "No rate limit information in response"
            return nothing
        end
    end
    
    """
        get_order_rate_limits(client::WebSocketClient)
    
    Query current order count usage for all rate limiters.
    This is an alias for account_rate_limits_orders for consistency.
    """
    function get_order_rate_limits(client::WebSocketClient)
        return account_rate_limits_orders(client)
    end
    
    # --- Helper Functions ---
    
    """
        get_timestamp(client::WebSocketClient)
    
    Get current timestamp in milliseconds, adjusted for time offset.
    """
    function get_timestamp(client::WebSocketClient)
        # Use UTC time directly
        timestamp = Int(round(datetime2unix(now(Dates.UTC)) * 1000)) + client.time_offset
        return timestamp
    end
    
    """
        add_optional_params!(params::Dict{String,Any}, args::Pair...)
    
    Helper function to add optional parameters to a request dictionary.
    Automatically converts numeric values to strings for price/quantity fields.
    """
    function add_optional_params!(params::Dict{String,Any}, args::Pair...)
        for (key, value) in args
            key_str = string(key)
            if !isnothing(value)
                if isa(value, String) && !isempty(value)
                    params[key_str] = value
                elseif isa(value, Number)
                    # Convert price/quantity related fields to strings
                    if occursin(r"(?i)(price|qty|quantity)", key_str)
                        params[key_str] = string(value)
                    else
                        params[key_str] = value
                    end
                elseif !isa(value, String)  # For non-string, non-number types
                    params[key_str] = value
                end
            end
        end
        return params
    end

    function connect!(client::WebSocketClient)
        return lock(client.reconnect_lock) do
            if !isnothing(client.reconnect_task) && !istaskdone(client.reconnect_task)
                return client.reconnect_task
            end
            return start_connection_task!(client)
        end
    end

    function start_connection_task!(client::WebSocketClient, open_websocket=WebSockets.open)
        retry_limit = client.config.max_reconnect_attempts
        retry_limit >= 0 || throw(ArgumentError("max_reconnect_attempts must be >= 0"))
        # Check connection rate limit (300 connections per 5 minutes per IP)
        check_and_wait(client.rate_limiter, "CONNECTIONS")
        
        client.should_reconnect = true
        client.reconnect_task = errormonitor(@async begin
            retries = 0
            while client.should_reconnect
                try
                    timeout = network_timeout(client)
                    # Each re-dial consumes one of the 300 connections allowed per
                    # 5 minutes per IP, so reserve a slot on every attempt rather
                    # than only for the first connect.
                    retries > 0 && check_and_wait(client.rate_limiter, "CONNECTIONS")
                    client.should_reconnect || break
                    # An empty proxy in config.toml means "use the standard proxy
                    # environment variables" (HTTP.jl's default), not "direct".
                    # `read_idle_timeout` bounds inbound inactivity after the
                    # upgrade so a silently dropped TCP connection surfaces as a
                    # 1006 close instead of blocking the reader forever.
                    open_kwargs = isempty(client.config.proxy) ?
                        (; connect_timeout=timeout, request_timeout=timeout,
                           read_idle_timeout=WS_READ_IDLE_TIMEOUT) :
                        (; connect_timeout=timeout, request_timeout=timeout,
                           read_idle_timeout=WS_READ_IDLE_TIMEOUT, proxy=client.config.proxy)
                    open_websocket(client.base_url; open_kwargs...) do ws
                        client.should_reconnect || return
                        retries = 0
                        client.ws_connection = ws
                        active() = client.should_reconnect && client.ws_connection === ws && !WebSockets.isclosed(ws)
                        @info "Successfully connected to WebSocket API."
                        
                        # Start heartbeat task using WebSocket ping frames
                        client.heartbeat_task = errormonitor(@async begin
                            @info "Starting heartbeat task with $(client.heartbeat_interval) second interval"
                            while active()
                                try
                                    sleep(client.heartbeat_interval)
                                    if active()
                                        # Send WebSocket ping frame (not API ping method)
                                        WebSockets.ping(ws)
                                        @debug "WebSocket ping frame sent successfully"
                                    end
                                catch e
                                    @warn "WebSocket ping failed: $e"
                                    # Connection might be broken, the main loop will handle reconnection
                                    break
                                end
                            end
                            @info "Heartbeat task stopped"
                        end)

                        # Spawn a setup task that runs in the background, allowing the main loop to listen immediately
                        errormonitor(@async begin
                            # Synchronize time with server with retries
                            max_retries = 3
                            retry_count = 0
                            synchronized = false

                            while active() && retry_count < max_retries && !synchronized
                                try
                                    server_time_response = time(client)
                                    active() || return
                                    server_time = server_time_response.serverTime
                                    local_time = Int(round(datetime2unix(now(Dates.UTC)) * 1000))
                                    client.time_offset = server_time - local_time
                                    @info "Time synchronized with server. Offset: $(client.time_offset)ms"
                                    synchronized = true
                                catch e
                                    active() || return
                                    retry_count += 1
                                    if retry_count < max_retries
                                        @warn "Failed to synchronize time (attempt $retry_count/$max_retries): $e. Retrying in 2 seconds..."
                                        sleep(2)
                                    else
                                        @error "Could not synchronize time with Binance server after $max_retries attempts. Using offset: $(client.time_offset)ms. Error: $e"
                                    end
                                end
                            end

                            if active() && client.is_authenticated
                                try
                                    session_logon(client)
                                    active() || return
                                    @info "Session re-authenticated successfully after reconnect."

                                    # Automatically re-subscribe to user data stream if callbacks are registered
                                    if has_event_callbacks(client)
                                        try
                                            # Carry the filter of the previous subscription over;
                                            # without it the new session would deliver every event.
                                            userdata_stream_subscribe(client; filter=client.user_data_filter)
                                            @info "Automatically re-subscribed to user data stream." filter=client.user_data_filter
                                        catch e_subscribe
                                            @warn "Failed to automatically re-subscribe to user data stream: $e_subscribe"
                                        end
                                    end
                                catch e
                                    active() || return
                                    @warn "Failed to re-authenticate session after reconnect: $e"
                                    client.is_authenticated = false
                                end
                            end
                        end)

                        # The main connection task immediately starts listening for messages
                        for msg in ws
                            try
                                # Check if this is a binary frame (SBE format - future support)
                                if isa(msg, Vector{UInt8})
                                    @warn "Received binary frame (SBE format). SBE support not yet implemented."
                                    continue
                                end
                                
                                # Parse JSON message
                                data = JSON.parse(msg)

                                # Check if this is a response to a request
                                request_id = haskey(data, :id) ? string(data.id) : ""
                                response_channel = isempty(request_id) ? nothing : get_response_channel(client, request_id)
                                if response_channel !== nothing
                                    # The waiter closes its channel when its
                                    # deadline expires; a late reply must not take
                                    # down the reader loop.
                                    if isopen(response_channel)
                                        try
                                            put!(response_channel, data)
                                        catch put_error
                                            put_error isa InvalidStateException || rethrow()
                                            @debug "Dropping response for a request that already timed out" request_id
                                        end
                                    else
                                        @debug "Dropping response for a request that already timed out" request_id
                                    end
                                # Check if this is a user data stream event
                                else
                                    event_payload = nothing
                                    # Check for wrapped event format first
                                    if haskey(data, :event) && data.event isa AbstractDict && haskey(data.event, :e)
                                        event_payload = data.event
                                    # Then check for unwrapped event format (like in user data streams)
                                    elseif haskey(data, :e)
                                        event_payload = data
                                    end

                                    if !isnothing(event_payload)
                                        event_type = string(event_payload[:e])
                                        if event_type == "serverShutdown"
                                            event_struct = to_struct(ServerShutdown, event_payload)
                                            callback = get_event_callback(client, event_type)
                                            if callback !== nothing
                                                try
                                                    callback(event_struct)
                                                catch e
                                                    @error "Error in event callback for '$event_type': $e"
                                                end
                                            end
                                            handle_server_shutdown!(client, event_struct)
                                        elseif (callback = get_event_callback(client, event_type)) !== nothing
                                            try
                                                event_struct = to_struct(EVENT_TYPE_MAP[event_type], event_payload)
                                                callback(event_struct)
                                            catch e
                                                @error "Error in event callback for '$event_type': $e"
                                            end
                                        elseif event_type == "eventStreamTerminated"
                                            event_struct = to_struct(EventStreamTerminated, event_payload)
                                            handle_event_stream_terminated!(client, event_struct)
                                        else
                                            @warn "Received unhandled event of type '$(event_type)'"
                                        end
                                    else
                                        @debug "Received message without handler: $data"
                                    end
                                end
                            catch e
                                if e isa WebSockets.WebSocketError || e isa EOFError
                                    @info "WebSocket connection closed."
                                    break
                                else
                                    @error "Error processing message: $e"
                                end
                            end
                        end
                    end
                catch e
                    if e isa InterruptException || !client.should_reconnect
                        @info "WebSocket API task stopped"
                        client.should_reconnect = false
                    else
                        @error "WebSocket connection error: $e"
                    end
                finally
                    # Stop heartbeat task if running
                    if !isnothing(client.heartbeat_task) && !istaskdone(client.heartbeat_task)
                        @debug "Stopping heartbeat task"
                    end
                    client.heartbeat_task = nothing
                    client.ws_connection = nothing
                    # NOTE: `is_authenticated` is intentionally left untouched here
                    # — the setup task uses it after a reconnect to decide whether
                    # to replay `session.logon` and re-subscribe the user stream.
                    if client.should_reconnect && retries < retry_limit
                        # Jittered exponential backoff: a Binance-side outage
                        # otherwise makes every client re-dial in lockstep and
                        # burn the 300-connections-per-5-minutes budget.
                        retries += 1
                        delay = backoff_delay(client.config.reconnect_delay, retries)
                        @info "Attempting to reconnect in $(round(delay, digits=2)) seconds... (Attempt $retries of $retry_limit)"
                        sleep(delay)
                    elseif client.should_reconnect
                        @error "Maximum reconnect attempts reached. Giving up."
                        client.should_reconnect = false
                    end
                end
            end
        end)
        return client.reconnect_task
    end

    """
        on_event(client::WebSocketClient, event_type::String, callback::Function)
    
    Register a callback function for a specific user data stream event type.
    
    # Arguments
    - `client`: WebSocket client instance
    - `event_type`: Event type string (e.g., "outboundAccountPosition", "executionReport")
    - `callback`: Function to call when event is received. Will receive the event payload.
    
    # Event Format
    Events are sent as JSON with structure:
    ```json
    {
        "event": {
            "e": "eventType",
            "E": eventTime,
            // ... event-specific fields
        }
    }
    ```
    
    The callback receives only the inner event object (data.event).
    
    # Example
    ```julia
    on_event(client, "executionReport") do event
        println("Order update: ", event)
    end
    ```
    
    # Common Event Types
    - "outboundAccountPosition": Account balance update
    - "balanceUpdate": Balance change from deposits/withdrawals
    - "executionReport": Order update
    - "listStatus": Order list update
    
    See Binance documentation for complete list of event types.
    """
    function on_event(client::WebSocketClient, event_type::String, callback)
        lock(client.callbacks_lock) do
            client.ws_callbacks[event_type] = EventCallback(callback)
        end
        @info "Registered callback for event type '$event_type'."
    end
    
    function handle_event_stream_terminated!(client::WebSocketClient, event::EventStreamTerminated)
        event_time = unix2datetime(event.E / 1000)
        @info "User data stream terminated" event_time event_type=event.e
        @info "Reconnect or resubscribe the user data stream as needed." reconnect_enabled=client.should_reconnect
    end

    function handle_server_shutdown!(client::WebSocketClient, event::ServerShutdown)
        event_time = unix2datetime(event.E / 1000)
        # `T` (announced shutdown time) is being rolled out; absent on older servers.
        shutdown_time = isnothing(event.T) ? nothing : unix2datetime(event.T / 1000)
        @warn "Server shutdown event received. Closing WebSocket API connection for reconnect." event_time shutdown_time
        if !isnothing(client.ws_connection) && !WebSockets.isclosed(client.ws_connection)
            try
                close(client.ws_connection)
            catch close_error
                @warn "Error while closing WebSocket API connection after serverShutdown: $close_error"
            end
        end
    end
    
    """
        remove_event_handler(client::WebSocketClient, event_type::String)
    
    Remove a previously registered event handler.
    """
    function remove_event_handler(client::WebSocketClient, event_type::String)
        removed = lock(client.callbacks_lock) do
            return pop!(client.ws_callbacks, event_type, nothing) !== nothing
        end
        if removed
            @info "Removed callback for event type '$event_type'."
        else
            @warn "No callback registered for event type '$event_type'."
        end
    end
    
    """
        clear_event_handlers(client::WebSocketClient)
    
    Remove all registered event handlers.
    """
    function clear_event_handlers(client::WebSocketClient)
        lock(client.callbacks_lock) do
            empty!(client.ws_callbacks)
        end
        @info "Cleared all event callbacks."
    end

    function disconnect!(client::WebSocketClient)
        client.should_reconnect = false
        if !isnothing(client.ws_connection)
            try
                close(client.ws_connection)
            catch e
                @warn "Error while closing WebSocket connection: $e"
            end
        end
        client.ws_connection = nothing
        client.is_authenticated = false
        if !isnothing(client.reconnect_task)
            wait(client.reconnect_task)
            client.reconnect_task = nothing
        end
        @info "WebSocket API connection closed."
    end

    function ensure_connected!(client::WebSocketClient)
        lock(client.reconnect_lock) do
            # If connection is already established, do nothing.
            if !isnothing(client.ws_connection) && !WebSockets.isclosed(client.ws_connection)
                return
            end

            # If no connection task is running, start one.
            if isnothing(client.reconnect_task) || istaskdone(client.reconnect_task)
                connect!(client)
                # Wait for connection to establish
                wait_time = 0
                timeout = network_timeout(client)
                while isnothing(client.ws_connection) && wait_time < timeout
                    sleep(0.5)
                    wait_time += 0.5
                end
                if isnothing(client.ws_connection)
                    error("Failed to establish WebSocket connection after $timeout seconds")
                end
            end
        end
    end

    function handle_ws_error(client::WebSocketClient, response)
        status = response.status
        
        # Check if error field exists (it should for all error responses)
        if !haskey(response, :error)
            @error "Invalid error response format: missing 'error' field"
            throw(BinanceError(status, -1, "Invalid error response format"))
        end
        
        error_data = response.error
        code = haskey(error_data, :code) ? error_data.code : -1
        msg = haskey(error_data, :msg) ? error_data.msg : "Unknown error"

        # Handle specific status codes according to Binance spec
        if status == 401 # Unauthorized
            client.is_authenticated = false
            @warn "WebSocket session authentication failed or was revoked (status 401)."
            throw(UnauthorizedError(code, msg))
        elseif status == 403
            # Web Application Firewall block
            throw(WAFViolationError())
        elseif status == 409
            # Partial success/failure
            throw(CancelReplacePartialSuccess(code, msg))
        elseif status == 418
            # Auto-banned for rate limit violations
            if haskey(error_data, :data) && haskey(error_data.data, :retryAfter)
                retry_after = error_data.data.retryAfter
                set_backoff!(client.rate_limiter, retry_after)
            end
            throw(IPAutoBannedError())
        elseif status == 429
            # Rate limit exceeded
            if haskey(error_data, :data) && haskey(error_data.data, :retryAfter)
                retry_after = error_data.data.retryAfter
                set_backoff!(client.rate_limiter, retry_after)
            end
            throw(RateLimitError(code, msg))
        elseif 400 <= status < 500
            # Client error
            throw(MalformedRequestError(code, msg))
        elseif 500 <= status < 600
            # Server error - execution status unknown!
            @warn "Binance Server Error (status=$status, code=$code, msg=\"$msg\"). Execution status is UNKNOWN - request might have succeeded!"
            throw(BinanceServerError(status, code, msg))
        else
            # Unknown status
            throw(BinanceError(status, code, msg))
        end
    end

    """
        send_request(client, method, params; kwargs...)
    
    Send a request to Binance WebSocket API.
    
    # Arguments
    - `client`: WebSocket client instance
    - `method`: API method name (e.g., "order.place", "ping")
    - `params`: Request parameters (will be omitted if empty)
    
    # Keyword Arguments
    - `return_rate_limits`: Include rate limit info in response
    - `return_full_response`: Return full response instead of just result
    - `api_version`: API version prefix (e.g., "v3")
    - `request_id_type`: Type of request ID (:uuid, :timestamp, :sequential)
    """
    function send_request(
        client::WebSocketClient, method::String, params::Dict{String,Any}; 
        return_rate_limits::Union{Bool,Nothing}=nothing, return_full_response::Bool=false, 
        api_version::String="", request_id_type::Symbol=:uuid
        )
        ensure_connected!(client)

        # Charge the documented weight for this method, the unfilled-order count
        # where it applies, and one RAW_REQUESTS unit.
        #
        # The old hardcoded `zero_weight_methods` list charged every non-order
        # method a flat 1 against REQUEST_WEIGHT, so `exchangeInfo` (20),
        # `account.status` (20) and `myFilters` (40) all counted as one. It also
        # skipped REQUEST_WEIGHT entirely for the order methods, which is only
        # correct when the request succeeds — a failed one is still charged.
        cost = ws_method_cost(method, params)
        reservation = check_and_wait(client.rate_limiter, cost)
        settled = false

        # Generate request ID based on specified type
        request_id = if request_id_type == :uuid
            string(uuid4())
        elseif request_id_type == :timestamp
            string(Int(round(datetime2unix(now()) * 1000)))
        elseif request_id_type == :sequential
            string(Int(round(Base.time() * 1000000)))  # Microsecond precision for uniqueness
        else
            throw(ArgumentError("Invalid request_id_type: $request_id_type"))
        end
        
        # Add version prefix if specified
        full_method = isempty(api_version) ? method : "$api_version/$method"

        # Create a channel to wait for the response
        response_channel = Channel{JSON.Object{String,Any}}(1)
        lock(client.responses_lock) do
            client.responses[request_id] = response_channel
        end

        # Add returnRateLimits parameter if specified
        if !isnothing(return_rate_limits)
            params["returnRateLimits"] = return_rate_limits
        end

        # Build request - omit params if empty (as per Binance spec)
        request = if isempty(params)
            Dict(
                "id" => request_id,
                "method" => full_method
            )
        else
            Dict(
                "id" => request_id,
                "method" => full_method,
                "params" => params
            )
        end

        try
            # Check connection before sending
            if isnothing(client.ws_connection) || WebSockets.isclosed(client.ws_connection)
                error("WebSocket connection is not available")
            end
            
            WebSockets.send(client.ws_connection, JSON.json(request))

            response = take_response!(response_channel, network_timeout(client), method, request_id)
            
            # Always update rate limits if present
            if haskey(response, :rateLimits)
                update_limits!(client.rate_limiter, response.rateLimits)
            end

            if response.status == 200
                # Success — release the weight for the endpoints the exchange stopped
                # charging on success (2026-04-02). ORDERS and RAW_REQUESTS stand.
                finalize_request!(reservation, true)
                settled = true
                # result field is mandatory according to spec
                if return_full_response
                    return response
                end
                return response.result
            else
                # Failed request: the documented weight is still charged, so the
                # reservation is left as it stands.
                finalize_request!(reservation, false)
                settled = true
                handle_ws_error(client, response)
            end

        catch e
            @error "Failed to send request or receive response: $e"
            rethrow(e)
        finally
            # A send failure or response timeout may still have reached the
            # matching engine, so keep the pessimistic charge.
            settled || finalize_request!(reservation, false)
            # Clean up the response channel
            lock(client.responses_lock) do
                delete!(client.responses, request_id)
            end
        end
    end

    """
        send_signed_request(client, method, params; kwargs...)
    
    Send a signed request to Binance WebSocket API.
    
    If the session is authenticated (via session.logon), only timestamp is required.
    Otherwise, full signature with apiKey and signature parameters is needed.
    
    # Security Types
    - NONE: Public market data (no signature required)
    - TRADE: Trading operations (requires signature)
    - USER_DATA: Account information (requires signature)
    - USER_STREAM: User data stream management (requires API key but no signature for listen key operations)
    
    # Arguments
    - `client`: WebSocket client instance
    - `method`: API method name
    - `params`: Request parameters
    
    # Keyword Arguments
    - `return_full_response`: Return full response instead of just result
    - `api_version`: API version prefix
    - `override_api_key`: Override the authenticated API key for this request
    - `override_signature`: Use explicit signature for this request
    """
    function send_signed_request(
        client::WebSocketClient, method::String, params::Dict{String,Any};
        return_full_response::Bool=false, api_version::String="",
        override_api_key::String="", override_signature::Bool=false
        )
        # Ensure time is synchronized before signed requests
        # If time offset is 0 (not yet synchronized), try to sync now
        if client.time_offset == 0
            try
                # Attempt quick time sync
                server_time_response = time(client)
                server_time = server_time_response.serverTime
                local_time = Int(round(datetime2unix(now(Dates.UTC)) * 1000))
                client.time_offset = server_time - local_time
                @debug "Quick time sync performed. Offset: $(client.time_offset)ms"
            catch e
                @debug "Quick time sync failed, proceeding with offset=0: $e"
            end
        end

        # Session.logon has special parameter handling
        if method == "session.logon"
            params_to_sign = Dict{String,Any}(
                "apiKey" => client.config.api_key,
                "timestamp" => get_timestamp(client),
                "recvWindow" => client.config.recv_window,
            )
            query_string = RESTAPI.build_query_string(params_to_sign)
            signature = Signature.sign_message(client.signer, query_string)

            # Logon requires the full set of parameters
            request_params = params_to_sign
            request_params["signature"] = signature

            return send_request(client, method, request_params; return_full_response=return_full_response, api_version=api_version)
        end
        
        # Always add timestamp and recvWindow
        params["timestamp"] = get_timestamp(client)
        # The recvWindow parameter is used to specify the number of milliseconds after the timestamp that the request is valid for.
        # If the request is received after recvWindow milliseconds from the timestamp, it will be rejected.
        # The value of recvWindow can be up to 60000. It now supports microseconds.
        params["recvWindow"] = client.config.recv_window
        
        # Check if we need to add apiKey and signature
        if client.is_authenticated && !override_signature && isempty(override_api_key)
            # Session is authenticated, only timestamp is needed. No need to add apiKey and signature
            @debug "Using authenticated session, skipping apiKey and signature"
        else
            # Not authenticated or explicit override requested. Add apiKey (use override if provided)
            api_key = isempty(override_api_key) ? client.config.api_key : override_api_key
            params["apiKey"] = api_key
            
            # Add signature
            query_string = RESTAPI.build_query_string(params)
            params["signature"] = Signature.sign_message(client.signer, query_string)
        end

        return send_request(client, method, params; return_full_response=return_full_response, api_version=api_version)
    end

    # --- Session Management ---

    function session_logon(client::WebSocketClient)
        if client.config.signature_method != "ED25519"
            @warn "Session logon is only officially supported for Ed25519 signature method."
        end
        response = send_signed_request(client, "session.logon", Dict{String,Any}())
        client.is_authenticated = true # Assume success if no exception is thrown
        # Response is already parsed, just convert to WebSocketConnection type
        # Handle potential nothing values from response
        return WebSocketConnection(
            something(get(response, "apiKey", nothing), ""),
            something(get(response, "authorizedSince", nothing), 0),
            something(get(response, "connectedSince", nothing), 0),
            something(get(response, "returnRateLimits", nothing), false),
            something(get(response, "serverTime", nothing), 0),
            something(get(response, "userDataStream", nothing), false)
        )
    end

    function session_status(client::WebSocketClient)
        # No authentication required - works on any connection
        response = send_request(client, "session.status", Dict{String,Any}())
        # Response is already parsed, just convert to WebSocketConnection type
        # Handle potential nothing values from response
        return WebSocketConnection(
            something(get(response, "apiKey", nothing), ""),
            something(get(response, "authorizedSince", nothing), 0),
            something(get(response, "connectedSince", nothing), 0),
            something(get(response, "returnRateLimits", nothing), false),
            something(get(response, "serverTime", nothing), 0),
            something(get(response, "userDataStream", nothing), false)
        )
    end

    function session_logout(client::WebSocketClient)
        if !isnothing(client.ws_connection) && !WebSockets.isclosed(client.ws_connection)
            try
                # No authentication required - works on any connection
                response = send_request(client, "session.logout", Dict{String,Any}())
                client.is_authenticated = false
                # Response is already parsed, just convert to WebSocketConnection type
                # Handle potential nothing values from response
                return WebSocketConnection(
                    something(get(response, "apiKey", nothing), ""),
                    something(get(response, "authorizedSince", nothing), 0),
                    something(get(response, "connectedSince", nothing), 0),
                    something(get(response, "returnRateLimits", nothing), false),
                    something(get(response, "serverTime", nothing), 0),
                    something(get(response, "userDataStream", nothing), false)
                )
            catch e
                @warn "Failed to send session.logout, likely because the connection was already closed. Proceeding with disconnection. Error: $e"
            end
        else
            @info "WebSocket connection already closed. Skipping session.logout."
        end
        client.is_authenticated = false
        return nothing # Or some other indicator of a skipped logout
    end

    # --- General Methods ---

    function ping(client::WebSocketClient)
        return send_request(client, "ping", Dict{String,Any}())
    end

    function time(client::WebSocketClient)
        return send_request(client, "time", Dict{String,Any}())
    end

    function exchangeInfo(client::WebSocketClient; 
        symbol::String="",
        symbols::Union{Vector{String},Nothing}=nothing, 
        permissions::Union{Vector{String},Nothing}=nothing,
        showPermissionSets::Union{Bool,Nothing}=nothing,
        symbolStatus::String=""
        )

        params = Dict{String,Any}()
        
        # Only one of symbol, symbols, permissions can be specified
        param_count = 0
        if !isempty(symbol)
            params["symbol"] = symbol
            param_count += 1
        end
        if !isnothing(symbols)
            params["symbols"] = symbols
            param_count += 1
        end
        if !isnothing(permissions)
            params["permissions"] = permissions
            param_count += 1
        end
        
        if param_count > 1
            throw(ArgumentError("Only one of symbol, symbols, or permissions parameters can be specified"))
        end
        
        if !isnothing(showPermissionSets)
            params["showPermissionSets"] = showPermissionSets
        end
        
        if !isempty(symbolStatus)
            if !isempty(symbol) || !isnothing(symbols)
                throw(ArgumentError("symbolStatus cannot be used in combination with symbol or symbols"))
            end
            if !(symbolStatus in ("TRADING", "HALT", "BREAK", "CANCEL_ONLY"))
                throw(ArgumentError("Invalid symbolStatus. Valid values: TRADING, HALT, BREAK, CANCEL_ONLY"))
            end
            params["symbolStatus"] = symbolStatus
        end
        
        response = send_request(client, "exchangeInfo", params)

        return to_struct(ExchangeInfo, response)
    end

    # --- Market Data Requests ---

    function depth(client::WebSocketClient, symbol::String; limit::Int=100, symbolStatus::String="")
        # Validate limit values
        if limit < 1 || limit > 7500
            throw(ArgumentError("Limit for depth must be between 1 and 7500"))
        end

        params = Dict{String,Any}("symbol" => symbol)
        if limit != 100
            params["limit"] = limit
        end

        if !isempty(symbolStatus)
            params["symbolStatus"] = symbolStatus
        end

        response = send_request(client, "depth", params)
        return to_struct(OrderBook, response)
    end

    function trades_recent(client::WebSocketClient, symbol::String; limit::Int=500)
        # Validate limit
        if limit < 1 || limit > 1000
            throw(ArgumentError("Limit must be between 1 and 1000 for recent trades"))
        end
        
        params = Dict{String,Any}("symbol" => symbol)
        if limit != 500
            params["limit"] = limit
        end
        response = send_request(client, "trades.recent", params)
        return to_struct(Vector{MarketTrade}, response)
    end

    function trades_historical(client::WebSocketClient, symbol::String; from_id::Union{Int,Nothing}=nothing, limit::Int=500)
        # Validate limit
        if limit < 1 || limit > 1000
            throw(ArgumentError("Limit must be between 1 and 1000 for historical trades"))
        end

        params = Dict{String,Any}("symbol" => symbol)
        if !isnothing(from_id)
            params["fromId"] = from_id
        end
        if limit != 500
            params["limit"] = limit
        end
        response = send_request(client, "trades.historical", params)
        return to_struct(Vector{MarketTrade}, response)
    end

    """
        block_trades_historical(client, symbol, from_id; limit=500)

    Query historical block trades via WebSocket API (`blockTrades.historical`).
    Block trades are large off-book trades matched against a separate liquidity pool.

    Method introduced 2026-05-08.

    # Required Parameters
    - `symbol`: Trading pair (e.g., "BTCUSDT")
    - `from_id`: Block trade ID to fetch from (mandatory)

    # Optional Parameters
    - `limit`: 1–1000, default 500

    # Weight
    25
    """
    function block_trades_historical(client::WebSocketClient, symbol::String, from_id::Int; limit::Int=500)
        if limit < 1 || limit > 1000
            throw(ArgumentError("Limit must be between 1 and 1000 for historical block trades"))
        end

        params = Dict{String,Any}(
            "symbol" => symbol,
            "fromId" => from_id
        )
        if limit != 500
            params["limit"] = limit
        end
        response = send_request(client, "blockTrades.historical", params)
        return to_struct(Vector{BlockTrade}, response)
    end

    function trades_aggregate(client::WebSocketClient, symbol::String; from_id::Union{Int,Nothing}=nothing,
        start_time::Union{Int,Nothing}=nothing, end_time::Union{Int,Nothing}=nothing, limit::Int=500)
        # Validate limit
        if limit < 1 || limit > 1000
            throw(ArgumentError("Limit must be between 1 and 1000 for aggregate trades"))
        end
        
        # Validate that fromId cannot be used with time parameters
        if !isnothing(from_id) && (!isnothing(start_time) || !isnothing(end_time))
            throw(ArgumentError("fromId cannot be used together with startTime or endTime"))
        end
        
        params = Dict{String,Any}("symbol" => symbol)
        if !isnothing(from_id)
            params["fromId"] = from_id
        end
        if !isnothing(start_time)
            params["startTime"] = start_time
        end
        if !isnothing(end_time)
            params["endTime"] = end_time
        end
        if limit != 500
            params["limit"] = limit
        end
        response = send_request(client, "trades.aggregate", params)
        return to_struct(Vector{AggregateTrade}, response)
    end

    function klines(client::WebSocketClient, symbol::String, interval::String;
        start_time::Union{Int,Nothing}=nothing, end_time::Union{Int,Nothing}=nothing,
        time_zone::String="0", limit::Int=500)
        
        # Validate interval
        if !(interval in ("1s", "1m", "3m", "5m", "15m", "30m", "1h", "2h", "4h", "6h", "8h", "12h", "1d", "3d", "1w", "1M"))
            throw(ArgumentError("Invalid interval. Valid values: 1s, 1m, 3m, 5m, 15m, 30m, 1h, 2h, 4h, 6h, 8h, 12h, 1d, 3d, 1w, 1M"))
        end
        
        # Validate limit
        if limit < 1 || limit > 1000
            throw(ArgumentError("Limit must be between 1 and 1000 for klines"))
        end
        
        # Validate timezone
        if time_zone != "0" && !occursin(r"^[+-]?\d{1,2}(:\d{2})?$", time_zone)
            throw(ArgumentError("Invalid timezone format. Use hours:minutes (e.g., -1:00, 05:45) or hours only (e.g., 0, 8, 4)"))
        end
        
        params = Dict{String,Any}(
            "symbol" => symbol,
            "interval" => interval
        )
        if !isnothing(start_time)
            params["startTime"] = start_time
        end
        if !isnothing(end_time)
            params["endTime"] = end_time
        end
        if time_zone != "0"
            params["timeZone"] = time_zone
        end
        if limit != 500
            params["limit"] = limit
        end
        response = send_request(client, "klines", params)
        klines_vector = to_struct(Vector{Kline}, response)
        return kline_rows(klines_vector)
    end

    function ui_klines(client::WebSocketClient, symbol::String, interval::String;
        start_time::Union{Int,Nothing}=nothing, end_time::Union{Int,Nothing}=nothing,
        time_zone::String="0", limit::Int=500)
        
        # Validate interval (same as klines)
        valid_intervals = ["1s", "1m", "3m", "5m", "15m", "30m", "1h", "2h", "4h", "6h", "8h", "12h", "1d", "3d", "1w", "1M"]
        if !(interval in valid_intervals)
            throw(ArgumentError("Invalid interval. Valid values: $(join(valid_intervals, ", "))"))
        end
        
        # Validate limit
        if limit < 1 || limit > 1000
            throw(ArgumentError("Limit must be between 1 and 1000 for uiKlines"))
        end
        
        # Validate timezone
        if time_zone != "0" && !occursin(r"^[+-]?\d{1,2}(:\d{2})?$", time_zone)
            throw(ArgumentError("Invalid timezone format. Use hours:minutes (e.g., -1:00, 05:45) or hours only (e.g., 0, 8, 4)"))
        end
        
        params = Dict{String,Any}(
            "symbol" => symbol,
            "interval" => interval
        )
        if !isnothing(start_time)
            params["startTime"] = start_time
        end
        if !isnothing(end_time)
            params["endTime"] = end_time
        end
        if time_zone != "0"
            params["timeZone"] = time_zone
        end
        if limit != 500
            params["limit"] = limit
        end
        response = send_request(client, "uiKlines", params)
        klines_vector = to_struct(Vector{Kline}, response)
        return kline_rows(klines_vector)
    end

    function avg_price(client::WebSocketClient, symbol::String)
        params = Dict{String,Any}("symbol" => symbol)
        response = send_request(client, "avgPrice", params)
        return to_struct(AveragePrice, response)
    end

    function ticker_24hr(client::WebSocketClient; symbol::String="", symbols::Vector{String}=String[], type::String="FULL", symbolStatus::String="")
        # Validate type
        if !(type in ("FULL", "MINI"))
            throw(ArgumentError("Invalid type. Valid values: FULL, MINI"))
        end

        # symbol and symbols cannot be used together
        if !isempty(symbol) && !isempty(symbols)
            throw(ArgumentError("symbol and symbols cannot be used together"))
        end

        params = Dict{String,Any}()
        single_symbol = false
        if !isempty(symbol)
            params["symbol"] = symbol
            single_symbol = true
        elseif !isempty(symbols)
            params["symbols"] = symbols
        end
        if type != "FULL"
            params["type"] = type
        end

        if !isempty(symbolStatus)
            params["symbolStatus"] = symbolStatus
        end

        response = send_request(client, "ticker.24hr", params)
        if single_symbol
            return type == "FULL" ? to_struct(Ticker24hrRest, response) : to_struct(Ticker24hrMini, response)
        else
            return type == "FULL" ? to_struct(Vector{Ticker24hrRest}, response) : to_struct(Vector{Ticker24hrMini}, response)
        end
    end

    function ticker_trading_day(client::WebSocketClient; symbol::String="", symbols::Vector{String}=String[],
        time_zone::String="0", type::String="FULL", symbolStatus::String="")

        # Validate timezone
        if time_zone != "0" && !occursin(r"^[+-]?\d{1,2}(:\d{2})?$", time_zone)
            throw(ArgumentError("Invalid timezone format. Use hours:minutes (e.g., -1:00, 05:45) or hours only (e.g., 0, 8, 4)"))
        end

        # Validate type
        if !(type in ("FULL", "MINI"))
            throw(ArgumentError("Invalid type. Valid values: FULL, MINI"))
        end

        # Either symbol or symbols must be specified (or neither for all symbols)
        if !isempty(symbol) && !isempty(symbols)
            throw(ArgumentError("symbol and symbols cannot be used together"))
        end

        params = Dict{String,Any}()
        single_symbol = false
        if !isempty(symbol)
            params["symbol"] = symbol
            single_symbol = true
        elseif !isempty(symbols)
            params["symbols"] = symbols
        end
        if time_zone != "0"
            params["timeZone"] = time_zone
        end
        if type != "FULL"
            params["type"] = type
        end

        if !isempty(symbolStatus)
            params["symbolStatus"] = symbolStatus
        end

        response = send_request(client, "ticker.tradingDay", params)
        if single_symbol
            return type == "FULL" ? to_struct(TradingDayTicker, response) : to_struct(TradingDayTickerMini, response)
        else
            return type == "FULL" ? to_struct(Vector{TradingDayTicker}, response) : to_struct(Vector{TradingDayTickerMini}, response)
        end
    end

    # Validate window_size format: 1m-59m, 1h-23h, 1d-7d
    @inline function _is_valid_window_size(ws::String)::Bool
        len = length(ws)
        len < 2 && return false
        suffix = ws[end]
        num_str = @view ws[1:end-1]
        num = tryparse(Int, num_str)
        num === nothing && return false
        if suffix == 'm'
            return 1 <= num <= 59
        elseif suffix == 'h'
            return 1 <= num <= 23
        elseif suffix == 'd'
            return 1 <= num <= 7
        end
        return false
    end

    function ticker(client::WebSocketClient; symbol::String="", symbols::Vector{String}=String[], window_size::String="1d", type::String="FULL", symbolStatus::String="")

        # Validate window size
        if !_is_valid_window_size(window_size)
            throw(ArgumentError("Invalid window size. Valid formats: 1m-59m, 1h-23h, 1d-7d"))
        end

        # Validate type
        if !(type in ("FULL", "MINI"))
            throw(ArgumentError("Invalid type. Valid values: FULL, MINI"))
        end

        # Either symbol or symbols must be specified
        if isempty(symbol) && isempty(symbols)
            throw(ArgumentError("Either symbol or symbols must be specified"))
        end

        # symbol and symbols cannot be used together
        if !isempty(symbol) && !isempty(symbols)
            throw(ArgumentError("symbol and symbols cannot be used together"))
        end

        # Maximum 200 symbols
        if length(symbols) > 200
            throw(ArgumentError("Maximum 200 symbols allowed in one request"))
        end

        params = Dict{String,Any}()
        single_symbol = false
        if !isempty(symbol)
            params["symbol"] = symbol
            single_symbol = true
        elseif !isempty(symbols)
            params["symbols"] = symbols
        end
        if window_size != "1d"
            params["windowSize"] = window_size
        end
        if type != "FULL"
            params["type"] = type
        end

        if !isempty(symbolStatus)
            params["symbolStatus"] = symbolStatus
        end

        response = send_request(client, "ticker", params)
        if single_symbol
            return type == "FULL" ? to_struct(RollingWindowTicker, response) : to_struct(RollingWindowTickerMini, response)
        else
            return type == "FULL" ? to_struct(Vector{RollingWindowTicker}, response) : to_struct(Vector{RollingWindowTickerMini}, response)
        end
    end

    function ticker_price(client::WebSocketClient; symbol::String="", symbols::Vector{String}=String[], symbolStatus::String="")
        # symbol and symbols cannot be used together
        if !isempty(symbol) && !isempty(symbols)
            throw(ArgumentError("symbol and symbols cannot be used together"))
        end

        params = Dict{String,Any}()
        single_symbol = false
        if !isempty(symbol)
            params["symbol"] = symbol
            single_symbol = true
        elseif !isempty(symbols)
            params["symbols"] = symbols
        end

        if !isempty(symbolStatus)
            params["symbolStatus"] = symbolStatus
        end

        response = send_request(client, "ticker.price", params)
        return single_symbol ? to_struct(PriceTicker, response) : to_struct(Vector{PriceTicker}, response)
    end

    function ticker_book(client::WebSocketClient; symbol::String="", symbols::Vector{String}=String[], symbolStatus::String="")
        # symbol and symbols cannot be used together
        if !isempty(symbol) && !isempty(symbols)
            throw(ArgumentError("symbol and symbols cannot be used together"))
        end

        params = Dict{String,Any}()
        single_symbol = false
        if !isempty(symbol)
            params["symbol"] = symbol
            single_symbol = true
        elseif !isempty(symbols)
            params["symbols"] = symbols
        end

        if !isempty(symbolStatus)
            params["symbolStatus"] = symbolStatus
        end

        response = send_request(client, "ticker.book", params)
        return single_symbol ? to_struct(BookTicker, response) : to_struct(Vector{BookTicker}, response)
    end

    """
        execution_rules(client; symbol, symbols, symbolStatus)

    Query execution rules for symbols via WebSocket API.

    Weight: 2 per symbol, 40 for symbolStatus or no params.
    Only one parameter may be specified.

    # Price Range Execution Rule (updated 2026-04-28)
    When a symbol has a Price Range Execution Rule configured, incoming orders
    are validated against the reference price at the time of receipt. Orders
    whose limit price (or stop/trigger price) falls outside the allowed
    deviation from the reference price are rejected or expired at placement
    time. The rule is enforced on new orders, amended orders (when the
    amendment changes price-relevant fields), and orders that would execute
    outside the range — including trigger activations on stop / stop-limit /
    take-profit orders.

    The rule applies symmetrically to both sides: a BUY order may not execute
    at a price more than ``bidLimitMultUp × referencePrice`` or less than
    ``bidLimitMultDown × referencePrice``; a SELL order may not execute at
    a price more than ``askLimitMultUp × referencePrice`` or less than
    ``askLimitMultDown × referencePrice``. The multipliers may differ between
    buy and sell sides per symbol configuration.
    """
    function execution_rules(client::WebSocketClient; symbol::String="", symbols::Vector{String}=String[], symbolStatus::String="")
        params = Dict{String,Any}()
        if !isempty(symbol)
            params["symbol"] = symbol
        elseif !isempty(symbols)
            params["symbols"] = symbols
        elseif !isempty(symbolStatus)
            params["symbolStatus"] = symbolStatus
        end
        response = send_request(client, "executionRules", params)
        return to_struct(ExecutionRulesResponse, response)
    end

    """
        reference_price(client, symbol)

    Query the reference price for a symbol via WebSocket API.

    Weight: 2

    # Errors
    - `-2043 NO_REFERENCE_PRICE`: if the symbol has never had a reference price set
      (documented 2026-04-16)
    """
    function reference_price(client::WebSocketClient, symbol::String)
        params = Dict{String,Any}("symbol" => symbol)
        response = send_request(client, "referencePrice", params)
        return to_struct(ReferencePrice, response)
    end

    """
        reference_price_calculation(client, symbol; symbolStatus)

    Describes how reference price is calculated for a given symbol via WebSocket API.

    Weight: 2

    Returns `ArithmeticMeanCalculation` or `ExternalCalculation` depending on
    the calculation type configured for the symbol.
    """
    function reference_price_calculation(client::WebSocketClient, symbol::String; symbolStatus::String="")
        params = Dict{String,Any}("symbol" => symbol)
        if !isempty(symbolStatus)
            params["symbolStatus"] = symbolStatus
        end
        response = send_request(client, "referencePrice.calculation", params)
        calc_type = string(response[:calculationType])
        if calc_type == "ARITHMETIC_MEAN"
            return to_struct(ArithmeticMeanCalculation, response)
        else
            return to_struct(ExternalCalculation, response)
        end
    end

    # --- Trading Functions ---

    """
        place_order(client, symbol, side, type; kwargs...)

    Place a new order via WebSocket API.

    # Arguments
    - `client::WebSocketClient`: WebSocket client instance
    - `symbol::String`: Trading symbol (e.g., "BTCUSDT")
    - `side::String`: Order side ("BUY" or "SELL")
    - `type::String`: Order type ("LIMIT", "MARKET", "STOP_LOSS", etc.)

    # Optional Arguments
    - `timeInForce::String`: Time in force ("GTC", "IOC", "FOK")
    - `price::Union{Float64,String}`: Order price (required for LIMIT orders)
    - `quantity::Union{Float64,String}`: Order quantity
    - `quoteOrderQty::Union{Float64,String}`: Quote order quantity
    - `newClientOrderId::String`: Custom client order ID
    - `stopPrice::Union{Float64,String}`: Stop price for stop orders
    - `trailingDelta::Int`: Trailing delta for trailing stop orders
    - `icebergQty::Union{Float64,String}`: Iceberg quantity
    - `newOrderRespType::String`: Response type ("ACK", "RESULT", "FULL")
    - `strategyId::Int`: Strategy ID
    - `strategyType::Int`: Strategy type
    - `selfTradePreventionMode::String`: Self trade prevention mode
    - `quoteNotionalLimit::Union{Float64,String}`: BUY orders only. Maximum quote-asset
      notional the order may consume; cannot be combined with `quoteOrderQty`. Check
      `marketQuoteNotionalLimitAllowed` / `limitQuoteNotionalLimitAllowed` in exchange
      info for symbol support (Binance 2026-11-11, enabled after 2026-11-20 07:00 UTC).
    """
    function place_order(
        client::WebSocketClient, symbol::String, side::String, type::String;
        timeInForce::String="", price::Union{DecimalInput,Nothing}=nothing,
        quantity::Union{DecimalInput,Nothing}=nothing, quoteOrderQty::Union{DecimalInput,Nothing}=nothing,
        newClientOrderId::String="", stopPrice::Union{DecimalInput,Nothing}=nothing,
        trailingDelta::Union{Int,Nothing}=nothing, icebergQty::Union{DecimalInput,Nothing}=nothing,
        newOrderRespType::String="", strategyId::Union{Int,Nothing}=nothing,
        strategyType::Union{Int,Nothing}=nothing, selfTradePreventionMode::String="",
        quoteNotionalLimit::Union{DecimalInput,Nothing}=nothing,
        kwargs...  # Accept any additional parameters
        )
        # Basic validation only
        side in ("BUY", "SELL") || throw(ArgumentError("Invalid side: $side"))

        # Set defaults
        if type in ("LIMIT", "LIMIT_MAKER") && isempty(timeInForce)
            timeInForce = "GTC"
        end

        if isempty(newOrderRespType)
            newOrderRespType = (type in ("MARKET", "LIMIT")) ? "FULL" : "ACK"
        end

        # Build parameters
        params = Dict{String,Any}(
            "symbol" => validate_symbol(symbol),
            "side" => side,
            "type" => type
        )

        # Add parameters if provided (simplified)
        !isempty(timeInForce) && (params["timeInForce"] = timeInForce)
        !isnothing(price) && (params["price"] = to_decimal_string(price))
        !isnothing(quantity) && (params["quantity"] = to_decimal_string(quantity))
        !isnothing(quoteOrderQty) && (params["quoteOrderQty"] = to_decimal_string(quoteOrderQty))
        !isempty(newClientOrderId) && (params["newClientOrderId"] = newClientOrderId)
        !isnothing(stopPrice) && (params["stopPrice"] = to_decimal_string(stopPrice))
        !isnothing(trailingDelta) && (params["trailingDelta"] = trailingDelta)
        !isnothing(icebergQty) && (params["icebergQty"] = to_decimal_string(icebergQty))
        !isempty(newOrderRespType) && (params["newOrderRespType"] = newOrderRespType)
        !isnothing(strategyId) && (params["strategyId"] = strategyId)
        !isnothing(strategyType) && (params["strategyType"] = strategyType)
        !isempty(selfTradePreventionMode) && (params["selfTradePreventionMode"] = selfTradePreventionMode)
        if !isnothing(quoteNotionalLimit)
            RESTAPI.validate_quote_notional_limit(side; quote_order_qty=quoteOrderQty)
            params["quoteNotionalLimit"] = to_decimal_string(quoteNotionalLimit)
        end

        # Add any additional kwargs
        for (key, value) in kwargs
            if !isnothing(value)
                params[string(key)] = isa(value, Number) ? value : string(value)
            end
        end

        return send_signed_request(client, "order.place", params)
    end

    """
        order_test(client, symbol, side, type; kwargs...)

    Test order placement without sending to matching engine.

    Order parameters are passed through `kwargs` under their API names (for example
    `quoteNotionalLimit="250"` on a BUY order). `quoteNotionalLimit` is validated
    but never echoed in the `order.test` response.
    """
    function test_order(client::WebSocketClient, symbol::String, side::String, type::String;
        computeCommissionRates::Bool=false,
        kwargs...)

        params = Dict{String,Any}(
            "symbol" => symbol,
            "side" => side,
            "type" => type,
            "computeCommissionRates" => computeCommissionRates
        )

        # Add any additional parameters from kwargs
        for (key, value) in kwargs
            if !isnothing(value) && !isempty(string(value))
                params[string(key)] = isa(value, Number) ? value : string(value)
            end
        end

        return send_signed_request(client, "order.test", params)
    end

    """
        order_status(client, symbol; orderId, origClientOrderId)

    Query order status.
    """
    function order_status(client::WebSocketClient, symbol::String;
        orderId::Union{Int,Nothing}=nothing,
        origClientOrderId::String="")

        params = Dict{String,Any}("symbol" => symbol)

        if !isnothing(orderId)
            params["orderId"] = orderId
        elseif !isempty(origClientOrderId)
            params["origClientOrderId"] = origClientOrderId
        else
            error("Either orderId or origClientOrderId must be provided")
        end

        return send_signed_request(client, "order.status", params)
    end

    """
        order_cancel(client, symbol; kwargs...)

    Cancel an active order.
    """
    function cancel_order(client::WebSocketClient, symbol::String;
        orderId::Union{Int,Nothing}=nothing,
        origClientOrderId::String="",
        newClientOrderId::String="",
        cancelRestrictions::String="")

        params = Dict{String,Any}("symbol" => symbol)

        if !isnothing(orderId)
            params["orderId"] = orderId
        elseif !isempty(origClientOrderId)
            params["origClientOrderId"] = origClientOrderId
        else
            error("Either orderId or origClientOrderId must be provided")
        end

        !isempty(newClientOrderId) && (params["newClientOrderId"] = newClientOrderId)
        !isempty(cancelRestrictions) && (params["cancelRestrictions"] = cancelRestrictions)

        return send_signed_request(client, "order.cancel", params)
    end

    """
        order_cancel_replace(client, symbol, cancelReplaceMode, side, type; kwargs...)

    Cancel an existing order and place a new order.

    `quoteNotionalLimit` (BUY replacement orders only, Binance 2026-11-11) caps the
    quote asset the replacement order may consume; it cannot be combined with
    `quoteOrderQty`.
    """
    function cancel_replace_order(
        client::WebSocketClient, symbol::String, cancelReplaceMode::String, side::String, type::String;
        cancelOrderId::Union{Int,Nothing}=nothing, cancelOrigClientOrderId::String="",
        cancelNewClientOrderId::String="", cancelRestrictions::String="", orderRateLimitExceededMode::String="DO_NOTHING",
        price::Union{DecimalInput,Nothing}=nothing, quantity::Union{DecimalInput,Nothing}=nothing,
        quoteOrderQty::Union{DecimalInput,Nothing}=nothing, timeInForce::String="",
        newClientOrderId::String="", newOrderRespType::String="",
        stopPrice::Union{DecimalInput,Nothing}=nothing, trailingDelta::Union{Int,Nothing}=nothing,
        icebergQty::Union{DecimalInput,Nothing}=nothing, strategyId::Union{Int,Nothing}=nothing,
        strategyType::Union{Int,Nothing}=nothing, selfTradePreventionMode::String="",
        pegPriceType::String="", pegOffsetValue::Union{Int,Nothing}=nothing, pegOffsetType::String="",
        quoteNotionalLimit::Union{DecimalInput,Nothing}=nothing
        )
        # Validate cancelReplaceMode
        if !(cancelReplaceMode in ("STOP_ON_FAILURE", "ALLOW_FAILURE"))
            throw(ArgumentError("Invalid cancelReplaceMode. Valid values: STOP_ON_FAILURE, ALLOW_FAILURE"))
        end
        
        # Validate cancelRestrictions if provided
        if !isempty(cancelRestrictions) && !(cancelRestrictions in ("ONLY_NEW", "ONLY_PARTIALLY_FILLED"))
            throw(ArgumentError("Invalid cancelRestrictions. Valid values: ONLY_NEW, ONLY_PARTIALLY_FILLED"))
        end
        
        # Validate orderRateLimitExceededMode
        if !(orderRateLimitExceededMode in ("DO_NOTHING", "CANCEL_ONLY"))
            throw(ArgumentError("Invalid orderRateLimitExceededMode. Valid values: DO_NOTHING, CANCEL_ONLY"))
        end

        params = Dict{String,Any}(
            "symbol" => validate_symbol(symbol),
            "cancelReplaceMode" => cancelReplaceMode,
            "side" => side,
            "type" => type
        )

        # Cancel parameters
        if !isnothing(cancelOrderId)
            params["cancelOrderId"] = cancelOrderId
        elseif !isempty(cancelOrigClientOrderId)
            params["cancelOrigClientOrderId"] = cancelOrigClientOrderId
        else
            throw(ArgumentError("Either cancelOrderId or cancelOrigClientOrderId must be provided"))
        end

        !isempty(cancelNewClientOrderId) && (params["cancelNewClientOrderId"] = cancelNewClientOrderId)
        !isempty(cancelRestrictions) && (params["cancelRestrictions"] = cancelRestrictions)
        !isempty(orderRateLimitExceededMode) && (params["orderRateLimitExceededMode"] = orderRateLimitExceededMode)
        
        # New order parameters
        !isnothing(price) && (params["price"] = to_decimal_string(price))
        !isnothing(quantity) && (params["quantity"] = to_decimal_string(quantity))
        !isnothing(quoteOrderQty) && (params["quoteOrderQty"] = to_decimal_string(quoteOrderQty))
        !isempty(timeInForce) && (params["timeInForce"] = timeInForce)
        !isempty(newClientOrderId) && (params["newClientOrderId"] = newClientOrderId)
        !isempty(newOrderRespType) && (params["newOrderRespType"] = newOrderRespType)
        !isnothing(stopPrice) && (params["stopPrice"] = to_decimal_string(stopPrice))
        !isnothing(trailingDelta) && (params["trailingDelta"] = trailingDelta)
        !isnothing(icebergQty) && (params["icebergQty"] = to_decimal_string(icebergQty))
        !isnothing(strategyId) && (params["strategyId"] = strategyId)
        !isnothing(strategyType) && (params["strategyType"] = strategyType)
        !isempty(selfTradePreventionMode) && (params["selfTradePreventionMode"] = selfTradePreventionMode)
        !isempty(pegPriceType) && (params["pegPriceType"] = pegPriceType)
        !isnothing(pegOffsetValue) && (params["pegOffsetValue"] = pegOffsetValue)
        !isempty(pegOffsetType) && (params["pegOffsetType"] = pegOffsetType)
        if !isnothing(quoteNotionalLimit)
            RESTAPI.validate_quote_notional_limit(side; quote_order_qty=quoteOrderQty)
            params["quoteNotionalLimit"] = to_decimal_string(quoteNotionalLimit)
        end

        return send_signed_request(client, "order.cancelReplace", params)
    end

    """
        order_amend_keep_priority(client, symbol; kwargs...)

    Reduce the quantity of an existing open order while keeping priority.

    # Weight (Updated 2026-04-02)
    - Weight becomes 0 ONLY when the order expires due to the amendment
    - Successful requests that do NOT cause order expiration are charged the documented weight
    - Failed requests are always charged the documented weight
    """
    function amend_order(
        client::WebSocketClient, symbol::String; orderId::Union{Int,Nothing}=nothing,
        origClientOrderId::String="", newClientOrderId::String="", newQty::Union{DecimalInput,Nothing}=nothing
        )

        params = Dict{String,Any}("symbol" => validate_symbol(symbol))

        if !isnothing(orderId)
            params["orderId"] = orderId
        elseif !isempty(origClientOrderId)
            params["origClientOrderId"] = origClientOrderId
        else
            error("Either orderId or origClientOrderId must be provided")
        end

        if isnothing(newQty)
            error("newQty is required")
        end
        params["newQty"] = to_decimal_string(newQty)

        !isempty(newClientOrderId) && (params["newClientOrderId"] = newClientOrderId)

        return send_signed_request(client, "order.amend.keepPriority", params)
    end

    """
        open_orders_cancel_all(client, symbol)

    Cancel all open orders on a symbol.
    """
    function cancel_all_orders(client::WebSocketClient, symbol::String)
        params = Dict{String,Any}("symbol" => symbol)
        return send_signed_request(client, "openOrders.cancelAll", params)
    end

    # --- Order List Functions ---

    """
        order_list_place_oco(client, symbol, side, quantity, aboveType, belowType; kwargs...)

    Place a new OCO (One-Cancels-the-Other) order list.

    `aboveQuoteNotionalLimit` / `belowQuoteNotionalLimit` (BUY lists only, Binance
    2026-11-11) cap the quote asset the respective leg may consume.
    """
    function place_oco_order(
        client::WebSocketClient, symbol::String, side::String, quantity::Float64, aboveType::String, belowType::String;
        listClientOrderId::String="", aboveClientOrderId::String="", aboveIcebergQty::Union{Float64,Nothing}=nothing,
        abovePrice::Union{Float64,Nothing}=nothing, aboveStopPrice::Union{Float64,Nothing}=nothing, aboveTrailingDelta::Union{Int,Nothing}=nothing,
        aboveTimeInForce::String="", aboveStrategyId::Union{Int,Nothing}=nothing, aboveStrategyType::Union{Int,Nothing}=nothing,
        abovePegPriceType::String="", abovePegOffsetType::String="", abovePegOffsetValue::Union{Int,Nothing}=nothing, belowClientOrderId::String="",
        belowIcebergQty::Union{Float64,Nothing}=nothing, belowPrice::Union{Float64,Nothing}=nothing, belowStopPrice::Union{Float64,Nothing}=nothing,
        belowTrailingDelta::Union{Int,Nothing}=nothing, belowTimeInForce::String="", belowStrategyId::Union{Int,Nothing}=nothing,
        belowStrategyType::Union{Int,Nothing}=nothing, belowPegPriceType::String="", belowPegOffsetType::String="",
        belowPegOffsetValue::Union{Int,Nothing}=nothing, newOrderRespType::String="FULL", selfTradePreventionMode::String="",
        aboveQuoteNotionalLimit::Union{DecimalInput,Nothing}=nothing,
        belowQuoteNotionalLimit::Union{DecimalInput,Nothing}=nothing
        )
        if !isnothing(aboveQuoteNotionalLimit) || !isnothing(belowQuoteNotionalLimit)
            RESTAPI.validate_quote_notional_limit(side)
        end

        params = Dict{String,Any}(
            "symbol" => symbol,
            "side" => side,
            "quantity" => string(quantity),
            "aboveType" => aboveType,
            "belowType" => belowType
        )

        # Add optional parameters
        !isempty(listClientOrderId) && (params["listClientOrderId"] = listClientOrderId)
        !isempty(newOrderRespType) && (params["newOrderRespType"] = newOrderRespType)
        !isempty(selfTradePreventionMode) && (params["selfTradePreventionMode"] = selfTradePreventionMode)

        # Above order parameters
        !isempty(aboveClientOrderId) && (params["aboveClientOrderId"] = aboveClientOrderId)
        !isnothing(aboveIcebergQty) && (params["aboveIcebergQty"] = string(aboveIcebergQty))
        !isnothing(abovePrice) && (params["abovePrice"] = string(abovePrice))
        !isnothing(aboveStopPrice) && (params["aboveStopPrice"] = string(aboveStopPrice))
        !isnothing(aboveTrailingDelta) && (params["aboveTrailingDelta"] = aboveTrailingDelta)
        !isempty(aboveTimeInForce) && (params["aboveTimeInForce"] = aboveTimeInForce)
        !isnothing(aboveStrategyId) && (params["aboveStrategyId"] = aboveStrategyId)
        !isnothing(aboveStrategyType) && (params["aboveStrategyType"] = aboveStrategyType)
        !isempty(abovePegPriceType) && (params["abovePegPriceType"] = abovePegPriceType)
        !isempty(abovePegOffsetType) && (params["abovePegOffsetType"] = abovePegOffsetType)
        !isnothing(abovePegOffsetValue) && (params["abovePegOffsetValue"] = abovePegOffsetValue)
        !isnothing(aboveQuoteNotionalLimit) && (params["aboveQuoteNotionalLimit"] = to_decimal_string(aboveQuoteNotionalLimit))

        # Below order parameters
        !isempty(belowClientOrderId) && (params["belowClientOrderId"] = belowClientOrderId)
        !isnothing(belowIcebergQty) && (params["belowIcebergQty"] = string(belowIcebergQty))
        !isnothing(belowPrice) && (params["belowPrice"] = string(belowPrice))
        !isnothing(belowStopPrice) && (params["belowStopPrice"] = string(belowStopPrice))
        !isnothing(belowTrailingDelta) && (params["belowTrailingDelta"] = belowTrailingDelta)
        !isempty(belowTimeInForce) && (params["belowTimeInForce"] = belowTimeInForce)
        !isnothing(belowStrategyId) && (params["belowStrategyId"] = belowStrategyId)
        !isnothing(belowStrategyType) && (params["belowStrategyType"] = belowStrategyType)
        !isempty(belowPegPriceType) && (params["belowPegPriceType"] = belowPegPriceType)
        !isempty(belowPegOffsetType) && (params["belowPegOffsetType"] = belowPegOffsetType)
        !isnothing(belowPegOffsetValue) && (params["belowPegOffsetValue"] = belowPegOffsetValue)
        !isnothing(belowQuoteNotionalLimit) && (params["belowQuoteNotionalLimit"] = to_decimal_string(belowQuoteNotionalLimit))

        return send_signed_request(client, "orderList.place.oco", params)
    end

    """
        order_list_place_oto(client, symbol, workingType, workingSide, workingPrice, workingQuantity, pendingType, pendingSide, pendingQuantity; kwargs...)

    Place a new OTO (One-Triggers-the-Other) order list.

    `workingQuoteNotionalLimit` / `pendingQuoteNotionalLimit` (Binance 2026-11-11)
    cap the quote asset the respective order may consume; each is accepted only
    when that order is on the BUY side.
    """
    function place_oto_order(
        client::WebSocketClient, symbol::String, workingType::String, workingSide::String, workingPrice::Float64,
        workingQuantity::Float64, pendingType::String, pendingSide::String, pendingQuantity::Float64;
        listClientOrderId::String="", newOrderRespType::String="FULL", selfTradePreventionMode::String="", workingClientOrderId::String="",
        workingIcebergQty::Union{Float64,Nothing}=nothing, workingTimeInForce::String="", workingStrategyId::Union{Int,Nothing}=nothing,
        workingStrategyType::Union{Int,Nothing}=nothing, workingPegPriceType::String="", workingPegOffsetType::String="",
        workingPegOffsetValue::Union{Int,Nothing}=nothing, pendingClientOrderId::String="", pendingPrice::Union{Float64,Nothing}=nothing,
        pendingStopPrice::Union{Float64,Nothing}=nothing, pendingTrailingDelta::Union{Int,Nothing}=nothing,
        pendingIcebergQty::Union{Float64,Nothing}=nothing, pendingTimeInForce::String="", pendingStrategyId::Union{Int,Nothing}=nothing,
        pendingStrategyType::Union{Int,Nothing}=nothing, pendingPegPriceType::String="", pendingPegOffsetType::String="", pendingPegOffsetValue::Union{Int,Nothing}=nothing,
        workingQuoteNotionalLimit::Union{DecimalInput,Nothing}=nothing,
        pendingQuoteNotionalLimit::Union{DecimalInput,Nothing}=nothing
        )
        isnothing(workingQuoteNotionalLimit) || RESTAPI.validate_quote_notional_limit(workingSide)
        isnothing(pendingQuoteNotionalLimit) || RESTAPI.validate_quote_notional_limit(pendingSide)

        params = Dict{String,Any}(
            "symbol" => symbol,
            "workingType" => workingType,
            "workingSide" => workingSide,
            "workingPrice" => string(workingPrice),
            "workingQuantity" => string(workingQuantity),
            "pendingType" => pendingType,
            "pendingSide" => pendingSide,
            "pendingQuantity" => string(pendingQuantity)
        )

        # Add optional parameters
        !isempty(listClientOrderId) && (params["listClientOrderId"] = listClientOrderId)
        !isempty(newOrderRespType) && (params["newOrderRespType"] = newOrderRespType)
        !isempty(selfTradePreventionMode) && (params["selfTradePreventionMode"] = selfTradePreventionMode)

        # Working order parameters
        !isempty(workingClientOrderId) && (params["workingClientOrderId"] = workingClientOrderId)
        !isnothing(workingIcebergQty) && (params["workingIcebergQty"] = string(workingIcebergQty))
        !isempty(workingTimeInForce) && (params["workingTimeInForce"] = workingTimeInForce)
        !isnothing(workingStrategyId) && (params["workingStrategyId"] = workingStrategyId)
        !isnothing(workingStrategyType) && (params["workingStrategyType"] = workingStrategyType)
        !isempty(workingPegPriceType) && (params["workingPegPriceType"] = workingPegPriceType)
        !isempty(workingPegOffsetType) && (params["workingPegOffsetType"] = workingPegOffsetType)
        !isnothing(workingPegOffsetValue) && (params["workingPegOffsetValue"] = workingPegOffsetValue)
        !isnothing(workingQuoteNotionalLimit) && (params["workingQuoteNotionalLimit"] = to_decimal_string(workingQuoteNotionalLimit))

        # Pending order parameters
        !isempty(pendingClientOrderId) && (params["pendingClientOrderId"] = pendingClientOrderId)
        !isnothing(pendingPrice) && (params["pendingPrice"] = string(pendingPrice))
        !isnothing(pendingStopPrice) && (params["pendingStopPrice"] = string(pendingStopPrice))
        !isnothing(pendingTrailingDelta) && (params["pendingTrailingDelta"] = pendingTrailingDelta)
        !isnothing(pendingIcebergQty) && (params["pendingIcebergQty"] = string(pendingIcebergQty))
        !isempty(pendingTimeInForce) && (params["pendingTimeInForce"] = pendingTimeInForce)
        !isnothing(pendingStrategyId) && (params["pendingStrategyId"] = pendingStrategyId)
        !isnothing(pendingStrategyType) && (params["pendingStrategyType"] = pendingStrategyType)
        !isempty(pendingPegPriceType) && (params["pendingPegPriceType"] = pendingPegPriceType)
        !isempty(pendingPegOffsetType) && (params["pendingPegOffsetType"] = pendingPegOffsetType)
        !isnothing(pendingPegOffsetValue) && (params["pendingPegOffsetValue"] = pendingPegOffsetValue)
        !isnothing(pendingQuoteNotionalLimit) && (params["pendingQuoteNotionalLimit"] = to_decimal_string(pendingQuoteNotionalLimit))

        return send_signed_request(client, "orderList.place.oto", params)
    end

    """
        order_list_place_otoco(client, symbol, workingType, workingSide, workingPrice, workingQuantity, pendingSide, pendingQuantity, pendingAboveType, pendingBelowType; kwargs...)

    Place a new OTOCO (One-Triggers-One-Cancels-the-Other) order list.

    Optional parameters are passed through `kwargs` under their API names, including
    the quote notional limits added on 2026-11-11 (BUY orders only):
    `workingQuoteNotionalLimit`, `pendingAboveQuoteNotionalLimit`,
    `pendingBelowQuoteNotionalLimit`.
    """
    function place_otoco_order(
        client::WebSocketClient, symbol::String, workingType::String, workingSide::String, workingPrice::Float64,
        workingQuantity::Float64, pendingSide::String, pendingQuantity::Float64, pendingAboveType::String; kwargs...
        )

        params = Dict{String,Any}(
            "symbol" => symbol,
            "workingType" => workingType,
            "workingSide" => workingSide,
            "workingPrice" => string(workingPrice),
            "workingQuantity" => string(workingQuantity),
            "pendingSide" => pendingSide,
            "pendingQuantity" => string(pendingQuantity),
            "pendingAboveType" => pendingAboveType
        )

        # Add any additional parameters from kwargs
        for (key, value) in kwargs
            if !isnothing(value) && !isempty(string(value))
                params[string(key)] = isa(value, Number) ? value : string(value)
            end
        end

        return send_signed_request(client, "orderList.place.otoco", params)
    end

    """
        place_opo_order(client, symbol, triggerPrice, workingType, workingSide, workingQuantity; kwargs...)

    Place a new One-Pays-the-Other (OPO) order list via WebSocket API.

    OPO allows you to place a trigger order that, when conditions are met, places a
    working order. If the working order fills, the trigger is canceled.

    # Required Parameters
    - `symbol`: Trading pair symbol (e.g., "BTCUSDT")
    - `triggerPrice`: Price at which the pending order will be triggered
    - `workingType`: Type of the working order ("LIMIT" or "LIMIT_MAKER")
    - `workingSide`: Side of the working order ("BUY" or "SELL")
    - `workingQuantity`: Quantity for the working order

    # Optional Parameters (via kwargs)
    - `listClientOrderId`: Unique id for the order list
    - `workingClientOrderId`: Unique id for the working order
    - `workingPrice`: Price for the working order (required for LIMIT orders)
    - `workingTimeInForce`: Time in force for working order
    - `workingIcebergQty`: Iceberg quantity for working order
    - `workingSelfTradePreventionMode`: STP mode for working order
    - `workingQuoteNotionalLimit`: Quote notional limit for the working BUY order
    - `pendingType`: Type of pending order
    - `pendingSide`: Side of pending order
    - `pendingQuantity`: Quantity for pending order
    - `pendingPrice`: Price for pending order
    - `pendingStopPrice`: Stop price for pending order
    - `pendingTrailingDelta`: Trailing delta for pending order
    - `pendingTimeInForce`: Time in force for pending order
    - `pendingIcebergQty`: Iceberg quantity for pending order
    - `pendingSelfTradePreventionMode`: STP mode for pending order
    - `triggerPriceDirection`: Direction for trigger price ("UP" or "DOWN")
    - `newOrderRespType`: Response type ("ACK", "RESULT", or "FULL")
    - `selfTradePreventionMode`: STP mode for the order list

    # Note
    Available after 2025-12-18. Check `opoAllowed` in exchange info for symbol support.
    """
    function place_opo_order(
        client::WebSocketClient, symbol::String, triggerPrice::Union{Float64,String},
        workingType::String, workingSide::String, workingQuantity::Union{Float64,String}; kwargs...
        )

        params = Dict{String,Any}(
            "symbol" => symbol,
            "triggerPrice" => string(triggerPrice),
            "workingType" => workingType,
            "workingSide" => workingSide,
            "workingQuantity" => string(workingQuantity)
        )

        # Add any additional parameters from kwargs
        for (key, value) in kwargs
            if !isnothing(value) && !isempty(string(value))
                params[string(key)] = isa(value, Number) ? value : string(value)
            end
        end

        return send_signed_request(client, "orderList.place.opo", params)
    end

    """
        place_opoco_order(client, symbol, triggerPrice, workingType, workingSide, workingQuantity, pendingSide, pendingQuantity, pendingAboveType; kwargs...)

    Place a new One-Pays-the-Other-with-Contingent-Order (OPOCO) order list via WebSocket API.

    OPOCO combines OPO with OCO: places a trigger order that, when conditions are met,
    places an OCO order pair. This allows for complex order strategies.

    # Required Parameters
    - `symbol`: Trading pair symbol (e.g., "BTCUSDT")
    - `triggerPrice`: Price at which the pending orders will be triggered
    - `workingType`: Type of the working order ("LIMIT" or "LIMIT_MAKER")
    - `workingSide`: Side of the working order ("BUY" or "SELL")
    - `workingQuantity`: Quantity for the working order
    - `pendingSide`: Side of pending OCO orders
    - `pendingQuantity`: Quantity for pending orders
    - `pendingAboveType`: Type of the pending above order

    # Optional Parameters (via kwargs)
    - `listClientOrderId`: Unique id for the order list
    - `workingClientOrderId`: Unique id for working order
    - `workingPrice`: Price for working order
    - `workingTimeInForce`: Time in force for working order
    - `workingIcebergQty`: Iceberg quantity for working order
    - `workingSelfTradePreventionMode`: STP mode for working order
    - `workingQuoteNotionalLimit`: Quote notional limit for the working BUY order
    - `pendingAboveClientOrderId`: Unique id for pending above order
    - `pendingAbovePrice`: Price for pending above order
    - `pendingAboveStopPrice`: Stop price for pending above order
    - `pendingAboveTrailingDelta`: Trailing delta for pending above order
    - `pendingAboveTimeInForce`: Time in force for pending above order
    - `pendingAboveIcebergQty`: Iceberg quantity for pending above order
    - `pendingBelowType`: Type of pending below order
    - `pendingBelowClientOrderId`: Unique id for pending below order
    - `pendingBelowPrice`: Price for pending below order
    - `pendingBelowStopPrice`: Stop price for pending below order
    - `pendingBelowTrailingDelta`: Trailing delta for pending below order
    - `pendingBelowTimeInForce`: Time in force for pending below order
    - `pendingBelowIcebergQty`: Iceberg quantity for pending below order
    - `triggerPriceDirection`: Direction for trigger price ("UP" or "DOWN")
    - `newOrderRespType`: Response type ("ACK", "RESULT", or "FULL")
    - `selfTradePreventionMode`: STP mode for the order list

    # Note
    Available after 2025-12-18. Check `opoAllowed` in exchange info for symbol support.
    """
    function place_opoco_order(
        client::WebSocketClient, symbol::String, triggerPrice::Union{Float64,String},
        workingType::String, workingSide::String, workingQuantity::Union{Float64,String},
        pendingSide::String, pendingQuantity::Union{Float64,String}, pendingAboveType::String; kwargs...
        )

        params = Dict{String,Any}(
            "symbol" => symbol,
            "triggerPrice" => string(triggerPrice),
            "workingType" => workingType,
            "workingSide" => workingSide,
            "workingQuantity" => string(workingQuantity),
            "pendingSide" => pendingSide,
            "pendingQuantity" => string(pendingQuantity),
            "pendingAboveType" => pendingAboveType
        )

        # Add any additional parameters from kwargs
        for (key, value) in kwargs
            if !isnothing(value) && !isempty(string(value))
                params[string(key)] = isa(value, Number) ? value : string(value)
            end
        end

        return send_signed_request(client, "orderList.place.opoco", params)
    end

    """
        order_list_cancel(client, symbol; kwargs...)

    Cancel an active order list.
    """
    function cancel_order_list(client::WebSocketClient, symbol::String;
        orderListId::Union{Int,Nothing}=nothing,
        listClientOrderId::String="",
        newClientOrderId::String=""
        )

        params = Dict{String,Any}("symbol" => symbol)

        if !isnothing(orderListId)
            params["orderListId"] = orderListId
        elseif !isempty(listClientOrderId)
            params["listClientOrderId"] = listClientOrderId
        else
            error("Either orderListId or listClientOrderId must be provided")
        end

        !isempty(newClientOrderId) && (params["newClientOrderId"] = newClientOrderId)

        return send_signed_request(client, "orderList.cancel", params)
    end

    # --- SOR Functions ---

    """
        sor_order_place(client, symbol, side, type, quantity; kwargs...)

    Place a new order using smart order routing (SOR).
    """
    function place_sor_order(client::WebSocketClient, symbol::String, side::String, type::String,
        quantity::Union{Float64,String};
        timeInForce::String="",
        price::Union{Float64,String,Nothing}=nothing,
        newClientOrderId::String="",
        newOrderRespType::String="FULL",
        icebergQty::Union{Float64,String,Nothing}=nothing,
        strategyId::Union{Int,Nothing}=nothing,
        strategyType::Union{Int,Nothing}=nothing,
        selfTradePreventionMode::String="")

        params = Dict{String,Any}(
            "symbol" => symbol,
            "side" => side,
            "type" => type,
            "quantity" => string(quantity)
        )

        # Add optional parameters
        !isempty(timeInForce) && (params["timeInForce"] = timeInForce)
        !isnothing(price) && (params["price"] = string(price))
        !isempty(newClientOrderId) && (params["newClientOrderId"] = newClientOrderId)
        !isempty(newOrderRespType) && (params["newOrderRespType"] = newOrderRespType)
        !isnothing(icebergQty) && (params["icebergQty"] = string(icebergQty))
        !isnothing(strategyId) && (params["strategyId"] = strategyId)
        !isnothing(strategyType) && (params["strategyType"] = strategyType)
        !isempty(selfTradePreventionMode) && (params["selfTradePreventionMode"] = selfTradePreventionMode)

        return send_signed_request(client, "sor.order.place", params)
    end

    """
        sor_order_test(client, symbol, side, type, quantity; kwargs...)

    Test new order creation using smart order routing (SOR).
    """
    function test_sor_order(client::WebSocketClient, symbol::String, side::String, type::String,
        quantity::Union{Float64,String};
        computeCommissionRates::Bool=false,
        kwargs...)

        params = Dict{String,Any}(
            "symbol" => symbol,
            "side" => side,
            "type" => type,
            "quantity" => string(quantity),
            "computeCommissionRates" => computeCommissionRates
        )

        # Add any additional parameters from kwargs
        for (key, value) in kwargs
            if !isnothing(value) && !isempty(string(value))
                params[string(key)] = isa(value, Number) ? value : string(value)
            end
        end

        return send_signed_request(client, "sor.order.test", params)
    end

    # --- Account Functions ---

    """
        account_status(client; omitZeroBalances)

    Query account information.
    """
    function account_status(client::WebSocketClient; omitZeroBalances::Union{Bool,Nothing}=nothing)
        params = Dict{String,Any}()
        if !isnothing(omitZeroBalances)
            params["omitZeroBalances"] = omitZeroBalances
        end
        full_response = send_signed_request(client, "account.status", params; return_full_response=true)
        account_info = to_struct(AccountInfo, full_response.result)
        rate_limits = to_struct(Vector{Account.RateLimit}, full_response.rateLimits)
        return AccountStatusResponse(account_info, rate_limits)
    end

    """
        account_rate_limits_orders(client)

    Query current order count usage for all rate limiters.
    """
    function account_rate_limits_orders(client::WebSocketClient)
        return send_signed_request(client, "account.rateLimits.orders", Dict{String,Any}())
    end

    """
        orders_open(client; symbol)

    Query current open orders.
    """
    function orders_open(client::WebSocketClient; symbol::String="")
        params = Dict{String,Any}()
        !isempty(symbol) && (params["symbol"] = symbol)
        return send_signed_request(client, "openOrders.status", params)
    end

    """
        my_trades(client, symbol; kwargs...)

    Query account trade list.
    Weight: 20 without orderId, 5 with orderId
    """
    function my_trades(client::WebSocketClient, symbol::String;
        orderId::Union{Int,Nothing}=nothing,
        startTime::Union{Int,Nothing}=nothing,
        endTime::Union{Int,Nothing}=nothing,
        fromId::Union{Int,Nothing}=nothing,
        limit::Int=500)

        # Validate limit
        if limit < 1 || limit > 1000
            throw(ArgumentError("Limit must be between 1 and 1000"))
        end

        params = Dict{String,Any}(
            "symbol" => symbol,
            "limit" => limit
        )

        !isnothing(orderId) && (params["orderId"] = orderId)
        !isnothing(startTime) && (params["startTime"] = startTime)
        !isnothing(endTime) && (params["endTime"] = endTime)
        !isnothing(fromId) && (params["fromId"] = fromId)

        return send_signed_request(client, "myTrades", params)
    end

    """
        my_filters(client; symbol)

    Query account filters.
    """
    function my_filters(client::WebSocketClient; symbol::String="")
        params = Dict{String,Any}()
        !isempty(symbol) && (params["symbol"] = symbol)
        return send_signed_request(client, "myFilters", params)
    end

    """
        open_orders_status(client; symbol)

    Query execution status of all open orders.
    """
    function open_orders_status(client::WebSocketClient; symbol::String="")
        params = Dict{String,Any}()
        !isempty(symbol) && (params["symbol"] = symbol)
        return send_signed_request(client, "openOrders.status", params)
    end

    """
        all_orders(client, symbol; kwargs...)

    Query information about all orders – active, canceled, filled – filtered by time range.
    Weight: 20
    """
    function all_orders(
        client::WebSocketClient, symbol::String;
        orderId::Union{Int,Nothing}=nothing,
        startTime::Union{Int,Nothing}=nothing,
        endTime::Union{Int,Nothing}=nothing,
        limit::Int=500
        )

        # Validate limit
        if limit < 1 || limit > 1000
            throw(ArgumentError("Limit must be between 1 and 1000"))
        end

        params = Dict{String,Any}(
            "symbol" => symbol,
            "limit" => limit
        )

        !isnothing(orderId) && (params["orderId"] = orderId)
        !isnothing(startTime) && (params["startTime"] = startTime)
        !isnothing(endTime) && (params["endTime"] = endTime)

        return send_signed_request(client, "allOrders", params)
    end

    """
        order_list_status(client; orderListId, origClientOrderId)

    Check execution status of an Order list.
    """
    function order_list_status(client::WebSocketClient; orderListId::Union{Int,Nothing}=nothing, origClientOrderId::String="")

        params = Dict{String,Any}()

        if !isnothing(orderListId)
            params["orderListId"] = orderListId
        elseif !isempty(origClientOrderId)
            params["origClientOrderId"] = origClientOrderId
        else
            throw(ArgumentError("Either orderListId or origClientOrderId must be provided"))
        end

        return send_signed_request(client, "orderList.status", params)
    end

    """
        open_order_lists_status(client)

    Query execution status of all open order lists.
    """
    function open_order_lists_status(client::WebSocketClient)
        return send_signed_request(client, "openOrderLists.status", Dict{String,Any}())
    end

    """
        all_order_lists(client; kwargs...)

    Query information about all order lists, filtered by time range.
    Weight: 20
    """
    function all_order_lists(
        client::WebSocketClient;
        fromId::Union{Int,Nothing}=nothing,
        startTime::Union{Int,Nothing}=nothing,
        endTime::Union{Int,Nothing}=nothing,
        limit::Int=500
        )

        # Validate limit
        if limit < 1 || limit > 1000
            throw(ArgumentError("Limit must be between 1 and 1000"))
        end

        params = Dict{String,Any}("limit" => limit)

        !isnothing(fromId) && (params["fromId"] = fromId)
        !isnothing(startTime) && (params["startTime"] = startTime)
        !isnothing(endTime) && (params["endTime"] = endTime)

        return send_signed_request(client, "allOrderLists", params)
    end

    """
        my_prevented_matches(client, symbol; kwargs...)

    Displays the list of orders that were expired due to STP.
    Weight: 2 for preventedMatchId, 20 for orderId
    """
    function my_prevented_matches(
        client::WebSocketClient, symbol::String;
        preventedMatchId::Union{Int,Nothing}=nothing,
        orderId::Union{Int,Nothing}=nothing,
        fromPreventedMatchId::Union{Int,Nothing}=nothing,
        limit::Int=500
        )

        # Validate limit
        if limit < 1 || limit > 1000
            throw(ArgumentError("Limit must be between 1 and 1000"))
        end

        params = Dict{String,Any}(
            "symbol" => symbol,
            "limit" => limit
        )

        !isnothing(preventedMatchId) && (params["preventedMatchId"] = preventedMatchId)
        !isnothing(orderId) && (params["orderId"] = orderId)
        !isnothing(fromPreventedMatchId) && (params["fromPreventedMatchId"] = fromPreventedMatchId)

        return send_signed_request(client, "myPreventedMatches", params)
    end

    """
        my_allocations(client, symbol; kwargs...)

    Retrieves allocations resulting from SOR order placement.
    Weight: 20
    """
    function my_allocations(
        client::WebSocketClient, symbol::String;
        startTime::Union{Int,Nothing}=nothing,
        endTime::Union{Int,Nothing}=nothing,
        fromAllocationId::Union{Int,Nothing}=nothing,
        limit::Int=500,
        orderId::Union{Int,Nothing}=nothing
        )

        # Validate limit
        if limit < 1 || limit > 1000
            throw(ArgumentError("Limit must be between 1 and 1000"))
        end

        params = Dict{String,Any}(
            "symbol" => symbol,
            "limit" => limit
        )

        !isnothing(startTime) && (params["startTime"] = startTime)
        !isnothing(endTime) && (params["endTime"] = endTime)
        !isnothing(fromAllocationId) && (params["fromAllocationId"] = fromAllocationId)
        !isnothing(orderId) && (params["orderId"] = orderId)

        return send_signed_request(client, "myAllocations", params)
    end

    """
        account_commission(client, symbol)

    Get current account commission rates.
    Weight: 20
    """
    function account_commission(client::WebSocketClient, symbol::String)
        params = Dict{String,Any}("symbol" => symbol)
        return send_signed_request(client, "account.commission", params)
    end

    """
        order_amendments(client, symbol, orderId; kwargs...)

    Queries all amendments of a single order.
    Weight: 4
    """
    function order_amendments(
        client::WebSocketClient, symbol::String, orderId::Int;
        fromExecutionId::Union{Int,Nothing}=nothing,
        limit::Int=500
        )

        # Validate limit
        if limit < 1 || limit > 1000
            throw(ArgumentError("Limit must be between 1 and 1000"))
        end

        params = Dict{String,Any}(
            "symbol" => symbol,
            "orderId" => orderId,
            "limit" => limit
        )

        !isnothing(fromExecutionId) && (params["fromExecutionId"] = fromExecutionId)

        return send_signed_request(client, "order.amendments", params)
    end

    # --- User Data Stream Functions ---

    """
        user_data_stream_start(client)

    Start a new user data stream.
    """
    function user_data_stream_start(client::WebSocketClient)
        return send_signed_request(client, "userDataStream.start", Dict{String,Any}())
    end

    """
        user_data_stream_ping(client, listenKey)

    Ping/Keep-alive a user data stream.
    """
    function user_data_stream_ping(client::WebSocketClient, listenKey::String)
        params = Dict{String,Any}("listenKey" => listenKey)
        return send_signed_request(client, "userDataStream.ping", params)
    end

    """
        user_data_stream_stop(client, listenKey)

    Close a user data stream.
    """
    function user_data_stream_stop(client::WebSocketClient, listenKey::String)
        params = Dict{String,Any}("listenKey" => listenKey)
        return send_signed_request(client, "userDataStream.stop", params)
    end

    # Filter keys accepted by `userDataStream.subscribe[.signature]`, sorted.
    const USER_DATA_FILTER_KEYS = ("a", "e", "s", "x")

    """
        userdata_stream_filter(filter) -> Vector{Pair{String,Vector{String}}}

    Validate and canonicalize a User Data Stream subscription filter (Binance
    2026-11-11). `filter` is a `NamedTuple`, a dictionary or a vector of pairs keyed
    by the short event field names; each value is one string or a collection of
    strings:

    | Key | Field          | Applies to                                   |
    |-----|----------------|----------------------------------------------|
    | `e` | Event type     | all events (`executionReport`, `balanceUpdate`, `outboundAccountPosition`, `listStatus`, `externalLockUpdate`) |
    | `s` | Symbol         | events that carry a symbol                   |
    | `a` | Asset          | events that carry an asset                   |
    | `x` | Execution type | `executionReport` only (`NEW`, `TRADE`, `CANCELED`, `REPLACED`, `REJECTED`, `EXPIRED`, `TRADE_PREVENTION`) |

    Values under one key are ORed, keys are ANDed, and a key that does not apply
    to an event type lets that event through. `listenKeyExpired` and
    `eventStreamTerminated` are always delivered.

    The structural rules the exchange enforces are checked here so a bad filter
    fails before a request is spent: at least one key, only the four known keys,
    no empty value list, no duplicate value. Unknown symbols, assets and event
    types are left to the exchange (`-1121`, `-1108`).

    The result lists the keys in alphabetical order, which is the order the
    signed payload of `userDataStream.subscribe.signature` requires.
    """
    function userdata_stream_filter(filter)
        entries = if filter isa NamedTuple
            pairs(filter)
        elseif filter isa AbstractDict || filter isa AbstractVector{<:Pair}
            filter
        else
            throw(ArgumentError("filter must be a NamedTuple, a dictionary or a vector of pairs, got $(typeof(filter))"))
        end

        normalized = Pair{String,Vector{String}}[]
        for (key, value) in entries
            name = string(key)
            name in USER_DATA_FILTER_KEYS || throw(ArgumentError(
                "Unknown user data stream filter key '$name'. Valid keys: " *
                "e (event type), s (symbol), a (asset), x (execution type)."))
            values = value isa Union{AbstractString,Symbol} ? [string(value)] : String[string(v) for v in value]
            isempty(values) && throw(ArgumentError("filter key '$name' has an empty value list"))
            allunique(values) || throw(ArgumentError("filter key '$name' contains duplicate values"))
            push!(normalized, name => values)
        end
        isempty(normalized) && throw(ArgumentError("filter must contain at least one key"))
        allunique(first.(normalized)) || throw(ArgumentError("filter contains a duplicate key"))
        return sort!(normalized; by=first)
    end

    """
        userdata_stream_filter_json(filter) -> String

    Canonical JSON text of a subscription filter: keys sorted alphabetically and no
    whitespace between elements. This is the exact text that must appear in the
    payload signed for `userDataStream.subscribe.signature`:

        apiKey=...&filter={"e":["executionReport"],"s":["BTCUSDT"],"x":["TRADE"]}&timestamp=...
    """
    function userdata_stream_filter_json(filter)
        io = IOBuffer()
        print(io, '{')
        for (index, (key, values)) in enumerate(userdata_stream_filter(filter))
            index > 1 && print(io, ',')
            print(io, JSON.json(key), ':', JSON.json(values))
        end
        print(io, '}')
        return String(take!(io))
    end

    """
        userdata_stream_signature_payload(apiKey, timestamp; filter=nothing) -> String

    The exact text to sign for `userDataStream.subscribe.signature`: the request
    parameters sorted by name and joined as `name=value` with `&`, WITHOUT percent
    encoding (WebSocket API signature rule), with the filter in its canonical JSON
    form. Sign it with the key that belongs to `apiKey` and pass the result as
    `signature` together with the same `timestamp` and `filter`.
    """
    function userdata_stream_signature_payload(apiKey::AbstractString, timestamp::Integer; filter=nothing)
        isnothing(filter) && return "apiKey=$apiKey&timestamp=$timestamp"
        return "apiKey=$apiKey&filter=$(userdata_stream_filter_json(filter))&timestamp=$timestamp"
    end

    # Request-parameter form of a filter. A `Dict` does not preserve key order, but
    # the order inside the request object is irrelevant: only the signed payload
    # (see `userdata_stream_filter_json`) is order-sensitive.
    filter_param(filter::Vector{Pair{String,Vector{String}}}) = Dict{String,Any}(filter)

    """
        userdata_stream_subscribe(client; filter=nothing)

    Subscribe to the User Data Stream in the current WebSocket connection.

    This method requires an authenticated WebSocket connection using Ed25519 keys.
    User Data Stream events are available in both JSON and SBE sessions.

    `filter` (optional, Binance 2026-11-11, rolled out gradually) restricts which
    events are delivered, e.g. `filter=(e=["executionReport"], x=["TRADE"])` for
    fills only. See [`userdata_stream_filter`](@ref). Without it every event of the
    account is delivered.

    If the session already has a subscription it is returned as is and a supplied
    `filter` is NOT applied; unsubscribe first to change the filter.

    The filter of the last successful subscription is remembered on the client and
    reused by the automatic re-subscribe after a reconnect.

    Weight: 2

    Returns a result with subscriptionId field.
    """
    function userdata_stream_subscribe(client::WebSocketClient; filter=nothing)
        # Validate before any request is sent.
        canonical_filter = isnothing(filter) ? nothing : userdata_stream_filter(filter)
        params = Dict{String,Any}()
        isnothing(canonical_filter) || (params["filter"] = filter_param(canonical_filter))

        # Check if there's already an active user data stream subscription
        try
            subs_response = session_subscriptions(client)
            if !isnothing(subs_response) && !isempty(subs_response)
                if isnothing(filter)
                    @info "User data stream already has $(length(subs_response)) active subscription(s). Skipping new subscription."
                else
                    @warn "User data stream already has $(length(subs_response)) active subscription(s); the requested filter was NOT applied. Unsubscribe first to change the filter."
                end
                return subs_response[1]  # Return the existing subscription
            end
        catch e
            # If checking subscriptions fails, proceed with subscription attempt
            @debug "Could not check existing subscriptions: $e"
        end

        result = send_request(client, "userDataStream.subscribe", params)
        client.user_data_filter = canonical_filter
        return result
    end

    """
        userdata_stream_unsubscribe(client; subscriptionId)

    Stop listening to the User Data Stream in the current WebSocket connection.
    
    When called with no subscriptionId parameter, this will close all subscriptions.
    When called with subscriptionId, this will attempt to close that specific subscription.
    
    Note: session.logout will only close the subscription created with userDataStream.subscribe
    but not subscriptions opened with userDataStream.subscribe.signature.
    
    Weight: 2
    """
    function userdata_stream_unsubscribe(client::WebSocketClient; subscriptionId::Union{Int,Nothing}=nothing)
        if !isnothing(client.ws_connection) && !WebSockets.isclosed(client.ws_connection)
            try
                params = Dict{String,Any}()
                !isnothing(subscriptionId) && (params["subscriptionId"] = subscriptionId)
                return send_request(client, "userDataStream.unsubscribe", params)
            catch e
                @warn "Failed to send userDataStream.unsubscribe, likely because the connection was already closed. Error: $e"
            end
        else
            @info "WebSocket connection already closed. Skipping userDataStream.unsubscribe."
        end
        return nothing
    end

    """
        session_subscriptions(client)

    List all active User Data Stream subscriptions in the current session.
    
    Users are expected to track on their side which subscription corresponds to which account.
    
    Weight: 2
    Data Source: Memory
    
    Returns an array of subscriptions with subscriptionId fields.
    """
    function session_subscriptions(client::WebSocketClient)
        return send_request(client, "session.subscriptions", Dict{String,Any}())
    end

    """
        userdata_stream_subscribe_signature(client, apiKey, timestamp, signature; filter=nothing)

    Subscribe to User Data Stream using signature subscription for a specific API key.
    This allows subscribing to User Data Stream for any account with valid API key and signature.
    
    Weight: 2
    Data Source: Memory
    
    # Parameters
    - `apiKey`: API key for the account
    - `timestamp`: Request timestamp
    - `signature`: Request signature
    - `filter`: Optional event filter (Binance 2026-11-11), see
      [`userdata_stream_filter`](@ref). `signature` is computed by the caller, so
      the filter must already be part of the signed payload in its canonical form:
      `apiKey=...&filter={"e":["executionReport"]}&timestamp=...`.
      [`userdata_stream_signature_payload`](@ref) builds that text.
      Re-subscribing with a new request replaces the active filter.
    
    Returns a result with subscriptionId field.
    """
    function userdata_stream_subscribe_signature(client::WebSocketClient, apiKey::String, timestamp::Int, signature::String; filter=nothing)
        params = Dict{String,Any}(
            "apiKey" => apiKey,
            "timestamp" => timestamp,
            "signature" => signature
        )
        isnothing(filter) || (params["filter"] = filter_param(userdata_stream_filter(filter)))
        return send_request(client, "userDataStream.subscribe.signature", params)
    end

end # module WebSocketAPI
