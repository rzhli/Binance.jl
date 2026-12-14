module Holding

using Dates
using Printf
using Roots: find_zero, Order1
using TOML
using ..Types: Trade
using ..RESTAPI: RESTClient
using ..Account: get_my_trades
using ..Convert: ConvertTradeFlow, convert_trade_flow

export HoldingTrade,
    AssetHolding,
    MWRRThresholds,
    MWRRCheckResult,
    buy!,
    sell!,
    transfer_in!,
    current_quantity,
    total_buy_cost,
    proceeds,
    total_fee,
    holding_cost_per_unit,
    current_value,
    profit,
    position_profit_rate,
    whole_holding_effective_days,
    cashflows,
    mwrr,
    check_mwrr,
    update_holding_from_trades!,
    update_holding_from_convert!,
    sync_holding!,
    format_holding_mwrr,
    load_mwrr_config

const MS_PER_DAY = 86_400_000.0
const _QTY_EPS = 1e-12

"""
单笔持仓交易记录（买入、卖出或转入）。

- `side`: `:buy` | `:sell` | `:transfer_in`
- `price`: 单位成交价（计价货币，如 USDT）
- `quantity`: 基础资产数量（如 BTC）
- `fee`: 折算为计价货币的手续费
- `timestamp`: 成交时间（UTC）
- `source`: `:manual` | `:spot` | `:convert`
- `record_id`: 用于去重的唯一标识（如 `"spot:12345"` 或 `"convert:67890"`）
"""
struct HoldingTrade
    side::Symbol
    price::Float64
    quantity::Float64
    fee::Float64
    timestamp::DateTime
    source::Symbol
    record_id::String
end

"""
单个交易对的持仓状态与交易流水（用于计算成本、盈亏与 MWRR）。
"""
mutable struct AssetHolding
    symbol::String
    base_asset::String
    quote_asset::String
    buys::Vector{HoldingTrade}
    sells::Vector{HoldingTrade}
    transfer_ins::Vector{HoldingTrade}
    _seen_ids::Set{String}
    _cached_qty::Union{Float64,Nothing}
    _cache_dirty::Bool
end

"""
    AssetHolding(symbol::AbstractString; base_asset="", quote_asset="")

创建单个交易对的持仓对象。若未显式指定 `base_asset` / `quote_asset`，
会按常见计价货币后缀（USDT, USDC, FDUSD, BUSD, TUSD, BTC, ETH, BNB）自动拆分。
"""
function AssetHolding(
    symbol::AbstractString;
    base_asset::AbstractString = "",
    quote_asset::AbstractString = "",
)
    sym = uppercase(String(symbol))
    b_asset = uppercase(String(base_asset))
    q_asset = uppercase(String(quote_asset))
    if isempty(b_asset) || isempty(q_asset)
        inferred_base, inferred_quote = _split_symbol(sym)
        isempty(b_asset) && (b_asset = inferred_base)
        isempty(q_asset) && (q_asset = inferred_quote)
    end
    return AssetHolding(
        sym,
        b_asset,
        q_asset,
        HoldingTrade[],
        HoldingTrade[],
        HoldingTrade[],
        Set{String}(),
        0.0,
        false,
    )
end

function _split_symbol(symbol::String)
    for quote_suffix in ("USDT", "USDC", "FDUSD", "BUSD", "TUSD", "BTC", "ETH", "BNB", "EUR", "TRY")
        if endswith(symbol, quote_suffix) && length(symbol) > length(quote_suffix)
            base = symbol[1:(end - length(quote_suffix))]
            return base, quote_suffix
        end
    end
    return symbol, ""
end

"""
MWRR 提醒阈值配置（默认口径参考 Monitor）。

- `th_day`: 日化 MWRR 阈值（默认 0.005 = 0.5%）
- `th_month`: 月化 MWRR 阈值（默认 0.10 = 10%）
- `th_year`: 年化 MWRR 阈值（默认 1.30 = 130%）
- `min_return`: 最小净收益率门槛（默认 0.03 = 3%），防止极短持有期靠年化虚高误报
- `day_min_days`: 触发日化提醒的最小有效持有天数（默认 1.0）
- `month_min_days`: 触发月化提醒的最小有效持有天数（默认 30）
- `year_min_days`: 触发年化提醒的最小有效持有天数（默认 365）
"""
struct MWRRThresholds
    th_day::Float64
    th_month::Float64
    th_year::Float64
    min_return::Float64
    day_min_days::Float64
    month_min_days::Int
    year_min_days::Int
end

function MWRRThresholds(;
    th_day::Real = 0.005,
    th_month::Real = 0.10,
    th_year::Real = 1.30,
    min_return::Real = 0.03,
    day_min_days::Real = 1.0,
    month_min_days::Int = 30,
    year_min_days::Int = 365,
)
    return MWRRThresholds(
        Float64(th_day),
        Float64(th_month),
        Float64(th_year),
        Float64(min_return),
        Float64(day_min_days),
        month_min_days,
        year_min_days,
    )
end

"""
`check_mwrr` 的检查结果。
"""
struct MWRRCheckResult
    symbol::String
    triggered::Bool
    hits::Vector{String}
    price::Float64
    quantity::Float64
    profit::Float64
    profit_rate::Float64
    effective_days::Float64
    r_day::Float64
    r_month::Float64
    r_year::Float64
    summary::String
end

# ==================== 持仓记录操作 ====================

function _record_trade!(
    h::AssetHolding,
    side::Symbol,
    price::Real,
    quantity::Real;
    fee::Real = 0.0,
    timestamp::DateTime = now(UTC),
    source::Symbol = :manual,
    record_id::AbstractString = "",
)::Bool
    p = Float64(price)
    q = Float64(quantity)
    f = Float64(fee)
    (isfinite(p) && p >= 0.0) || throw(ArgumentError("price must be finite and >= 0; got $price"))
    (isfinite(q) && q > 0.0) || throw(ArgumentError("quantity must be finite and > 0; got $quantity"))
    (isfinite(f) && f >= 0.0) || throw(ArgumentError("fee must be finite and >= 0; got $fee"))

    rid = String(record_id)
    if !isempty(rid)
        rid in h._seen_ids && return false
        push!(h._seen_ids, rid)
    end

    rec = HoldingTrade(side, p, q, f, timestamp, source, rid)
    if side === :buy
        push!(h.buys, rec)
    elseif side === :sell
        push!(h.sells, rec)
    elseif side === :transfer_in
        push!(h.transfer_ins, rec)
    else
        throw(ArgumentError("Unsupported side: $side"))
    end
    h._cache_dirty = true
    return true
end

"""记录一笔买入。返回 `true` 表示新增成功，`false` 表示 `record_id` 重复被跳过。"""
function buy!(
    h::AssetHolding,
    price::Real,
    quantity::Real;
    fee::Real = 0.0,
    timestamp::DateTime = now(UTC),
    source::Symbol = :manual,
    record_id::AbstractString = "",
)::Bool
    return _record_trade!(
        h, :buy, price, quantity;
        fee = fee, timestamp = timestamp, source = source, record_id = record_id,
    )
end

"""记录一笔卖出。返回 `true` 表示新增成功，`false` 表示 `record_id` 重复被跳过。"""
function sell!(
    h::AssetHolding,
    price::Real,
    quantity::Real;
    fee::Real = 0.0,
    timestamp::DateTime = now(UTC),
    source::Symbol = :manual,
    record_id::AbstractString = "",
)::Bool
    return _record_trade!(
        h, :sell, price, quantity;
        fee = fee, timestamp = timestamp, source = source, record_id = record_id,
    )
end

"""记录一笔转入持仓（按 `cost_per_unit` 计入成本）。"""
function transfer_in!(
    h::AssetHolding,
    cost_per_unit::Real,
    quantity::Real;
    timestamp::DateTime = now(UTC),
    source::Symbol = :manual,
    record_id::AbstractString = "",
)::Bool
    return _record_trade!(
        h, :transfer_in, cost_per_unit, quantity;
        fee = 0.0, timestamp = timestamp, source = source, record_id = record_id,
    )
end

# ==================== 基础统计与盈亏计算 ====================

"""当前持仓数量（带缓存）。"""
function current_quantity(h::AssetHolding)::Float64
    if h._cache_dirty || h._cached_qty === nothing
        total = 0.0
        @inbounds for b in h.buys
            total += b.quantity
        end
        @inbounds for t in h.transfer_ins
            total += t.quantity
        end
        @inbounds for s in h.sells
            total -= s.quantity
        end
        h._cached_qty = max(total, 0.0)
        h._cache_dirty = false
    end
    return h._cached_qty::Float64
end

"""总买入成本（不含手续费）。"""
function total_buy_cost(h::AssetHolding)::Float64
    total = 0.0
    @inbounds for b in h.buys
        total += b.price * b.quantity
    end
    @inbounds for t in h.transfer_ins
        total += t.price * t.quantity
    end
    return total
end

"""总卖出收入（未扣手续费）。"""
function proceeds(h::AssetHolding)::Float64
    total = 0.0
    @inbounds for s in h.sells
        total += s.price * s.quantity
    end
    return total
end

"""总手续费（买入 + 卖出，计价货币口径）。"""
function total_fee(h::AssetHolding)::Float64
    total = 0.0
    @inbounds for b in h.buys
        total += b.fee
    end
    @inbounds for s in h.sells
        total += s.fee
    end
    return total
end

"""当前持仓市值。"""
function current_value(h::AssetHolding, current_price::Real)::Float64
    return current_quantity(h) * Float64(current_price)
end

"""剩余持仓单位成本价。"""
function holding_cost_per_unit(h::AssetHolding)::Float64
    rem = current_quantity(h)
    rem <= _QTY_EPS && return 0.0
    net_cost = total_buy_cost(h) + total_fee(h) - proceeds(h)
    return net_cost / rem
end

"""总收益及累计收益率 `(profit, profit_rate)`。"""
function profit(h::AssetHolding, current_price::Union{Real,Nothing} = nothing)
    buy_cost = total_buy_cost(h)
    cash_in = proceeds(h)
    fees = total_fee(h)
    book_val = current_price === nothing ? 0.0 : current_value(h, current_price)

    p = cash_in + book_val - fees - buy_cost
    total_cost = buy_cost + fees
    p_rate = total_cost > 0.0 ? p / total_cost : NaN
    return p, p_rate
end

"""当前持仓盈亏率：`total_profit / 剩余持仓成本`。"""
function position_profit_rate(h::AssetHolding, total_profit::Real)::Float64
    rem_cost = holding_cost_per_unit(h) * current_quantity(h)
    rem_cost <= _QTY_EPS && return NaN
    return Float64(total_profit) / rem_cost
end

"""
整仓资金加权有效持有天数（按买入与转入金额加权）。
若无有效买入记录返回 `0.0`。
"""
function whole_holding_effective_days(
    h::AssetHolding;
    valuation_time::DateTime = now(UTC),
)::Float64
    weighted_days = 0.0
    total_weight = 0.0
    @inbounds for b in h.buys
        w = b.price * b.quantity + b.fee
        if w > 0.0
            days = max(0.0, Dates.value(Millisecond(valuation_time - b.timestamp)) / MS_PER_DAY)
            weighted_days += w * days
            total_weight += w
        end
    end
    @inbounds for t in h.transfer_ins
        w = t.price * t.quantity
        if w > 0.0
            days = max(0.0, Dates.value(Millisecond(valuation_time - t.timestamp)) / MS_PER_DAY)
            weighted_days += w * days
            total_weight += w
        end
    end
    return total_weight > 0.0 ? weighted_days / total_weight : 0.0
end

# ==================== 现金流与 MWRR 计算 ====================

"""
    cashflows(h::AssetHolding, current_price=nothing; valuation_time=now(UTC)) -> Vector{Tuple{Float64,DateTime}}

构造用于 MWRR (XIRR) 计算的现金流列表 `(amount, timestamp)`：
- 买入 / 转入为负现金流（流出）
- 卖出为正现金流（流入）
- 若提供 `current_price` 且当前持仓 > 0，则在 `valuation_time` 追加期末市值（正现金流）
"""
function cashflows(
    h::AssetHolding,
    current_price::Union{Real,Nothing} = nothing;
    valuation_time::DateTime = now(UTC),
)::Vector{Tuple{Float64,DateTime}}
    flows = Vector{Tuple{Float64,DateTime}}()
    sizehint!(flows, length(h.buys) + length(h.transfer_ins) + length(h.sells) + 1)

    @inbounds for b in h.buys
        push!(flows, (-(b.price * b.quantity + b.fee), b.timestamp))
    end
    @inbounds for t in h.transfer_ins
        if t.price > 0.0
            push!(flows, (-(t.price * t.quantity), t.timestamp))
        end
    end
    @inbounds for s in h.sells
        push!(flows, (s.price * s.quantity - s.fee, s.timestamp))
    end

    if current_price !== nothing
        rem = current_quantity(h)
        if rem > _QTY_EPS
            push!(flows, (rem * Float64(current_price), valuation_time))
        end
    end
    return flows
end

@inline function _npv_sum(
    r::Float64,
    amounts::Vector{Float64},
    taus::Vector{Float64},
)::Float64
    denom = 1.0 + r
    denom <= 0.0 && return NaN
    s = 0.0
    @inbounds for i in eachindex(amounts)
        s += amounts[i] / denom^taus[i]
    end
    return s
end

"""
使用 `Roots.find_zero` (`Order1`) 求解 NPV(r) = 0（与 Monitor 口径一致）。
"""
function _solve_irr(amounts::Vector{Float64}, taus::Vector{Float64})::Float64
    isempty(amounts) && return NaN

    has_pos = false
    has_neg = false
    max_tau = 0.0
    @inbounds for i in eachindex(amounts)
        c = amounts[i]
        c > 0.0 && (has_pos = true)
        c < 0.0 && (has_neg = true)
        taus[i] > max_tau && (max_tau = taus[i])
    end
    (has_pos && has_neg && max_tau > 0.0) || return NaN

    let a_ref = amounts, t_ref = taus
        f(r) = _npv_sum(r, a_ref, t_ref)
        try
            return Float64(find_zero(f, 0.0, Order1(); atol = 1e-6))
        catch
            return NaN
        end
    end
end

"""
    mwrr(h::AssetHolding, current_price=nothing, period::Symbol=:year; valuation_time=now(UTC)) -> Float64

计算资金加权收益率（MWRR / XIRR）。
- `period`: `:day`（1天）、`:month`（30天）、`:year`（365天）
- `current_price === nothing` 时按已实现现金流计算（已清仓场景）
- `current_price` 给定且仍有持仓时，在 `valuation_time` 追加期末市值
"""
function mwrr(
    h::AssetHolding,
    current_price::Union{Real,Nothing} = nothing,
    period::Symbol = :year;
    valuation_time::DateTime = now(UTC),
)::Float64
    n_period = if period === :day
        1.0
    elseif period === :month
        30.0
    elseif period === :year
        365.0
    else
        throw(ArgumentError("Unsupported period: $period (expected :day, :month, or :year)"))
    end

    flows = cashflows(h, current_price; valuation_time = valuation_time)
    isempty(flows) && return NaN

    t0 = flows[1][2]
    @inbounds for i in 2:length(flows)
        flows[i][2] < t0 && (t0 = flows[i][2])
    end

    n = length(flows)
    amounts = Vector{Float64}(undef, n)
    taus = Vector{Float64}(undef, n)
    @inbounds for i in 1:n
        c, dt = flows[i]
        amounts[i] = c
        days = Dates.value(Millisecond(dt - t0)) / MS_PER_DAY
        taus[i] = days / n_period
    end
    return _solve_irr(amounts, taus)
end

# ==================== MWRR 阈值检查 ====================

@inline function _fmt_pct(r::Float64)::String
    isnan(r) && return "NaN"
    (isinf(r) && r > 0) && return ">9999%"
    pct = r * 100.0
    pct > 9999.0 && return ">9999%"
    return @sprintf("%.2f%%", pct)
end

"""
    check_mwrr(h::AssetHolding, current_price::Real; thresholds=MWRRThresholds(), valuation_time=now(UTC)) -> MWRRCheckResult

参考 Monitor 的 `check_mwrr` 口径，检查当前价格下的日/月/年 MWRR 是否超过设定阈值。
同时受 `thresholds.min_return` 与各周期最小持有天数约束，防止刚建仓时年化虚高误报。
"""
function check_mwrr(
    h::AssetHolding,
    current_price::Real;
    thresholds::MWRRThresholds = MWRRThresholds(),
    valuation_time::DateTime = now(UTC),
)::MWRRCheckResult
    price = Float64(current_price)
    qty = current_quantity(h)
    if qty <= _QTY_EPS || !isfinite(price) || price <= 0.0
        return MWRRCheckResult(
            h.symbol, false, String[], price, qty, 0.0, NaN, 0.0, NaN, NaN, NaN,
            "$(h.symbol) 无有效持仓",
        )
    end

    r_day = mwrr(h, price, :day; valuation_time = valuation_time)
    r_month = mwrr(h, price, :month; valuation_time = valuation_time)
    r_year = mwrr(h, price, :year; valuation_time = valuation_time)

    eff_days = whole_holding_effective_days(h; valuation_time = valuation_time)
    p, cum_rate = profit(h, price)
    pos_rate = position_profit_rate(h, p)
    eff_return = if isnan(pos_rate)
        cum_rate
    elseif isnan(cum_rate)
        pos_rate
    else
        max(cum_rate, pos_rate)
    end
    min_ok = isfinite(eff_return) && eff_return >= thresholds.min_return - 1e-12

    hits = String[]
    if min_ok
        if eff_days >= thresholds.day_min_days - 1e-9 && !isnan(r_day) && r_day > thresholds.th_day
            push!(hits, "日MWRR $(_fmt_pct(r_day)) > $(_fmt_pct(thresholds.th_day))")
        end
        if eff_days >= Float64(thresholds.month_min_days) - 1e-9 && !isnan(r_month) && r_month > thresholds.th_month
            push!(hits, "月MWRR $(_fmt_pct(r_month)) > $(_fmt_pct(thresholds.th_month))")
        end
        if eff_days >= Float64(thresholds.year_min_days) - 1e-9 && !isnan(r_year) && r_year > thresholds.th_year
            push!(hits, "年MWRR $(_fmt_pct(r_year)) > $(_fmt_pct(thresholds.th_year))")
        end
    end

    triggered = !isempty(hits)
    summary = if triggered
        string(
            h.symbol, " 现价 ", round(price; sigdigits = 8),
            " | 命中: ", join(hits, ", "),
            " | 浮盈率 ", _fmt_pct(eff_return),
            " | 持有 ", @sprintf("%.1f", eff_days), "天",
        )
    else
        string(
            h.symbol, " 现价 ", round(price; sigdigits = 8),
            " | 日 ", _fmt_pct(r_day),
            " / 月 ", _fmt_pct(r_month),
            " / 年 ", _fmt_pct(r_year),
            " | 浮盈率 ", _fmt_pct(eff_return),
            " | 持有 ", @sprintf("%.1f", eff_days), "天",
        )
    end

    return MWRRCheckResult(
        h.symbol,
        triggered,
        hits,
        price,
        qty,
        p,
        eff_return,
        eff_days,
        r_day,
        r_month,
        r_year,
        summary,
    )
end

"""格式化持仓 MWRR 概览字符串（用于控制台状态输出）。"""
function format_holding_mwrr(
    h::AssetHolding,
    current_price::Real;
    valuation_time::DateTime = now(UTC),
)::String
    res = check_mwrr(h, current_price; valuation_time = valuation_time)
    return res.summary
end

# ==================== 从已有 Binance API 同步持仓 ====================

@inline _to_datetime(t::DateTime)::DateTime = t
@inline _to_datetime(t::Integer)::DateTime = unix2datetime(t / 1000.0)

"""
    update_holding_from_trades!(h::AssetHolding, trades::AbstractVector) -> Int

将现货成交记录（`get_my_trades` 返回的 `Account.Trade` 或 `Types.Trade`）合并进持仓对象（按 `trade.id` 自动去重）。
返回新增记录数。
"""
function update_holding_from_trades!(h::AssetHolding, trades::AbstractVector)::Int
    added = 0
    for tr in trades
        uppercase(tr.symbol) == h.symbol || continue
        price = tryparse(Float64, tr.price)
        qty = tryparse(Float64, tr.qty)
        (price === nothing || qty === nothing || qty <= 0.0) && continue

        raw_comm = something(tryparse(Float64, tr.commission), 0.0)
        comm_asset = uppercase(tr.commissionAsset)
        # 仅当手续费以计价货币或基础货币计收时折算为计价货币；其他资产（如 BNB 抵扣）暂按 0 计
        fee_quote = if comm_asset == h.quote_asset
            raw_comm
        elseif comm_asset == h.base_asset
            raw_comm * price
        else
            0.0
        end

        rid = "spot:$(tr.id)"
        ts = _to_datetime(tr.time)
        ok = if tr.isBuyer
            buy!(h, price, qty; fee = fee_quote, timestamp = ts, source = :spot, record_id = rid)
        else
            sell!(h, price, qty; fee = fee_quote, timestamp = ts, source = :spot, record_id = rid)
        end
        ok && (added += 1)
    end
    return added
end

"""
    update_holding_from_convert!(h::AssetHolding, flows::AbstractVector{ConvertTradeFlow}) -> Int

将闪兑历史记录（`convert_trade_flow` 返回）合并进持仓对象（按 `orderId` 自动去重）。
仅处理 `orderStatus == "SUCCESS"` 且与 `h.base_asset` / `h.quote_asset` 匹配的记录。
返回新增记录数。
"""
function update_holding_from_convert!(
    h::AssetHolding,
    flows::AbstractVector{ConvertTradeFlow},
)::Int
    added = 0
    for fl in flows
        uppercase(fl.orderStatus) == "SUCCESS" || continue
        from_a = uppercase(fl.fromAsset)
        to_a = uppercase(fl.toAsset)
        from_amt = tryparse(Float64, fl.fromAmount)
        to_amt = tryparse(Float64, fl.toAmount)
        (from_amt === nothing || to_amt === nothing || from_amt <= 0.0 || to_amt <= 0.0) && continue

        rid = "convert:$(fl.orderId)"
        if from_a == h.quote_asset && to_a == h.base_asset
            # 用 quote_asset 买入 base_asset
            price = from_amt / to_amt
            ok = buy!(h, price, to_amt; fee = 0.0, timestamp = fl.createTime, source = :convert, record_id = rid)
            ok && (added += 1)
        elseif from_a == h.base_asset && to_a == h.quote_asset
            # 卖出 base_asset 换回 quote_asset
            price = to_amt / from_amt
            ok = sell!(h, price, from_amt; fee = 0.0, timestamp = fl.createTime, source = :convert, record_id = rid)
            ok && (added += 1)
        end
    end
    return added
end

"""
    sync_holding!(h::AssetHolding, client::RESTClient; lookback_days=365, include_spot=true, include_convert=true, end_time=now(UTC))

使用已有 Binance REST API（`get_my_trades` 与 `convert_trade_flow`）同步更新持仓记录。
`convert_trade_flow` 单次最多查询 30 天，本函数自动按 30 天窗口分段拉取。
返回 `(spot_added, convert_added)`。
"""
function sync_holding!(
    h::AssetHolding,
    client::RESTClient;
    lookback_days::Int = 365,
    include_spot::Bool = true,
    include_convert::Bool = true,
    end_time::DateTime = now(UTC),
)
    lookback_days > 0 || throw(ArgumentError("lookback_days must be > 0"))
    start_time = end_time - Day(lookback_days)
    spot_added = 0
    convert_added = 0

    if include_spot
        try
            trades = get_my_trades(client, h.symbol; limit = 1000)
            spot_added = update_holding_from_trades!(h, trades)
        catch e
            e isa InterruptException && rethrow()
            @warn "同步现货成交记录失败" symbol = h.symbol exception = e
        end
    end

    if include_convert
        # Binance Convert trade flow API 单次窗口上限为 30 天
        win_start = start_time
        while win_start < end_time
            win_end = min(win_start + Day(29), end_time)
            try
                start_ms = round(Int64, datetime2unix(win_start) * 1000)
                end_ms = round(Int64, datetime2unix(win_end) * 1000)
                resp = convert_trade_flow(client, start_ms, end_ms; limit = 1000)
                convert_added += update_holding_from_convert!(h, resp.list)
            catch e
                e isa InterruptException && rethrow()
                @warn "同步闪兑历史失败" symbol = h.symbol win_start win_end exception = e
            end
            win_start = win_end + Millisecond(1)
        end
    end

    return (spot_added = spot_added, convert_added = convert_added)
end

"""
    load_mwrr_config(path::AbstractString="config.toml")

读取 `config.toml` 中的 `[mwrr]` 配置段；文件或配置段缺失时返回默认值（`enabled = true`）。
返回 `(enabled, thresholds, lookback_days, alert_cooldown)`。
"""
function load_mwrr_config(path::AbstractString = "config.toml")
    default_th = MWRRThresholds()
    defaults = (
        enabled = true,
        thresholds = default_th,
        lookback_days = 365,
        alert_cooldown = 300.0,
    )
    isfile(path) || return defaults
    data = try
        TOML.parsefile(path)
    catch
        return defaults
    end
    sec = get(data, "mwrr", nothing)
    sec isa AbstractDict || return defaults

    th = MWRRThresholds(
        th_day = Float64(get(sec, "th_day", default_th.th_day)),
        th_month = Float64(get(sec, "th_month", default_th.th_month)),
        th_year = Float64(get(sec, "th_year", default_th.th_year)),
        min_return = Float64(get(sec, "min_return", default_th.min_return)),
        day_min_days = Float64(get(sec, "day_min_days", default_th.day_min_days)),
        month_min_days = Int(get(sec, "month_min_days", default_th.month_min_days)),
        year_min_days = Int(get(sec, "year_min_days", default_th.year_min_days)),
    )
    return (
        enabled = Bool(get(sec, "enabled", defaults.enabled)),
        thresholds = th,
        lookback_days = Int(get(sec, "lookback_days", defaults.lookback_days)),
        alert_cooldown = Float64(get(sec, "alert_cooldown", defaults.alert_cooldown)),
    )
end

end # module Holding
