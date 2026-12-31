# Binance.jl

A comprehensive, high-performance Julia SDK for Binance Spot Trading APIs.

## Overview

Binance.jl provides complete access to Binance's trading infrastructure:
- **REST API** for account management and trading operations
- **WebSocket streams** for real-time market data (JSON and high-performance SBE binary)
- **WebSocket API** for interactive real-time trading
- **OrderBookManager** for local order book with sub-millisecond access

## Table of Contents

- [Recent Updates](#recent-updates)
- [Features](#features)
- [Installation](#installation)
- [Quick Start](#quick-start)
- [Documentation](#documentation)
- [Examples](#examples)
- [Architecture](#architecture)
- [Contributing](#contributing)
- [License](#license)

## Recent Updates

### v0.20.2 - Spot TLS compatibility and WebSocket reconnects (2026-12-31)

The WebSocket API now resets its retry budget and backoff after each successful
handshake. Heartbeats and setup retries stay tied to their original connection.
This release includes BinanceFIX 0.7.2, which requires TLS 1.2 or newer.

#### Spot TLS rollout (2027-01-12)

[Binance's 2026-12-28 notice](https://developers.binance.com/zh-CN/docs/products/spot/CHANGELOG#2026-12-28)
schedules the change for **2027-01-12 around 07:00 UTC (15:00 China time)**.
[Spot Testnet](https://developers.binance.com/zh-CN/docs/products/spot/testnet/CHANGELOG#2026-12-22)
already uses the new policy. It applies to REST, the WebSocket
API, JSON and SBE market data streams, and FIX Order Entry, Drop Copy and
Market Data. TLS 1.0, TLS 1.1 and unlisted TLS 1.2 suites are retired.

| Server protocol | Accepted cipher suites |
|---|---|
| TLS 1.2 | `ECDHE-ECDSA-AES128-GCM-SHA256`, `ECDHE-RSA-AES128-GCM-SHA256`, `ECDHE-ECDSA-AES256-GCM-SHA384`, `ECDHE-RSA-AES256-GCM-SHA384` |
| TLS 1.3 | `TLS_AES_128_GCM_SHA256`, `TLS_AES_256_GCM_SHA384`, `TLS_CHACHA20_POLY1305_SHA256` |

Supported key exchange groups: `X25519MLKEM768`, `SecP256r1MLKEM768`,
`SecP384r1MLKEM1024`, `x25519`, `secp256r1`, `secp384r1`, `secp521r1`.
Only one compatible combination is needed; hybrid groups are optional.
HTTP.jl 2.x (REST and all WebSockets) already negotiates compatible defaults.
[BinanceFIX](BinanceFIX/README.md#connecting) sets a TLS 1.2 minimum without
lowering a stricter OpenSSL policy. No `config.toml` change is required.
Check any TLS-terminating proxies or custom cipher policies against Testnet
before the switch; upgrade incompatible clients rather than disabling verification.

Connections may drop during the rollout:
- **REST:** transient GET failures are retried. If a trading request loses its
  response, check order status before resubmitting; writes are not replayed.
- **WebSocket API:** each successful handshake resets `max_reconnect_attempts`.
  Each dial still counts against the connection limit. After retry exhaustion,
  call `connect!` again and verify session and user stream status.
- **JSON and SBE streams:** the clients reconnect and restore subscriptions.
  For incremental depth, resync from a snapshot if update IDs show a gap.
- **FIX:** the application must reconnect, log on and restore subscriptions;
  see [FIX recovery](BinanceFIX/README.md#connecting).

### v0.20.1 - Per-lot LIFO MWRR and holding summary polish (2026-12-14)

Extended `Binance.Holding` to calculate per-lot and cumulative-tranche MWRR in
addition to whole-position MWRR:
- Added `OpenLot`, `open_lots` (LIFO sell matching), and `lot_mwrr` (individual
  open-lot and cumulative-tranche MWRR ordered by `lot_order = "price" | "date"`).
- Updated `check_mwrr` and `format_holding_mwrr` to report per-lot and
  whole-position MWRR together, trigger alerts when individual lots or tranches
  meet thresholds even if older lots drag down the whole position, and remove
  the redundant current price from the holding summary line.

### v0.20.0 - Holding MWRR tracking and threshold alerts (2026-12-14)

Added the `Holding` module (`src/Holding.jl`) for tracking spot/convert
positions and calculating Money-Weighted Rate of Return (MWRR / XIRR via
`Roots.jl`):
- Reconstruct holdings from existing REST APIs (`get_my_trades` and
  `convert_trade_flow`) via `sync_holding!`.
- Calculate daily, monthly, and annual MWRR with `mwrr` and evaluate alert
  thresholds with `check_mwrr` (`MWRRThresholds`).
- Configure MWRR thresholds, lookback window, and alert cooldown under `[mwrr]`
  in `config.toml` (loaded via `load_mwrr_config`, enabled by default).

### v0.19.3 - Confirmed Convert fill prices (2026-12-05)

Use `convert_wait_order_status` to distinguish pending, completed, and failed
conversions, and `convert_fill_price` to calculate the effective price from
the completed order's debited and credited amounts. See
[Convert fill notifications](#convert-fill-notifications).

### v0.19.2 - Binance SBE incremental depth rollout (2026-11-30)

This documentation update includes BinanceFIX 0.7.1. Binance plans to switch
[SBE WebSocket `@depth`](docs/SBE.md#supported-streams)
and [FIX SBE incremental depth](BinanceFIX/README.md#fix-sbe-incremental-depth)
from 20ms to 10ms on 2026-12-15 at approximately 07:00 UTC. No client
configuration changes are needed. SBE `@depth20` snapshots remain at 50ms.

### v0.19.1 - Binance API changelog 2026-11-24 (2026-11-24)

- **Expanded order-book depth** — REST and WebSocket API depth requests accept
  up to 7500 levels, with the documented 5001–7500 request-weight tier.
- **Deeper local order books** — `OrderBookManager` and FIX depth streams now
  support the new depth range. Convert strategy examples use 5000 analysis
  levels with a 7500-level order-book snapshot.

### v0.19.0 - Binance API changelog 2026-11-11 (2026-11-18)

Includes BinanceFIX 0.7.0. All additions are optional; see the
[changelog](CHANGELOG.md) for rollout dates.

- **Filtered user data streams** — subscribe to just the events you need:

  ```julia
  # Fills on BTCUSDT only; the filter survives automatic reconnects.
  userdata_stream_subscribe(ws_client; filter=(e=["executionReport"], s=["BTCUSDT"], x=["TRADE"]))
  ```

  Keys are `e` (event type), `s` (symbol), `a` (asset) and `x` (execution type).
  For `userdata_stream_subscribe_signature`, sign the text returned by
  `userdata_stream_signature_payload(apiKey, timestamp; filter=...)`.
- **Quote notional limit on BUY orders** — cap the quote asset an order may
  spend while keeping its quantity: `place_order(rest, "BTCUSDT", "BUY", "MARKET";
  quantity=1, quote_notional_limit=60000)` (REST) or `quoteNotionalLimit=` on
  the WebSocket API. Check `marketQuoteNotionalLimitAllowed` /
  `limitQuoteNotionalLimitAllowed` on `SymbolInfo`. Binance enables the feature
  some time after 2026-11-20 07:00 UTC.
- **New response fields** — `Order.quoteNotionalLimit`, `ExecutionReport.Qq`,
  `ExecutionReport.eV` (STP mode the engine actually applied), and
  `ServerShutdown.T` (announced shutdown time).
- **Error codes corrected** — `PARAM_OVERFLOW` is `-1018`; `-1108` is now
  `BAD_ASSET`.
- **BinanceFIX 0.7.0 (breaking)** — sessions connect to `fix-*.binance.com`
  over TLS directly; stunnel support is removed, so a `[fix]` host of
  `127.0.0.1` must be changed or the section dropped. FIX SBE responses are
  decoded per schema (`Int64` ids, `nothing` for nulls, char enums as wire
  values), and logon now works for both text FIX and FIX SBE. See
  [BinanceFIX/README.md](BinanceFIX/README.md).

### v0.18.2 - Binance API documentation sync (2026-10-30)

Documentation-only release covering the Binance API notices dated 2026-10-27
and 2026-10-30. Includes BinanceFIX 0.6.1.

- REST/WebSocket API SBE schema `3:3` will retire on **2026-11-09**; the
  current production schema is `3:5`. This SDK's REST/WebSocket API clients
  use JSON, and its dedicated SBE market streams use the separate `1:0`
  schema. See [schema versions and migration guidance](docs/SBE.md#schema-versions).
- Binance documented the existing FIX `ExpiryReason (25056)` field.
  `BinanceFIX` already parses it in text FIX and FIX SBE; see the
  [field values and representations](BinanceFIX/README.md#execution-report-expiry-reason).

### v0.18.0 - ntfy notifications

- **Push signals and fills to your phone** — the new `Notifier` module forwards
  key events to an [ntfy](https://ntfy.sh) topic. `NtfyLogger` wraps the global
  logger so any log at/above a configurable level, or any record tagged
  `ntfy=true`, is pushed while console/file output stays unchanged. Configure it
  under `[ntfy]`; `install_ntfy_logger!` / `send_to_ntfy` are exported.
- **Never blocks trading** — sends are async and failure-tolerant (errors log
  once to stderr), and a local ntfy server is reached directly, bypassing the
  configured proxy.

### v0.17.0 - SBE reconnects for good

- **The feed no longer dies quietly** — the SBE reconnect loop used to give up
  permanently after `max_reconnect_attempts` failures, leaving a strategy running
  on frozen data. Once a stream has delivered data at least once, drops are now
  retried forever at capped backoff; `max_reconnect_attempts` only bounds the
  initial connect so startup still fails fast on misconfiguration.
- **`sbe_force_reconnect!`** closes the live socket to force a re-dial, so an
  external freeze watchdog can break out of a half-open TUN/proxy connection that
  `read_idle_timeout` never sees drop.

### v0.16.0 - Connection resilience

- **SBE connects like it means it** — `connect_sbe!` now waits through the
  configured retries instead of bailing on the first handshake timeout;
  concurrent callers share one connection task, and `sbe_close_all` interrupts
  retry backoff and rejects handshakes that land after closing. The default port
  moves to TLS 443 (9443 opt-in via `port=9443`) for networks that disrupt it.
- **REST reads survive flaky links** — GET requests retry transient TLS timeouts
  and truncated HTTP/2 responses up to three times, re-signing and re-reserving
  rate-limit capacity per attempt. Writes and permanent errors are sent once.
- **Deferred time sync** — `RESTClient(config; sync_time=false)` plus
  `synchronize_time!` lets a process reuse an already-connected WebSocket API
  client's server time instead of a separate REST round trip. Constructors now
  also accept a `BinanceConfig` directly.
- **HTTP.jl 2.6.7 or newer is required** for the transport-error classification.

### v0.15.0 - Weight-accurate rate limiting

- **`REQUEST_WEIGHT` now counts weight, not requests** — the limiter charged one
  unit per call, so 30 `convert/getQuote` requests (weight 200 each) registered as
  30/6000 while the exchange had already charged the full 6000. Every endpoint's
  documented weight now lives in `RateLimiter.jl`, including the ones that vary
  with parameters (`depth` limit, symbol counts, `computeCommissionRates`).
- **Order endpoints classified by method, not substring** —
  `occursin("/api/v3/order", endpoint)` treated `GET /api/v3/order` as an order
  placement, so 60 order-status queries exhausted the 50-per-10s order budget
  (blocking for ten seconds) while their real weight went unrecorded. Cost is now
  keyed on `(method, path)`.
- **Weight settled against the response** — the 2026-04-02 change makes order
  placement and cancellation free *on success* but still charged on failure. The
  limiter reserves the documented weight and releases it once the outcome is known.
- **Usage reconciled from the server** — REST responses' `X-MBX-USED-WEIGHT-*` and
  `X-MBX-ORDER-COUNT-*` headers are now read. Previously a REST-only client never
  learned its real consumption: the server reported 697 used weight while the
  client's own tally was in single digits.
- **One limiter per credential** — `REQUEST_WEIGHT`/`RAW_REQUESTS` are per IP and
  `ORDERS` per account, but each client built its own limiter, so a process running
  REST and WebSocket together believed it had two full budgets.
- **Cheaper window maintenance** — expiry is a prefix removal (`popfirst!`) rather
  than a full `filter!` rescan on every request, which cost 6.8 ms once
  `RAW_REQUESTS` held 300k entries. Server usage syncs as one aggregate charge
  instead of thousands of identically-dated entries.
- 56 new rate-limit tests (398 → 454).

### v0.14.0 - FIX ListStatus schema sync (2026-09-02)

- **`ListStatusMsg.symbol` removed** — Binance dropped the top-level
  `Symbol (55)` from `ListStatus <N>` in the QuickFIX order-entry schema and the
  API docs; the server had already stopped sending it. Use
  `get_list_symbol(msg)`, which reads the symbol from the first `NoOrders` (73)
  entry — every leg of an OCO/OTO/OTOCO list trades the same symbol. A gateway
  that still sends the legacy field can read it from `raw_fields[TAG_SYMBOL]`.
- **More robust group parsing** — tag 55 previously served double duty as both
  the top-level symbol and the `NoOrders` entry delimiter, told apart only by
  parser state. Dropping the top-level read removes the ambiguity, so the
  current and legacy message shapes now parse identically.
- BinanceFIX 0.6.0; the `Binance` package itself is unchanged.

### v0.13.0 - JSON.jl 1.x

- **Replaced JSON3.jl and StructTypes.jl with JSON.jl 1.x** — JSON3 is marked
  `[deprecated]` upstream; JSON.jl 1.0 absorbed its design and moved struct
  mapping to StructUtils.jl. All 63 `StructTypes` declarations are gone, replaced
  by field tags on the struct definitions themselves.
- **Faster typed parsing** — filling a struct straight from the bytes is
  **3.7x faster and allocates 6.2x less** than decode-then-convert (1000
  `myTrades`: 0.76 ms / 546 KiB vs 2.83 ms / 3363 KiB). `exchangeInfo` for 100
  symbols is 1.5x faster, 2.5x less memory.
- **`make_request` now returns a `JSON.Object`** instead of a `JSON3.Object`.
  Property access, symbol/string indexing, `haskey`, `get` and
  `isa AbstractDict` all behave the same, so pass-through call sites are
  unaffected. Code that tested `isa JSON3.Object` should test `isa AbstractDict`.
- **Clearer filter errors** — an unrecognised `filterType` raises an
  `ArgumentError` naming the value instead of a `FieldError` about an internal
  NamedTuple. Unknown filters still fail loudly rather than being dropped:
  silently losing a `LOT_SIZE` would let an order violate `stepSize`.
- 285 new deserialization tests (113 → 398), asserting every response type field
  by field in both the lazy and the materialized path.

### v0.12.3 - HTTP.jl 2.x alignment

- **Fixed `depth()` deserialization** — `OrderBook` used the generic
  `StructTypes.Struct()` mapping, which cannot construct its `CustomStruct`
  `PriceLevel` elements; every `depth(ws_client, symbol)` call raised a
  `MethodError`. It now provides explicit `construct`/`lower` methods.
- **Error-safe retries** — Signed REST requests are no longer replayed by the
  HTTP client (a replay reuses the original `timestamp`/`signature`, so it can
  land outside `recvWindow`, and amend/cancel would be re-sent against live
  orders). Rate-limit responses (`429`/`418`/`403`) are never retried on the
  transport level, since retrying them escalates a violation into an IP ban.
- **Single error path** — Non-2xx responses now stay on the normal return path
  (`status_exception = false`), so `handle_error` is the only place that maps
  Binance error payloads to exceptions. `401` maps to `UnauthorizedError`.
  `Retry-After` is read through `HTTP.header` (case-insensitive, canonicalized)
  and an unparseable value warns instead of throwing.
- **Credential safety** — REST requests no longer follow redirects: HTTP.jl only
  strips standard credential headers across origins, so `X-MBX-APIKEY` would
  otherwise be replayed to a redirect target. The API key is now a `Client`
  default header instead of being rebuilt per call.
- **Dead-connection detection** — All WebSocket connections (market streams,
  WebSocket API, SBE streams) set `read_idle_timeout`, so a silently dropped TCP
  connection surfaces as a 1006 close and triggers a reconnect instead of
  blocking the reader forever.
- **Jittered reconnect backoff** — Reconnect loops use exponential backoff with
  jitter (`RateLimiter.backoff_delay`) instead of a fixed delay, and every
  re-dial reserves a connection-limiter slot, so an exchange-side outage cannot
  exhaust the 300-connections-per-5-minutes budget in lockstep.
- **Proxy defaults** — An empty `proxy` in `config.toml` now means "use the
  standard `HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY`/`NO_PROXY` environment
  variables" (HTTP.jl's default) rather than forcing a direct connection.
- **Idle-connection control** — Added `close_idle_connections!(rest_client)` to
  drop pooled connections that intermediaries may have silently dropped, without
  closing the client.
- **Lower request latency** — WebSocket API response waiting blocks on the
  response channel instead of polling it every 50 ms, and REST JSON is parsed
  straight from the response byte buffer without an intermediate `String` copy.

### v0.12.2 - REST connection pooling

- **Reusable HTTP client** — `RESTClient` now owns a long-lived
  `HTTP.Client` / `HTTP.Transport` (HTTP.jl 2.x) instead of creating a fresh
  transport per request. TCP/TLS connections and ALPN HTTP/2 sessions are
  pooled and reused across calls, cutting latency for rate-limited trading
  loops. Proxy policy from `config.toml` is configured once on the transport.
- **Lifecycle management** — Added `close(rest_client)` / `isopen(rest_client)`
  to release idle connections; requests through a closed client raise
  `ArgumentError` (HTTP.jl closed-client poisoning).

### v0.12.1 - Strategy startup and SBE stream hotfixes

- **Immediate first connection** — Fixed a rate-limiter control-flow bug that
  repeatedly reserved connection slots until the five-minute WebSocket limit
  was exhausted, making strategy startup appear to hang.
- **Regression coverage** — Added a test ensuring one connection attempt
  consumes exactly one limiter slot and returns immediately.
- **SBE market-stream schema** — Corrected the dedicated market-data decoder
  from the WebSocket API schema ID `3` to the official `spot_stream` schema
  `1:0`, restoring Trade, best-bid/ask, and depth stream decoding.

### v0.12.0 - Precision, concurrency, and protocol hardening

- **Exact order validation** — Price and quantity filters accept decimal
  strings and fixed-point values without binary floating-point boundary errors.
- **Thread-safe clients** — REST caches, WebSocket request state,
  subscriptions, callbacks, and `OrderBookManager` state are synchronized;
  callbacks execute outside internal locks.
- **Safer SBE/FIX processing** — Added strict framing and bounds validation,
  allocation-reduced integer codecs, supervised monitor tasks, and timeout
  handling that does not leave orphan readers.
- **Configuration and API fixes** — Corrected testnet endpoints, added the
  exported `load_config` helper, restored missing root exports, and fixed
  `REQUEST_WEIGHT` rate-limit accounting.
- **BinanceFIX 0.5.0** — Includes the corresponding session, framing,
  concurrency, and encoder/decoder improvements. Julia 1.11+ is supported.

---

**Complete version history:** [CHANGELOG.md](CHANGELOG.md)

## Features

### 🚀 Core Capabilities

| Feature | Description |
|---------|-------------|
| **REST API** | All Spot Account and Trading endpoints |
| **WebSocket Streams** | Real-time market data (ticker, kline, depth, trades) |
| **SBE Streams** | High-performance binary market data (60-70% less bandwidth) |
| **WebSocket API** | Interactive real-time trading with heartbeat |
| **OrderBookManager** | Local order book with < 1ms latency access |
| **Convert API** | Limit orders and quotes for token conversion |
| **Authentication** | Ed25519, RSA, and HMAC-SHA256 signature support |
| **Rate Limiting** | Automatic compliance with Binance limits |
| **Error Handling** | Comprehensive error types and recovery |

### ✅ Currently Implemented

#### REST API Endpoints
- **General**: Ping, Server Time, Exchange Info
- **Market Data**: Order Book, Trades (Recent/Historical/Aggregate), Klines, Tickers, Prices
- **Spot Trading**: Orders (Place/Cancel/Status), OCO Orders, Account Info, Order History, Rate Limits
- **Strategy Helpers**: Real-time trade strategy helpers with colored order book display

#### WebSocket Market Streams
- **Real-time Data**: Tickers, Klines, Depth, Aggregate Trades
- **All Market Symbols**: Support for individual and combined streams
- **Connection Management**: Auto-reconnect with heartbeat, ping/pong handling

#### SBE Market Data Streams ⚡ v0.6.0
- **Binary Encoding**: 60-70% less bandwidth than JSON
- **Complete Decoder**: All 4 message types (Trade, BestBidAsk, Depth, DepthSnapshot)
- **Low Latency**: 30-50% lower latency vs JSON streams
- **Convenience Functions**: Subscribe/unsubscribe for all stream types
- **Auto-Reconnect**: Automatic reconnection with detailed error diagnostics

#### OrderBookManager ⭐ v0.5.0
- **Local Order Book**: Continuously-synchronized with automatic WebSocket + REST sync
- **Near-Zero Latency**: < 1ms access (vs 20-100ms for REST/WebSocket)
- **Deep Market**: Up to 5000 price levels
- **Built-in Analytics**: VWAP calculation and depth imbalance analysis
- **Auto-Recovery**: Automatic reconnection and resynchronization

#### WebSocket API
- **Session Management**: Logon, Status, Logout
- **Trading Operations**: Place/Cancel/Modify orders with full validation
- **Order Lists**: OCO/OTO/OTOCO support
- **Account Queries**: Balances, Orders, Execution Reports, Commission Rates
- **Smart Order Routing**: SOR orders for optimized execution
- **User Data Streams**: Real-time account updates

### 🔄 Roadmap

- Margin Account and Trading
- Futures API support
- Sub-account Management
- Advanced SAPI Endpoints (Savings, Mining, BLVT, BSwap, Fiat)
- Enhanced WebSocket User Data Event parsing
- Performance optimizations and benchmarks

## Installation

```julia
using Pkg
Pkg.add("https://github.com/rzhli/Binance.jl.git")
```

## Quick Start

### Configuration

Create `config.toml` from the example:

```bash
cp config_example.toml config.toml
```

Edit with your credentials:

```toml
[api]
api_key = "YOUR_API_KEY"
secret_key = "YOUR_SECRET_KEY"

# For WebSocket API and SBE streams
signature_method = "ED25519"
private_key_path = "key/ed25519-private.pem"
private_key_pass = "YOUR_PASSWORD"

[connection]
testnet = false
# Leave empty to use the standard HTTP_PROXY / HTTPS_PROXY / ALL_PROXY / NO_PROXY
# environment variables; set explicitly to override them.
proxy = ""  # e.g. "http://127.0.0.1:7890" or "socks5://127.0.0.1:7891"

[ntfy]
# Push trigger signals / order fills to an ntfy topic (set enabled = false to disable).
enabled = true
url = "http://127.0.0.1:2586"  # local server is reached directly, bypassing proxy
token = "YOUR_NTFY_TOKEN"
topic = "Binance"
min_level = "Warn"  # records tagged ntfy=true are forwarded regardless of level
```

See `config_example.toml` for all options.

Load the configuration explicitly when needed:

```julia
config = load_config("config.toml")
```

### Basic Usage

```julia
using Binance

# Create clients
rest_client = RESTClient()
stream_client = MarketDataStreamClient()
ws_client = WebSocketClient()

# Get market data
server_time = get_server_time(rest_client)
account = get_account_info(rest_client)

# Place order (use String or DecimalPrice for exact precision)
order = place_order(rest_client, "BTCUSDT", "BUY", "LIMIT";
                    quantity="0.001", price="60000.0", timeInForce="GTC")
```

**📖 More examples:** [examples/examples.jl](examples/examples.jl)

## Documentation

### Module Guides

| Module | Description | Documentation |
|--------|-------------|---------------|
| **OrderBookManager** | Local order book with < 1ms latency | [docs/OrderBookManager.md](docs/OrderBookManager.md) |
| **SBE Streams** | High-performance binary market data | [docs/SBE.md](docs/SBE.md) |

### Quick Reference

**Decimal Precision:**
```julia
# Use String or DecimalPrice for exact values (avoids floating-point errors)
quantity = "0.001"
price = DecimalPrice("60000.00")
```

**REST API:**
```julia
rest_client = RESTClient()
server_time = get_server_time(rest_client)
account = get_account_info(rest_client)
order = place_order(rest_client, "BTCUSDT", "BUY", "LIMIT";
                    quantity="0.001", price="60000.0", timeInForce="GTC")

# RESTClient pools HTTP connections internally; release them when done
close_idle_connections!(rest_client)  # drop idle pooled connections, stay usable
close(rest_client)        # subsequent calls raise ArgumentError
isopen(rest_client)       # false after close
```

REST `GET` requests make up to three attempts on transient transport failures
(including TLS timeouts and truncated HTTP/2 responses) or retryable server
errors. Each attempt signs a fresh timestamp and counts toward the rate limit.
Trading writes and authentication, validation, or rate-limit errors are not
automatically retried. Use `get_account_info(rest_client; max_attempts=1)` or
`Binance.RESTAPI.make_request(...; max_attempts=1)` to disable read retries for a call.

To synchronize through an already-connected WebSocket API client, defer REST
time synchronization at construction:

```julia
rest_client = RESTClient("config.toml"; sync_time=false)
synchronize_time!(rest_client;
    server_time_provider=() -> Binance.WebSocketAPI.time(ws_client).serverTime)
# synchronize_time!(rest_client) uses the REST time endpoint instead.
```

**WebSocket Market Streams:**
```julia
stream_client = MarketDataStreamClient()
subscribe_ticker(stream_client, "BTCUSDT", data -> println(data))
subscribe_kline(stream_client, "BTCUSDT", "1h", data -> println(data))
```

**WebSocket API (Interactive Trading):**
```julia
ws_client = WebSocketClient()
connect!(ws_client)
session_logon(ws_client)
place_order(ws_client, "BTCUSDT", "BUY", "LIMIT";
            quantity="0.001", price="60000.0")
```

**SBE Streams (High Performance):**
```julia
sbe_client = SBEStreamClient()
connect_sbe!(sbe_client)
sbe_subscribe_trade(sbe_client, "BTCUSDT", event -> println(event))
sbe_close_all(sbe_client)
```

### Convert fill notifications

`convert_accept_quote` submits a conversion. `PROCESS` and `ACCEPT_SUCCESS`
mean it is not yet confirmed; the quote is not a fill and is not a spot market
price. Check the order details using the returned `orderId` (a string).

```julia
using Binance
using Binance.Types: BUY, SELL

function report_convert_order(client, order_id, side)
    order = convert_wait_order_status(client; order_id, timeout=10.0, poll_interval=1.0)
    status = order.orderStatus
    if status == "SUCCESS"
        price = convert_fill_price(order, side)
        if isnothing(price)
            @warn "Convert completed; fill price unavailable" order_id status ntfy=true
        else
            price_unit = side == BUY ? "$(order.fromAsset)/$(order.toAsset)" :
                                       "$(order.toAsset)/$(order.fromAsset)"
            @info "Convert filled" order_id status price price_unit ntfy=true
        end
    elseif status == "FAIL"
        @warn "Convert failed" order_id status ntfy=true
    else
        @info "Convert pending" order_id status ntfy=true
    end
end
```

Use `BUY` for quote-to-base and `SELL` for base-to-quote. Both report the
price as quote currency per unit of base currency (e.g. USDT/BTC). A pending
result or a lookup error is not evidence of failure: recheck the same order,
do not submit the quote again. With the ntfy logger installed, the marked log
records are forwarded as notifications. The example above does not place trades.

## Examples

| File | Description |
|------|-------------|
| `examples/orderbook_basic.jl` | OrderBookManager basic usage |
| `examples/orderbook_advanced.jl` | Advanced OrderBookManager with analytics |
| `examples/sbe_stream_example.jl` | SBE binary streams usage |
| `examples/examples.jl` | General REST API, WebSocket streams examples |

The four files below drive a full trading strategy. They `include` the `strategy/`
directory, which is gitignored (personal trading strategies, not shipped with the
package), so a fresh clone will hit `SystemError: opening file .../strategy/...`.
They document the high-level entry points. Review the active calls before running
these scripts: they can place real orders.

| File | Description |
|------|-------------|
| `test.jl` | All four client types, plus grid strategies driven by ticker and by depth |
| `single_run_test.jl` | `run_single_orderbook_strategy` / `run_multi_orderbook_strategy`, with technical analysis and support/resistance injection |
| `test_orderbook_strategy.jl` | Assembling an `OrderBookManager` by hand: own monitoring loop, own cleanup |
| `test_convert.jl` | Convert (flash-swap) strategies — no 5 USDT minimum notional |

The first call in `test_convert.jl` sets `wyckoff_buy_watch = true`. When the best
ask reaches a buy level, it starts a Wyckoff watch using closed Binance 1h and 1m
candles. Each level triggers once per run. Notifications are on by default: when
`[ntfy]` is enabled in the config, the trigger, market phase, and suggested next
step are sent to ntfy. The watch never requests a buy quote or places a buy, even
after a Spring signal. Configured sells remain live.

## Architecture

```
Binance.jl/
├── src/
│   │
│   │  # Core Module
│   ├── Binance.jl              # Main module with exports
│   │
│   │  # Configuration & Authentication
│   ├── Config.jl               # Configuration management (TOML parsing)
│   ├── Signature.jl            # Authentication (Ed25519, RSA, HMAC)
│   │
│   │  # REST API
│   ├── RESTAPI.jl              # REST endpoints implementation
│   ├── Account.jl              # Account-related utilities
│   ├── RateLimiter.jl          # Rate limiting: per-endpoint weights + sliding window
│   │
│   │  # WebSocket Streams (JSON)
│   ├── MarketDataStreams.jl    # WebSocket market data streams
│   ├── WebSocketAPI.jl         # Interactive WebSocket API
│   ├── OrderBookManager.jl     # Local order book management
│   │
│   │  # SBE Streams (Binary)
│   ├── SBEMarketDataStreams.jl # SBE market data streams
│   ├── SBEDecoder.jl           # SBE binary message decoder
│   │
│   │  # Data Types & Utilities
│   ├── Types.jl                # Data models and structs
│   ├── Events.jl               # WebSocket event types
│   ├── Filters.jl              # Order validation filters
│   └── Errors.jl               # Custom error types
│
├── BinanceFIX/                  # FIX Protocol SDK (sub-package)
│   ├── Project.toml
│   ├── src/
│   │   ├── BinanceFIX.jl       # Main FIX module
│   │   ├── FIXAPI.jl           # FIX session and order entry
│   │   ├── FIXConstants.jl     # FIX field tags and constants
│   │   └── FIXSBEDecoder.jl    # FIX SBE binary decoder
│   ├── test/                   # FIX test suite
│   └── examples/               # FIX usage examples
│
├── docs/
│   ├── OrderBookManager.md     # OrderBookManager documentation
│   └── SBE.md                  # SBE streams documentation
│
├── examples/
│   ├── orderbook_basic.jl      # OrderBookManager basic usage
│   ├── orderbook_advanced.jl   # OrderBookManager advanced features
│   ├── sbe_stream_example.jl   # SBE streams usage example
│   └── examples.jl             # General usage examples
│
├── config_example.toml         # Configuration template
├── CHANGELOG.md                # Version history
└── README.md                   # This file
```

## Security Notes

- **Enable 2FA** on your Binance account
- **Use IP whitelisting** when possible
- **Never commit** `config.toml` or private keys to version control
- **Use testnet** for development and testing
- **Limit API permissions** to only what you need

## Contributing

Contributions are welcome! Please:

1. Fork the repository
2. Create a feature branch (`git checkout -b feature/your-feature`)
3. Add tests for new functionality
4. Update documentation as needed
5. Submit a pull request with clear description

## License

This project is released under the MIT License. See LICENSE file for details.

## Disclaimer

This software is for educational and informational purposes only. Use at your own risk. Always test with small amounts and understand the risks involved in cryptocurrency trading.

## Support

- **Issues**: [GitHub Issues](https://github.com/rzhli/Binance.jl/issues)
- **Documentation**: See [docs/](docs/) directory
