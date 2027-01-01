module Holding

using Dates
using Printf
using Roots: find_zero, Order1, Brent
using TOML
using ..Types: Trade
using ..RESTAPI: RESTClient
using ..Account: get_my_trades
using ..Convert: ConvertTradeFlow, convert_trade_flow

export HoldingTrade,
    AssetHolding,
    OpenLot,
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
    open_lots,
    whole_holding_effective_days,
    cashflows,
    mwrr,
    lot_mwrr,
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
- `lot_order`: 分批累计子仓排序口径（`:price` 按成本从低到高，`:date` 按时间从新到旧，默认 `:price`）
"""
struct MWRRThresholds
    th_day::Float64
    th_month::Float64
    th_year::Float64
    min_return::Float64
    day_min_days::Float64
    month_min_days::Int
    year_min_days::Int
    lot_order::Symbol
end

function MWRRThresholds(;
    th_day::Real = 0.005,
    th_month::Real = 0.10,
    th_year::Real = 1.30,
    min_return::Real = 0.03,
    day_min_days::Real = 1.0,
    month_min_days::Int = 30,
    year_min_days::Int = 365,
    lot_order::Symbol = :price,
)
    lot_order in (:price, :date) ||
        throw(ArgumentError("lot_order 仅支持 :price 或 :date，收到: $lot_order"))
    return MWRRThresholds(
        Float64(th_day),
        Float64(th_month),
        Float64(th_year),
        Float64(min_return),
        Float64(day_min_days),
        month_min_days,
        year_min_days,
        lot_order,
    )
end

"""
`check_mwrr` 的检查结果（包含整仓汇总 MWRR 与 LIFO 分批/累计子仓 MWRR）。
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
    lot_triggered::Bool
    lot_lines::Vector{String}
    lot_result::Any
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

# ==================== 分批（LIFO）未平仓批次 ====================

"""
当前仍未平仓的单笔建仓批次（经 LIFO 卖出核销，口径参考 Monitor）。
"""
struct OpenLot
    timestamp::DateTime
    price::Float64        # 单位买入价（不含买费）
    quantity::Float64     # 当前剩余数量
    cost::Float64         # 对应剩余数量的总买入成本（含分摊买费）
    buy_fee::Float64      # 分摊到当前剩余数量的买入手续费
    source::Symbol        # :manual / :spot / :convert
end

mutable struct _MutableOpenLot
    timestamp::DateTime
    price::Float64
    quantity::Float64
    cost::Float64
    buy_fee::Float64
    source::Symbol
end

"""
    open_lots(h::AssetHolding; valuation_time=now(UTC)) -> Vector{OpenLot}

按时间顺序回放 `h` 的交易，使用 **LIFO（后进先出）** 核销卖出，
还原截至 `valuation_time` 仍在手的未平仓建仓批次（栈底在前、最新在后）。

同时间戳事件顺序：
1. 建仓（买入 / 转入）——按录入顺序压入 LIFO 栈
2. 减仓（卖出）——从栈顶按 LIFO 核销；部分核销时等比缩放成本与买费
"""
function open_lots(
    h::AssetHolding;
    valuation_time::DateTime = now(UTC),
)::Vector{OpenLot}
    events = Tuple{DateTime,Int,Int,Symbol,Int}[]
    seq = 0

    for i in eachindex(h.buys)
        ev = h.buys[i]
        ev.timestamp <= valuation_time || continue
        seq += 1
        push!(events, (ev.timestamp, 1, seq, :buy, i))
    end
    for i in eachindex(h.transfer_ins)
        ev = h.transfer_ins[i]
        ev.timestamp <= valuation_time || continue
        seq += 1
        push!(events, (ev.timestamp, 1, seq, :transfer_in, i))
    end
    for i in eachindex(h.sells)
        ev = h.sells[i]
        ev.timestamp <= valuation_time || continue
        seq += 1
        push!(events, (ev.timestamp, 2, seq, :sell, i))
    end

    sort!(events, by = x -> (x[1], x[2], x[3]))

    stack = _MutableOpenLot[]
    for (_, _, _, kind, idx) in events
        if kind === :buy
            b = h.buys[idx]
            b.quantity > _QTY_EPS || continue
            push!(
                stack,
                _MutableOpenLot(
                    b.timestamp,
                    b.price,
                    b.quantity,
                    b.price * b.quantity + b.fee,
                    b.fee,
                    b.source,
                ),
            )
        elseif kind === :transfer_in
            t = h.transfer_ins[idx]
            t.quantity > _QTY_EPS || continue
            push!(
                stack,
                _MutableOpenLot(
                    t.timestamp,
                    t.price,
                    t.quantity,
                    t.price * t.quantity,
                    0.0,
                    t.source,
                ),
            )
        elseif kind === :sell
            rem = h.sells[idx].quantity
            while rem > _QTY_EPS && !isempty(stack)
                top = stack[end]
                if rem >= top.quantity - _QTY_EPS
                    rem -= top.quantity
                    pop!(stack)
                else
                    remain_qty = top.quantity - rem
                    remain_ratio = remain_qty / top.quantity
                    top.quantity = remain_qty
                    top.cost *= remain_ratio
                    top.buy_fee *= remain_ratio
                    rem = 0.0
                end
            end
        end
    end

    out = Vector{OpenLot}(undef, length(stack))
    @inbounds for i in eachindex(stack)
        l = stack[i]
        out[i] = OpenLot(l.timestamp, l.price, l.quantity, l.cost, l.buy_fee, l.source)
    end
    return out
end

"""
计算当前未平仓仓位的资金加权平均持有天数（基于 LIFO `open_lots`，口径参考 Monitor）。
若无正成本未平仓批次，回退到按数量加权或最早买入日至 `valuation_time` 的天数；仍无记录返回 `0.0`。
"""
function whole_holding_effective_days(
    h::AssetHolding;
    valuation_time::DateTime = now(UTC),
)::Float64
    lots = open_lots(h; valuation_time = valuation_time)
    weighted_num = 0.0
    weighted_den = 0.0
    @inbounds for lot in lots
        days = max(0.0, Dates.value(Millisecond(valuation_time - lot.timestamp)) / MS_PER_DAY)
        if lot.cost > 0.0
            weighted_num += lot.cost * days
            weighted_den += lot.cost
        end
    end
    if weighted_den > 0.0
        return weighted_num / weighted_den
    end
    if !isempty(lots)
        tot_qty = sum(l.quantity for l in lots; init = 0.0)
        if tot_qty > 0.0
            return sum(
                l.quantity * max(0.0, Dates.value(Millisecond(valuation_time - l.timestamp)) / MS_PER_DAY)
                for l in lots
            ) / tot_qty
        end
    end
    if !isempty(h.buys)
        earliest = minimum(b.timestamp for b in h.buys)
        return max(0.0, Dates.value(Millisecond(valuation_time - earliest)) / MS_PER_DAY)
    end
    return 0.0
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

@inline function _relative_npv_days(rate::Float64, agg::Vector{Tuple{Float64,Float64}})::Float64
    isfinite(rate) && rate > -1.0 || return NaN
    log_factor = log1p(rate)
    reference_day = rate < 0.0 ? last(agg)[2] : first(agg)[2]
    balance = 0.0
    magnitude = 0.0
    for (amount, day) in agg
        value = amount * exp((reference_day - day) * log_factor)
        balance += value
        magnitude += abs(value)
    end
    return balance / magnitude
end

"""
参考 Monitor 的 `_solve_daily_xirr`：按精确天数求解日复利 XIRR（单笔二元流走解析解，多笔走区间套 `Brent` + `Order1` 兜底）。
负利率时将现金流折算到期末，非负利率时折算到期初，避免长期折现溢出。
净值除以折算后现金流的绝对值之和，使求根容差不受金额单位影响。
"""
function _solve_daily_xirr(
    flows::Vector{Tuple{Float64,DateTime}};
    valuation_time::Union{DateTime,Nothing} = nothing,
)::Float64
    isempty(flows) && return NaN

    by_ts = Dict{DateTime,Float64}()
    for (c, dt) in flows
        (valuation_time !== nothing && dt > valuation_time) && continue
        isfinite(c) || return NaN
        by_ts[dt] = get(by_ts, dt, 0.0) + c
    end
    isempty(by_ts) && return NaN

    timestamps = sort!(collect(keys(by_ts)))
    t0 = first(timestamps)
    agg = Tuple{Float64,Float64}[]
    sizehint!(agg, length(timestamps))
    total_outflow = 0.0
    total_inflow = 0.0
    max_days = 0.0

    for dt in timestamps
        c = by_ts[dt]
        abs(c) <= 1e-12 && continue
        d = Dates.value(Millisecond(dt - t0)) / MS_PER_DAY
        push!(agg, (c, d))
        if c < 0.0
            total_outflow += -c
        else
            total_inflow += c
        end
        d > max_days && (max_days = d)
    end

    (length(agg) >= 2 && max_days > 1e-6 && total_outflow > 0.0 && total_inflow > 0.0) ||
        return NaN

    if length(agg) == 2 && agg[1][1] < 0.0 && agg[2][1] > 0.0
        span = agg[2][2] - agg[1][2]
        span > 1e-6 || return NaN
        return (agg[2][1] / (-agg[1][1]))^(1.0 / span) - 1.0
    end

    weighted_span = 0.0
    for (c, d) in agg
        if c < 0.0
            weighted_span += (-c) * (max_days - d)
        end
    end
    avg_days = max(weighted_span / total_outflow, 1e-3)
    r0 = clamp((total_inflow / total_outflow)^(1.0 / avg_days) - 1.0, -0.95, 5.0)

    residual(rate) = _relative_npv_days(rate, agg)
    residual_tol = 1e-13
    f0 = residual(r0)
    isfinite(f0) || return NaN
    abs(f0) <= residual_tol && return r0

    lo = r0
    hi = r0
    bracketed = false
    if f0 > 0.0
        step = max(0.01, abs(r0) + 0.01)
        for _ in 1:40
            cand = hi + step
            fc = residual(cand)
            if isfinite(fc) && fc <= 0.0
                hi = cand
                bracketed = true
                break
            end
            lo = cand
            step *= 2.0
            cand > 1.0e5 && break
        end
    else
        for _ in 1:60
            cand = -1.0 + (1.0 + hi) * 0.5
            cand <= -1.0 + 1e-12 && break
            fc = residual(cand)
            if isfinite(fc) && fc >= 0.0
                lo = cand
                bracketed = true
                break
            end
            hi = cand
        end
    end

    r = if bracketed
        try
            Float64(find_zero(residual, (lo, hi), Brent(); atol = residual_tol))
        catch
            NaN
        end
    else
        try
            Float64(find_zero(residual, r0, Order1(); atol = residual_tol))
        catch
            NaN
        end
    end
    return (isfinite(r) && r > -1.0) ? r : NaN
end

@inline function _compound_from_daily(r_day::Float64, period_days::Int)::Float64
    (isfinite(r_day) && r_day > -1.0) || return NaN
    base = 1.0 + r_day
    log_val = period_days * log(base)
    log_val > 700.0 && return Inf
    return exp(log_val) - 1.0
end

"""
    mwrr(h::AssetHolding, current_price=nothing, period::Symbol=:year; valuation_time=now(UTC)) -> Float64

计算整仓汇总资金加权收益率（MWRR / XIRR）。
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
    period_days = if period === :day
        1
    elseif period === :month
        30
    elseif period === :year
        365
    else
        throw(ArgumentError("Unsupported period: $period (expected :day, :month, or :year)"))
    end

    flows = cashflows(h, current_price; valuation_time = valuation_time)
    isempty(flows) && return NaN

    r_day = _solve_daily_xirr(
        flows;
        valuation_time = current_price === nothing ? nothing : valuation_time,
    )
    period_days == 1 && return r_day
    return _compound_from_daily(r_day, period_days)
end

# ==================== 分批与累计子仓 MWRR ====================

function _eval_mwrr_hits(
    r_day::Float64,
    r_month::Float64,
    r_year::Float64,
    net_return::Float64,
    effective_days::Real;
    th_day::Union{Nothing,Real} = nothing,
    th_month::Union{Nothing,Real} = nothing,
    th_year::Union{Nothing,Real} = nothing,
    min_return::Real = 0.03,
    day_min_days::Real = 1.0,
    month_min_days::Int = 30,
    year_min_days::Int = 365,
)
    days = Float64(effective_days)
    eligible = Symbol[]
    days >= Float64(day_min_days) - 1e-9 && push!(eligible, :day)
    days >= Float64(month_min_days) - 1e-9 && push!(eligible, :month)
    days >= Float64(year_min_days) - 1e-9 && push!(eligible, :year)

    hits = Symbol[]
    min_ret = Float64(min_return)
    if isfinite(net_return) && net_return >= min_ret - 1e-12
        for p in eligible
            if p === :day && th_day !== nothing && !isnan(r_day) && r_day > Float64(th_day)
                push!(hits, :day)
            elseif p === :month && th_month !== nothing && !isnan(r_month) && r_month > Float64(th_month)
                push!(hits, :month)
            elseif p === :year && th_year !== nothing && !isnan(r_year) && r_year > Float64(th_year)
                push!(hits, :year)
            end
        end
    end

    return (eligible_periods = eligible, hit_periods = hits, triggered = !isempty(hits))
end

"""
    lot_mwrr(h::AssetHolding, current_price;
             valuation_time=now(UTC), order=:price, thresholds=MWRRThresholds(),
             th_day=thresholds.th_day, th_month=thresholds.th_month, th_year=thresholds.th_year,
             min_return=thresholds.min_return, day_min_days=thresholds.day_min_days,
             month_min_days=thresholds.month_min_days, year_min_days=thresholds.year_min_days,
             sell_fee_rate=0.0)

参考 Monitor 的 `lot_mwrr` 口径，基于 LIFO 未平仓批次计算：
1. 每笔未平仓批次各自的净收益与日/月/年 MWRR；
2. 按 `order`（`:price` 按含买费单位成本从低到高，`:date` 按买入时间从新到旧）逐级累计合并子仓的综合 MWRR。

短持有期护栏：
- 累计净收益率低于 `min_return` 不触发；
- 持有天数不足 `day_min_days` / `month_min_days` / `year_min_days` 不与对应周期档位比较。
"""
function lot_mwrr(
    h::AssetHolding,
    current_price::Real;
    valuation_time::DateTime = now(UTC),
    thresholds::MWRRThresholds = MWRRThresholds(),
    order::Symbol = thresholds.lot_order,
    th_day::Union{Nothing,Real} = thresholds.th_day,
    th_month::Union{Nothing,Real} = thresholds.th_month,
    th_year::Union{Nothing,Real} = thresholds.th_year,
    min_return::Real = thresholds.min_return,
    day_min_days::Real = thresholds.day_min_days,
    month_min_days::Int = thresholds.month_min_days,
    year_min_days::Int = thresholds.year_min_days,
    sell_fee_rate::Real = 0.0,
)
    order in (:price, :date) ||
        throw(ArgumentError("order 仅支持 :price 或 :date，收到: $order"))
    month_min_days >= 1 || throw(ArgumentError("month_min_days 必须 >= 1"))
    year_min_days >= month_min_days ||
        throw(ArgumentError("year_min_days 必须 >= month_min_days"))
    fee_rate = Float64(sell_fee_rate)
    (isfinite(fee_rate) && fee_rate >= 0.0 && fee_rate < 1.0) ||
        throw(ArgumentError("sell_fee_rate 必须满足 0 <= rate < 1，收到: $sell_fee_rate"))

    px = Float64(current_price)
    (isfinite(px) && px > 0.0) ||
        throw(ArgumentError("current_price 必须为正数，得到 $current_price"))

    raw_lots = open_lots(h; valuation_time = valuation_time)

    LotEval = @NamedTuple{
        timestamp::DateTime,
        price::Float64,
        unit_cost::Float64,
        quantity::Float64,
        cost::Float64,
        buy_fee::Float64,
        holding_days::Float64,
        sell_fee::Float64,
        net_proceeds::Float64,
        net_profit::Float64,
        net_return::Float64,
        r_day::Float64,
        r_month::Float64,
        r_year::Float64,
        eligible_periods::Vector{Symbol},
        hit_periods::Vector{Symbol},
        triggered::Bool,
        source::Symbol,
    }

    evaluated = Tuple{LotEval,OpenLot}[]
    sizehint!(evaluated, length(raw_lots))

    for lot in raw_lots
        days = max(0.0, Dates.value(Millisecond(valuation_time - lot.timestamp)) / MS_PER_DAY)
        unit_cost = lot.quantity > _QTY_EPS ? lot.cost / lot.quantity : NaN
        gross = px * lot.quantity
        sell_fee = gross * fee_rate
        net_proceeds = gross - sell_fee
        net_profit = net_proceeds - lot.cost
        net_return = lot.cost > 0.0 ? net_profit / lot.cost : NaN

        r_day = NaN
        r_month = NaN
        r_year = NaN
        if days > 1e-6 && lot.cost > 0.0 && net_proceeds > 0.0
            flows = Tuple{Float64,DateTime}[
                (-lot.cost, lot.timestamp),
                (net_proceeds, valuation_time),
            ]
            r_day = _solve_daily_xirr(flows; valuation_time = valuation_time)
            r_month = _compound_from_daily(r_day, 30)
            r_year = _compound_from_daily(r_day, 365)
        end

        eval_state = if lot.cost > 0.0
            _eval_mwrr_hits(
                r_day,
                r_month,
                r_year,
                net_return,
                days;
                th_day = th_day,
                th_month = th_month,
                th_year = th_year,
                min_return = min_return,
                day_min_days = day_min_days,
                month_min_days = month_min_days,
                year_min_days = year_min_days,
            )
        else
            (eligible_periods = Symbol[], hit_periods = Symbol[], triggered = false)
        end

        entry = (
            timestamp = lot.timestamp,
            price = lot.price,
            unit_cost = unit_cost,
            quantity = lot.quantity,
            cost = lot.cost,
            buy_fee = lot.buy_fee,
            holding_days = days,
            sell_fee = sell_fee,
            net_proceeds = net_proceeds,
            net_profit = net_profit,
            net_return = net_return,
            r_day = r_day,
            r_month = r_month,
            r_year = r_year,
            eligible_periods = eval_state.eligible_periods,
            hit_periods = eval_state.hit_periods,
            triggered = eval_state.triggered,
            source = lot.source,
        )
        push!(evaluated, (entry, lot))
    end

    if order === :price
        sort!(
            evaluated,
            by = x -> (
                isnan(x[1].unit_cost) ? Inf : x[1].unit_cost,
                -Dates.value(x[1].timestamp),
            ),
        )
    else
        sort!(
            evaluated,
            by = x -> (
                -Dates.value(x[1].timestamp),
                isnan(x[1].unit_cost) ? Inf : x[1].unit_cost,
            ),
        )
    end

    lots_sorted = LotEval[x[1] for x in evaluated]
    valid_pairs = filter(x -> x[1].cost > 0.0 && x[1].holding_days > 1e-6, evaluated)

    TrancheEval = @NamedTuple{
        lot_count::Int,
        quantity::Float64,
        avg_price::Float64,
        avg_cost::Float64,
        cost::Float64,
        weighted_days::Float64,
        earliest_time::DateTime,
        latest_time::DateTime,
        sell_fee::Float64,
        net_proceeds::Float64,
        net_profit::Float64,
        net_return::Float64,
        r_day::Float64,
        r_month::Float64,
        r_year::Float64,
        eligible_periods::Vector{Symbol},
        hit_periods::Vector{Symbol},
        triggered::Bool,
        lots::Vector{LotEval},
    }

    tranches = TrancheEval[]
    sizehint!(tranches, length(valid_pairs))

    cum_qty = 0.0
    cum_price_num = 0.0
    cum_cost = 0.0
    cum_days_num = 0.0
    cum_flows = Tuple{Float64,DateTime}[]
    cum_lots = LotEval[]
    earliest_ts = valuation_time
    latest_ts = DateTime(1)

    for k in eachindex(valid_pairs)
        le, raw = valid_pairs[k]
        cum_qty += le.quantity
        cum_price_num += le.price * le.quantity
        cum_cost += le.cost
        cum_days_num += le.cost * le.holding_days
        push!(cum_lots, le)
        push!(cum_flows, (-raw.cost, raw.timestamp))
        if k == 1
            earliest_ts = le.timestamp
            latest_ts = le.timestamp
        else
            le.timestamp < earliest_ts && (earliest_ts = le.timestamp)
            le.timestamp > latest_ts && (latest_ts = le.timestamp)
        end

        gross = px * cum_qty
        sell_fee = gross * fee_rate
        net_proceeds = gross - sell_fee
        net_profit = net_proceeds - cum_cost
        net_return = cum_cost > 0.0 ? net_profit / cum_cost : NaN
        weighted_days = cum_cost > 0.0 ? cum_days_num / cum_cost : 0.0

        r_day = NaN
        r_month = NaN
        r_year = NaN
        if net_proceeds > 0.0
            flows_k = copy(cum_flows)
            push!(flows_k, (net_proceeds, valuation_time))
            r_day = _solve_daily_xirr(flows_k; valuation_time = valuation_time)
            r_month = _compound_from_daily(r_day, 30)
            r_year = _compound_from_daily(r_day, 365)
        end

        eval_state = _eval_mwrr_hits(
            r_day,
            r_month,
            r_year,
            net_return,
            weighted_days;
            th_day = th_day,
            th_month = th_month,
            th_year = th_year,
            min_return = min_return,
            day_min_days = day_min_days,
            month_min_days = month_min_days,
            year_min_days = year_min_days,
        )

        push!(
            tranches,
            (
                lot_count = k,
                quantity = cum_qty,
                avg_price = cum_price_num / cum_qty,
                avg_cost = cum_cost / cum_qty,
                cost = cum_cost,
                weighted_days = weighted_days,
                earliest_time = earliest_ts,
                latest_time = latest_ts,
                sell_fee = sell_fee,
                net_proceeds = net_proceeds,
                net_profit = net_profit,
                net_return = net_return,
                r_day = r_day,
                r_month = r_month,
                r_year = r_year,
                eligible_periods = eval_state.eligible_periods,
                hit_periods = eval_state.hit_periods,
                triggered = eval_state.triggered,
                lots = copy(cum_lots),
            ),
        )
    end

    triggered_lots = filter(l -> l.triggered, lots_sorted)
    profitable_lots = filter(l -> isfinite(l.net_profit) && l.net_profit > 0.0, lots_sorted)

    best_triggered_tranche = nothing
    for t in tranches
        if t.triggered
            best_triggered_tranche = t
        end
    end

    best_profitable_tranche = nothing
    for t in tranches
        if isfinite(t.net_profit) && t.net_profit > 0.0
            best_profitable_tranche = t
        end
    end

    return (
        lots = lots_sorted,
        tranches = tranches,
        triggered_lots = triggered_lots,
        best_triggered_tranche = best_triggered_tranche,
        profitable_lots = profitable_lots,
        best_profitable_tranche = best_profitable_tranche,
        order = order,
    )
end

# ==================== MWRR 阈值检查与格式化 ====================

@inline function _fmt_pct(r::Float64)::String
    isnan(r) && return "NaN"
    (isinf(r) && r > 0) && return ">9999%"
    pct = r * 100.0
    pct > 9999.0 && return ">9999%"
    return @sprintf("%.2f%%", pct)
end

@inline function _fmt_signed_pct(r::Float64)::String
    isfinite(r) || return "NaN"
    pct = r * 100.0
    return @sprintf("%+.2f%%", pct)
end

@inline function _fmt_qty(q::Float64)::String
    q == 0.0 && return "0"
    abs(q) >= 1.0 && return string(round(q; digits = 4))
    return string(round(q; sigdigits = 4))
end

@inline function _fmt_lot_date(dt::DateTime, ref_time::DateTime)::String
    return year(dt) == year(ref_time) ? Dates.format(dt, "mm-dd") : Dates.format(dt, "yyyy-mm-dd")
end

@inline function _lot_order_label(order::Symbol)::String
    return order === :date ? "按时间从新到旧" : "按成本从低到高"
end

function _fmt_period_rates(
    periods::AbstractVector{Symbol},
    r_day::Float64,
    r_month::Float64,
    r_year::Float64;
    verbose::Bool = false,
)::String
    parts = String[]
    for p in periods
        if p === :day && !isnan(r_day)
            push!(parts, string(verbose ? "日MWRR " : "日", _fmt_pct(r_day)))
        elseif p === :month && !isnan(r_month)
            push!(parts, string(verbose ? "月MWRR " : "月", _fmt_pct(r_month)))
        elseif p === :year && !isnan(r_year)
            push!(parts, string(verbose ? "年MWRR " : "年", _fmt_pct(r_year)))
        end
    end
    return join(parts, " / ")
end

function _format_lot_lines(
    h::AssetHolding,
    lot_res,
    valuation_time::DateTime;
    max_show::Int = 10,
)::Vector{String}
    isempty(lot_res.lots) && return String[]
    lines = String[]
    unit_suffix = isempty(h.base_asset) ? "" : " $(h.base_asset)"

    n_lots = length(lot_res.lots)
    shown = min(max_show, n_lots)
    for i in 1:shown
        l = lot_res.lots[i]
        rate_str = string(
            "日 ", _fmt_pct(l.r_day),
            " / 月 ", _fmt_pct(l.r_month),
            " / 年 ", _fmt_pct(l.r_year),
        )
        tag = if l.triggered
            hit_str = _fmt_period_rates(l.hit_periods, l.r_day, l.r_month, l.r_year; verbose = true)
            isempty(hit_str) ? " [达标]" : " [达标: $(hit_str)]"
        else
            ""
        end
        push!(
            lines,
            string(
                "- ",
                _fmt_lot_date(l.timestamp, valuation_time),
                " ",
                _fmt_qty(l.quantity),
                unit_suffix,
                " @ ",
                round(l.price; sigdigits = 8),
                " | ",
                rate_str,
                " | 浮盈率 ",
                _fmt_signed_pct(l.net_return),
                " | 持有 ",
                @sprintf("%.1f", l.holding_days),
                "天",
                tag,
            ),
        )
    end
    if n_lots > shown
        push!(lines, "- ... 等共 $(n_lots) 笔未平仓批次")
    end

    tr = lot_res.best_triggered_tranche
    if tr !== nothing && (tr.lot_count >= 2 || isempty(lot_res.triggered_lots))
        tr_rates = _fmt_period_rates(tr.hit_periods, tr.r_day, tr.r_month, tr.r_year; verbose = true)
        push!(
            lines,
            string(
                "- 累计子仓(",
                _lot_order_label(lot_res.order),
                ", ",
                tr.lot_count,
                "笔共",
                _fmt_qty(tr.quantity),
                unit_suffix,
                ", 均",
                round(tr.avg_price; sigdigits = 8),
                ", 浮盈率 ",
                _fmt_signed_pct(tr.net_return),
                isempty(tr_rates) ? "" : string(", ", tr_rates),
                ") → 可止盈",
                _fmt_qty(tr.quantity),
                unit_suffix,
            ),
        )
    elseif tr === nothing
        tr_p = lot_res.best_profitable_tranche
        if tr_p !== nothing && tr_p.lot_count >= 2
            push!(
                lines,
                string(
                    "- 盈利子仓(",
                    _lot_order_label(lot_res.order),
                    ", ",
                    tr_p.lot_count,
                    "笔共",
                    _fmt_qty(tr_p.quantity),
                    unit_suffix,
                    ", 均",
                    round(tr_p.avg_price; sigdigits = 8),
                    ", 浮盈率 ",
                    _fmt_signed_pct(tr_p.net_return),
                    ", 日 ",
                    _fmt_pct(tr_p.r_day),
                    " / 月 ",
                    _fmt_pct(tr_p.r_month),
                    " / 年 ",
                    _fmt_pct(tr_p.r_year),
                    ")",
                ),
            )
        end
    end

    return lines
end

"""
    check_mwrr(h::AssetHolding, current_price::Real; thresholds=MWRRThresholds(), valuation_time=now(UTC)) -> MWRRCheckResult

参考 Monitor 的 `check_mwrr` 口径：
1. 先通过 `lot_mwrr` 分别计算每笔 LIFO 未平仓批次与累计子仓的日/月/年 MWRR；
2. 再计算整仓汇总的日/月/年 MWRR；
3. 整仓或任意分批/累计子仓命中阈值时均置 `triggered = true`（受 `min_return` 与各周期最小持有天数约束）。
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
            false, String[], nothing,
        )
    end

    # 1. 先计算每笔 LIFO 未平仓批次与累计子仓 MWRR
    lot_res = lot_mwrr(
        h,
        price;
        valuation_time = valuation_time,
        thresholds = thresholds,
    )
    has_lot_hit = !isempty(lot_res.triggered_lots) || lot_res.best_triggered_tranche !== nothing

    # 2. 再计算整仓汇总 MWRR
    r_day = mwrr(h, price, :day; valuation_time = valuation_time)
    r_month = _compound_from_daily(r_day, 30)
    r_year = _compound_from_daily(r_day, 365)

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

    whole_hits = String[]
    if min_ok
        if eff_days >= thresholds.day_min_days - 1e-9 && !isnan(r_day) && r_day > thresholds.th_day
            push!(whole_hits, "日MWRR $(_fmt_pct(r_day)) > $(_fmt_pct(thresholds.th_day))")
        end
        if eff_days >= Float64(thresholds.month_min_days) - 1e-9 && !isnan(r_month) && r_month > thresholds.th_month
            push!(whole_hits, "月MWRR $(_fmt_pct(r_month)) > $(_fmt_pct(thresholds.th_month))")
        end
        if eff_days >= Float64(thresholds.year_min_days) - 1e-9 && !isnan(r_year) && r_year > thresholds.th_year
            push!(whole_hits, "年MWRR $(_fmt_pct(r_year)) > $(_fmt_pct(thresholds.th_year))")
        end
    end

    hits = copy(whole_hits)
    if has_lot_hit && (isempty(whole_hits) || length(lot_res.lots) >= 2)
        if !isempty(lot_res.triggered_lots)
            push!(hits, "分批达标 $(length(lot_res.triggered_lots))笔")
        elseif lot_res.best_triggered_tranche !== nothing
            push!(hits, "累计子仓达标 $(lot_res.best_triggered_tranche.lot_count)笔")
        end
    end

    triggered = !isempty(whole_hits) || has_lot_hit
    summary = if !isempty(whole_hits)
        string(
            h.symbol,
            " | 命中: ", join(whole_hits, ", "),
            " | 浮盈率 ", _fmt_pct(eff_return),
            " | 持有 ", @sprintf("%.1f", eff_days), "天",
        )
    elseif has_lot_hit
        string(
            h.symbol,
            " | 整仓未达标(分批达标) | 日 ", _fmt_pct(r_day),
            " / 月 ", _fmt_pct(r_month),
            " / 年 ", _fmt_pct(r_year),
            " | 浮盈率 ", _fmt_pct(eff_return),
            " | 持有 ", @sprintf("%.1f", eff_days), "天",
        )
    else
        string(
            h.symbol,
            " | 日 ", _fmt_pct(r_day),
            " / 月 ", _fmt_pct(r_month),
            " / 年 ", _fmt_pct(r_year),
            " | 浮盈率 ", _fmt_pct(eff_return),
            " | 持有 ", @sprintf("%.1f", eff_days), "天",
        )
    end

    lot_lines = _format_lot_lines(h, lot_res, valuation_time)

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
        has_lot_hit,
        lot_lines,
        lot_res,
    )
end

"""格式化持仓 MWRR 概览字符串（含每笔未平仓批次与整仓汇总，用于控制台状态输出）。"""
function format_holding_mwrr(
    h::AssetHolding,
    current_price::Real;
    thresholds::MWRRThresholds = MWRRThresholds(),
    valuation_time::DateTime = now(UTC),
)::String
    res = check_mwrr(h, current_price; thresholds = thresholds, valuation_time = valuation_time)
    isempty(res.lot_lines) && return res.summary
    return string(res.summary, "\n", join(("  " * line for line in res.lot_lines), "\n"))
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

    raw_order = lowercase(strip(String(get(sec, "lot_order", String(default_th.lot_order)))))
    lot_order = if raw_order == "price"
        :price
    elseif raw_order == "date"
        :date
    else
        throw(ArgumentError("config.toml [mwrr].lot_order 仅支持 \"price\" 或 \"date\"，收到: $raw_order"))
    end

    th = MWRRThresholds(
        th_day = Float64(get(sec, "th_day", default_th.th_day)),
        th_month = Float64(get(sec, "th_month", default_th.th_month)),
        th_year = Float64(get(sec, "th_year", default_th.th_year)),
        min_return = Float64(get(sec, "min_return", default_th.min_return)),
        day_min_days = Float64(get(sec, "day_min_days", default_th.day_min_days)),
        month_min_days = Int(get(sec, "month_min_days", default_th.month_min_days)),
        year_min_days = Int(get(sec, "year_min_days", default_th.year_min_days)),
        lot_order = lot_order,
    )
    return (
        enabled = Bool(get(sec, "enabled", defaults.enabled)),
        thresholds = th,
        lookback_days = Int(get(sec, "lookback_days", defaults.lookback_days)),
        alert_cooldown = Float64(get(sec, "alert_cooldown", defaults.alert_cooldown)),
    )
end

end # module Holding
