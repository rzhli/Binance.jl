using Test
using Dates
using Binance

@testset "Holding & MWRR" begin
    @testset "Symbol splitting & basic operations" begin
        h = AssetHolding("BTCUSDT")
        @test h.symbol == "BTCUSDT"
        @test h.base_asset == "BTC"
        @test h.quote_asset == "USDT"
        @test current_quantity(h) == 0.0

        t0 = DateTime(2026, 1, 1, 0, 0, 0)
        @test buy!(h, 50000.0, 0.1; fee = 5.0, timestamp = t0, record_id = "manual:1")
        # Duplicate record_id is skipped
        @test !buy!(h, 50000.0, 0.1; fee = 5.0, timestamp = t0, record_id = "manual:1")
        @test isapprox(current_quantity(h), 0.1; atol = 1e-12)
        @test isapprox(total_buy_cost(h), 5000.0; atol = 1e-9)
        @test isapprox(total_fee(h), 5.0; atol = 1e-9)
        @test isapprox(holding_cost_per_unit(h), 50050.0; atol = 1e-9)

        p, p_rate = profit(h, 60000.0)
        @test isapprox(p, 995.0; atol = 1e-9)
        @test isapprox(p_rate, 995.0 / 5005.0; atol = 1e-9)
    end

    @testset "MWRR exactness (:day, :month, :year)" begin
        h = AssetHolding("ETHUSDT")
        t0 = DateTime(2026, 1, 1, 0, 0, 0)
        t1 = t0 + Day(365)
        buy!(h, 1000.0, 1.0; fee = 0.0, timestamp = t0)

        # Doubled in 365 days => annual MWRR = 100% (1.0)
        r_year = mwrr(h, 2000.0, :year; valuation_time = t1)
        @test isapprox(r_year, 1.0; atol = 1e-5)

        # (1 + r_day)^365 == 2.0 => r_day == 2^(1/365) - 1
        r_day = mwrr(h, 2000.0, :day; valuation_time = t1)
        @test isapprox(r_day, 2.0^(1.0 / 365.0) - 1.0; atol = 1e-6)

        # (1 + r_month)^(365/30) == 2.0 => r_month == 2^(30/365) - 1
        r_month = mwrr(h, 2000.0, :month; valuation_time = t1)
        @test isapprox(r_month, 2.0^(30.0 / 365.0) - 1.0; atol = 1e-5)
    end

    @testset "check_mwrr thresholds & gating" begin
        h = AssetHolding("BTCUSDT")
        t0 = DateTime(2026, 1, 1, 0, 0, 0)
        buy!(h, 100.0, 1.0; fee = 0.0, timestamp = t0)

        th = MWRRThresholds(
            th_day = 0.005,
            th_month = 0.10,
            th_year = 1.30,
            min_return = 0.03,
            day_min_days = 1.0,
            month_min_days = 30,
            year_min_days = 365,
        )

        # Held 10 days, +2% (< min_return 3%) => not triggered
        res_low = check_mwrr(h, 102.0; thresholds = th, valuation_time = t0 + Day(10))
        @test !res_low.triggered

        # Held 10 days, +10% => day MWRR ~0.96% > 0.5%, month gated (< 30 days)
        res_day = check_mwrr(h, 110.0; thresholds = th, valuation_time = t0 + Day(10))
        @test res_day.triggered
        @test length(res_day.hits) == 1
        @test occursin("日MWRR", res_day.hits[1])

        # Held 40 days, +25% => month MWRR > 10% and day MWRR > 0.5%
        res_mon = check_mwrr(h, 125.0; thresholds = th, valuation_time = t0 + Day(40))
        @test res_mon.triggered
        @test any(s -> occursin("月MWRR", s), res_mon.hits)
    end

    @testset "Update from Trade & ConvertTradeFlow" begin
        h = AssetHolding("BTCUSDT")
        t1 = DateTime(2026, 1, 1, 0, 0, 0)
        t2 = DateTime(2026, 1, 10, 0, 0, 0)

        spot_trades = [
            Trade(
                "BTCUSDT", 101, 201, -1,
                "50000.0", "0.02", "1000.0",
                "1.0", "USDT", t1, true, false, true,
            ),
        ]
        @test update_holding_from_trades!(h, spot_trades) == 1
        @test update_holding_from_trades!(h, spot_trades) == 0  # deduplicated

        # Also supports Binance.Account.Trade (time::Int64 in Unix ms)
        acct_trades = [
            Binance.Account.Trade(
                "BTCUSDT", 102, 202, -1,
                "50000.0", "0.01", "500.0",
                "0.5", "USDT", round(Int64, datetime2unix(t1) * 1000), true, false, true,
            ),
        ]
        @test update_holding_from_trades!(h, acct_trades) == 1
        @test update_holding_from_trades!(h, acct_trades) == 0

        conv_flows = [
            Binance.Convert.ConvertTradeFlow(
                "q1", 301, "SUCCESS",
                "USDT", "500.0", "BTC", "0.01",
                "0.00002", "50000.0", t2,
            ),
            Binance.Convert.ConvertTradeFlow(
                "q2", 302, "FAIL",
                "USDT", "500.0", "BTC", "0.01",
                "0.00002", "50000.0", t2,
            ),
        ]
        @test update_holding_from_convert!(h, conv_flows) == 1
        @test update_holding_from_convert!(h, conv_flows) == 0  # deduplicated
        @test isapprox(current_quantity(h), 0.04; atol = 1e-12)
        @test isapprox(total_buy_cost(h), 2000.0; atol = 1e-9)
        @test isapprox(total_fee(h), 1.5; atol = 1e-9)
    end

    @testset "load_mwrr_config from TOML" begin
        # Missing file falls back to defaults (enabled = true)
        def_cfg = load_mwrr_config("/nonexistent/path/config.toml")
        @test def_cfg.enabled === true
        @test def_cfg.thresholds.th_day == 0.005
        @test def_cfg.thresholds.th_month == 0.10
        @test def_cfg.thresholds.th_year == 1.30
        @test def_cfg.thresholds.min_return == 0.03
        @test def_cfg.lookback_days == 365
        @test def_cfg.alert_cooldown == 300.0

        mktemp() do path, io
            write(io, """
            [mwrr]
            enabled = false
            th_day = 0.01
            th_month = 0.20
            th_year = 2.0
            min_return = 0.05
            day_min_days = 2.0
            month_min_days = 45
            year_min_days = 400
            lookback_days = 180
            alert_cooldown = 600.0
            """)
            close(io)
            cfg = load_mwrr_config(path)
            @test cfg.enabled === false
            @test cfg.thresholds.th_day == 0.01
            @test cfg.thresholds.th_month == 0.20
            @test cfg.thresholds.th_year == 2.0
            @test cfg.thresholds.min_return == 0.05
            @test cfg.thresholds.day_min_days == 2.0
            @test cfg.thresholds.month_min_days == 45
            @test cfg.thresholds.year_min_days == 400
            @test cfg.lookback_days == 180
            @test cfg.alert_cooldown == 600.0
        end
    end
end
