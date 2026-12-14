module Binance
# Include all submodule files
include("Config.jl")
include("Errors.jl")
include("Types.jl")
include("Filters.jl")
include("Signature.jl")
include("RateLimiter.jl")
include("RESTAPI.jl")
include("MarketDataStreams.jl")
include("SBEMarketDataStreams.jl")
include("Account.jl")
include("Convert.jl")
include("Events.jl")
include("WebSocketAPI.jl")
include("OrderBookManager.jl")
include("Notifier.jl")
include("Holding.jl")

# Import from submodules
using .Config
using .Errors
using .Types
using .Filters
using .RESTAPI
using .MarketDataStreams
using .SBEMarketDataStreams
using .WebSocketAPI
using .RateLimiter
using .Account
using .Convert
using .Signature
using .Events
using .OrderBookManagers
using .Notifier
using .Holding

# Resolve names intentionally shared by REST and WebSocket APIs. Keeping these
# methods at the package root preserves one dispatch-based public API without
# relying on ambiguous `using` imports.
const RateLimit = Types.RateLimit
const Trade = Types.Trade

ping(client::RESTClient, args...; kwargs...) = RESTAPI.ping(client, args...; kwargs...)
ping(client::WebSocketClient, args...; kwargs...) = WebSocketAPI.ping(client, args...; kwargs...)

test_order(client::RESTClient, args...; kwargs...) = RESTAPI.test_order(client, args...; kwargs...)
test_order(client::WebSocketClient, args...; kwargs...) = WebSocketAPI.test_order(client, args...; kwargs...)

cancel_all_orders(client::RESTClient, args...; kwargs...) = RESTAPI.cancel_all_orders(client, args...; kwargs...)
cancel_all_orders(client::WebSocketClient, args...; kwargs...) = WebSocketAPI.cancel_all_orders(client, args...; kwargs...)

cancel_replace_order(client::RESTClient, args...; kwargs...) = RESTAPI.cancel_replace_order(client, args...; kwargs...)
cancel_replace_order(client::WebSocketClient, args...; kwargs...) = WebSocketAPI.cancel_replace_order(client, args...; kwargs...)

amend_order(client::RESTClient, args...; kwargs...) = RESTAPI.amend_order(client, args...; kwargs...)
amend_order(client::WebSocketClient, args...; kwargs...) = WebSocketAPI.amend_order(client, args...; kwargs...)

place_oco_order(client::RESTClient, args...; kwargs...) = RESTAPI.place_oco_order(client, args...; kwargs...)
place_oco_order(client::WebSocketClient, args...; kwargs...) = WebSocketAPI.place_oco_order(client, args...; kwargs...)

place_oto_order(client::RESTClient, args...; kwargs...) = RESTAPI.place_oto_order(client, args...; kwargs...)
place_oto_order(client::WebSocketClient, args...; kwargs...) = WebSocketAPI.place_oto_order(client, args...; kwargs...)

place_otoco_order(client::RESTClient, args...; kwargs...) = RESTAPI.place_otoco_order(client, args...; kwargs...)
place_otoco_order(client::WebSocketClient, args...; kwargs...) = WebSocketAPI.place_otoco_order(client, args...; kwargs...)

place_opo_order(client::RESTClient, args...; kwargs...) = RESTAPI.place_opo_order(client, args...; kwargs...)
place_opo_order(client::WebSocketClient, args...; kwargs...) = WebSocketAPI.place_opo_order(client, args...; kwargs...)

place_opoco_order(client::RESTClient, args...; kwargs...) = RESTAPI.place_opoco_order(client, args...; kwargs...)
place_opoco_order(client::WebSocketClient, args...; kwargs...) = WebSocketAPI.place_opoco_order(client, args...; kwargs...)

cancel_order_list(client::RESTClient, args...; kwargs...) = RESTAPI.cancel_order_list(client, args...; kwargs...)
cancel_order_list(client::WebSocketClient, args...; kwargs...) = WebSocketAPI.cancel_order_list(client, args...; kwargs...)

place_sor_order(client::RESTClient, args...; kwargs...) = RESTAPI.place_sor_order(client, args...; kwargs...)
place_sor_order(client::WebSocketClient, args...; kwargs...) = WebSocketAPI.place_sor_order(client, args...; kwargs...)

test_sor_order(client::RESTClient, args...; kwargs...) = RESTAPI.test_sor_order(client, args...; kwargs...)
test_sor_order(client::WebSocketClient, args...; kwargs...) = WebSocketAPI.test_sor_order(client, args...; kwargs...)

get_my_trades(client::RESTClient, args...; kwargs...) = RESTAPI.get_my_trades(client, args...; kwargs...)
orders_all(client::WebSocketClient, args...; kwargs...) = WebSocketAPI.all_orders(client, args...; kwargs...)

# Export client types and configuration
export RESTClient, MarketDataStreamClient, SBEStreamClient, WebSocketClient, BinanceConfig, BinanceRateLimit
export close_idle_connections!
# Rate-limit accounting: per-endpoint weights and the shared per-IP/per-account limiter
export EndpointCost, endpoint_cost, ws_method_cost, shared_rate_limiter, used_capacity

# Export exception types
export BinanceException, BinanceError, MalformedRequestError, UnauthorizedError,
    WAFViolationError, CancelReplacePartialSuccess, RateLimitError,
    IPAutoBannedError, BinanceServerError

# Export data types
export ExchangeInfo, RateLimit, SymbolInfo, Order, Trade, Kline, Ticker24hr
export DecimalPrice, DecimalInput, to_decimal_string
export ExecutionRule, SymbolExecutionRules, ExecutionRulesResponse, ReferencePrice
export AbstractReferencePriceCalculation, ArithmeticMeanCalculation, ExternalCalculation
export BlockTrade

# Export Event types
export ExecutionReport, OutboundAccountPosition, BalanceUpdate, ListStatus, ServerShutdown

# Export RESTAPI functions
export get_server_time, synchronize_time!, get_exchange_info, ping
export get_symbol_ticker, get_orderbook, get_recent_trades, get_historical_trades, get_historical_block_trades
export place_order, test_order, cancel_order, cancel_all_orders, cancel_replace_order, amend_order
export get_open_orders, get_order, get_all_orders, get_my_trades
export place_oco_order, place_oto_order, place_otoco_order, place_opo_order, place_opoco_order, cancel_order_list
export place_sor_order, test_sor_order, get_order_list, get_all_order_lists, get_open_order_lists
export get_agg_trades, get_klines, get_ui_klines, get_avg_price, get_trading_day_ticker, get_ticker
export get_execution_rules, get_reference_price, get_reference_price_calculation

# Export MarketDataStreams functions
export subscribe, subscribe_ticker
export subscribe_depth, subscribe_kline, subscribe_trade, subscribe_agg_trade, subscribe_block_trade
export subscribe_user_data, unsubscribe, close_all_connections, list_active_streams
export subscribe_mini_ticker, subscribe_all_tickers, subscribe_all_mini_tickers
export subscribe_book_ticker, subscribe_all_book_tickers, subscribe_diff_depth
export subscribe_rolling_ticker, subscribe_combined, subscribe_avg_price
export subscribe_reference_price

# Export SBEMarketDataStreams functions
export sbe_subscribe, sbe_unsubscribe, sbe_subscribe_trade, sbe_unsubscribe_trade
export sbe_subscribe_best_bid_ask, sbe_unsubscribe_best_bid_ask, sbe_subscribe_combined
export sbe_subscribe_depth, sbe_unsubscribe_depth, sbe_subscribe_depth20, sbe_unsubscribe_depth20
export sbe_close_all, sbe_list_streams, connect_sbe!

# Export dedicated SBE market-stream data types (stream schema 1:0)
export TradeEvent, TradeData, BestBidAskEvent, DepthSnapshotEvent, DepthDiffEvent

# Export WebSocket API functions - Authentication
export connect!, session_logon, session_status, exchangeInfo, session_logout, disconnect!

# Export WebSocket API functions - Market Data
export depth, trades_recent, trades_historical, block_trades_historical, trades_aggregate
export klines, ui_klines, avg_price, ticker_24hr, ticker_trading_day
export ticker, ticker_price, ticker_book
export execution_rules, reference_price, reference_price_calculation

# Export WebSocket API functions - Trading
export test_order, cancel_replace_order, amend_order, cancel_all_orders

# Export WebSocket API functions - Order Lists
export place_oco_order, place_oto_order, place_otoco_order, place_opo_order, place_opoco_order, cancel_order_list

# Export WebSocket API functions - SOR
export place_sor_order, test_sor_order

# Export WebSocket API functions - Account
export account_status, account_rate_limits_orders, orders_open, orders_all, my_trades
export open_orders_status, all_orders, order_list_status, open_order_lists_status
export all_order_lists, my_prevented_matches, my_allocations, account_commission
export order_amendments

# Export WebSocket API functions - User Data Stream
export user_data_stream_start, user_data_stream_ping, user_data_stream_stop, on_event
export userdata_stream_subscribe, userdata_stream_unsubscribe, session_subscriptions
export userdata_stream_subscribe_signature
export userdata_stream_filter, userdata_stream_filter_json, userdata_stream_signature_payload

# Export Account functions
export get_api_key_permission, get_account_info, get_deposit_history, get_deposit_address
export withdraw, get_asset_detail, get_trade_fee, dust_transfer, get_dust_log
export get_account_status, get_api_trading_status, get_withdraw_history

# Export Convert functions
export convert_exchange_info, convert_asset_info, convert_get_quote, convert_accept_quote
export convert_order_status, convert_wait_order_status, convert_fill_price
export convert_trade_flow, convert_limit_place_order
export convert_limit_cancel_order, convert_limit_query_open_orders

# Export Signature functions
export HmacSigner, Ed25519Signer, RsaSigner, NoSigner, BinanceSigner, create_signer

# Export OrderBookManager types and functions
export OrderBookManager, PriceQuantity, OrderBookSnapshot
export start!, stop!, is_ready
export get_best_bid, get_best_ask, get_spread, get_mid_price
export get_bids, get_asks, get_orderbook_snapshot
export calculate_vwap, calculate_depth_imbalance

# Export Config functions (for BinanceFIX to use)
export load_config

# Export ntfy notification helpers
export send_to_ntfy, notify_ntfy, install_ntfy_logger!, restore_logger!, NtfyLogger

# Export Holding & MWRR functions
export Holding, HoldingTrade, AssetHolding, OpenLot, MWRRThresholds, MWRRCheckResult
export buy!, sell!, transfer_in!, current_quantity, total_buy_cost, proceeds, total_fee
export holding_cost_per_unit, current_value, profit, position_profit_rate
export open_lots, whole_holding_effective_days, cashflows, mwrr, lot_mwrr, check_mwrr
export update_holding_from_trades!, update_holding_from_convert!, sync_holding!
export format_holding_mwrr, load_mwrr_config

end # module Binance
