\timing on

-- psql-переменная не подставляется внутри DO-блока, передаём через GUC
SELECT set_config('app.sz', :'sz', false);

DO $$
DECLARE
    v_sz INT := current_setting('app.sz')::int;
    stats_tbl  TEXT;
    train_norm TEXT;
    test_norm  TEXT;
    v_cnt_train BIGINT;
    v_cnt_test  BIGINT;
BEGIN
    stats_tbl  := 'norm_stats_' || v_sz;
    train_norm := 'train_norm_' || v_sz;
    test_norm  := 'test_norm_'  || v_sz;
    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', stats_tbl);
    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', train_norm);
    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', test_norm);

    -- Соответствие sklearn StandardScaler: среднее и популяционная std (ddof=0), обученные только на train
    -- (в sklearn Pipeline scaler тоже fit-ится только на train).
    -- ВНИМАНИЕ: все усредняемые колонки должны быть numeric (avg(boolean/text) не существует)
    EXECUTE format('
        CREATE TABLE %I AS
        SELECT
            avg(tenure_months)  AS m_tenure_months,  stddev_pop(tenure_months)  AS s_tenure_months,
            avg(monthly_fee)    AS m_monthly_fee,    stddev_pop(monthly_fee)    AS s_monthly_fee,
            avg(avg_gb)         AS m_avg_gb,         stddev_pop(avg_gb)         AS s_avg_gb,
            avg(complaints)     AS m_complaints,     stddev_pop(complaints)     AS s_complaints,
            avg(dropped_calls)  AS m_dropped_calls,  stddev_pop(dropped_calls)  AS s_dropped_calls,
            avg(late_payments)  AS m_late_payments,  stddev_pop(late_payments)  AS s_late_payments,
            avg(contract_type)  AS m_contract_type,  stddev_pop(contract_type)  AS s_contract_type,
            avg(has_bundle)     AS m_has_bundle,     stddev_pop(has_bundle)     AS s_has_bundle,
            avg(competitor_cov) AS m_competitor_cov, stddev_pop(competitor_cov) AS s_competitor_cov,
            avg(noise_1)        AS m_noise_1,        stddev_pop(noise_1)        AS s_noise_1,
            avg(noise_2)        AS m_noise_2,        stddev_pop(noise_2)        AS s_noise_2,
            avg(noise_3)        AS m_noise_3,        stddev_pop(noise_3)        AS s_noise_3,
            avg(noise_4)        AS m_noise_4,        stddev_pop(noise_4)        AS s_noise_4,
            avg(noise_5)        AS m_noise_5,        stddev_pop(noise_5)        AS s_noise_5
        FROM train_%s', stats_tbl, v_sz);

    EXECUTE format('
        CREATE TABLE %I AS
        SELECT
            t.id, t.label, t.spend_next_3m,
            COALESCE((t.tenure_months  - s.m_tenure_months)  / NULLIF(s.s_tenure_months, 0), 0)::double precision AS z_tenure_months,
            COALESCE((t.monthly_fee    - s.m_monthly_fee)    / NULLIF(s.s_monthly_fee, 0), 0)::double precision AS z_monthly_fee,
            COALESCE((t.avg_gb         - s.m_avg_gb)         / NULLIF(s.s_avg_gb, 0), 0)::double precision AS z_avg_gb,
            COALESCE((t.complaints     - s.m_complaints)     / NULLIF(s.s_complaints, 0), 0)::double precision AS z_complaints,
            COALESCE((t.dropped_calls  - s.m_dropped_calls)  / NULLIF(s.s_dropped_calls, 0), 0)::double precision AS z_dropped_calls,
            COALESCE((t.late_payments  - s.m_late_payments)  / NULLIF(s.s_late_payments, 0), 0)::double precision AS z_late_payments,
            COALESCE((t.contract_type  - s.m_contract_type)  / NULLIF(s.s_contract_type, 0), 0)::double precision AS z_contract_type,
            COALESCE((t.has_bundle     - s.m_has_bundle)     / NULLIF(s.s_has_bundle, 0), 0)::double precision AS z_has_bundle,
            COALESCE((t.competitor_cov - s.m_competitor_cov) / NULLIF(s.s_competitor_cov, 0), 0)::double precision AS z_competitor_cov,
            COALESCE((t.noise_1        - s.m_noise_1)        / NULLIF(s.s_noise_1, 0), 0)::double precision AS z_noise_1,
            COALESCE((t.noise_2        - s.m_noise_2)        / NULLIF(s.s_noise_2, 0), 0)::double precision AS z_noise_2,
            COALESCE((t.noise_3        - s.m_noise_3)        / NULLIF(s.s_noise_3, 0), 0)::double precision AS z_noise_3,
            COALESCE((t.noise_4        - s.m_noise_4)        / NULLIF(s.s_noise_4, 0), 0)::double precision AS z_noise_4,
            COALESCE((t.noise_5        - s.m_noise_5)        / NULLIF(s.s_noise_5, 0), 0)::double precision AS z_noise_5
        FROM train_%s t CROSS JOIN %I s', train_norm, v_sz, stats_tbl);
    GET DIAGNOSTICS v_cnt_train = ROW_COUNT;

    EXECUTE format('
        CREATE TABLE %I AS
        SELECT
            t.id, t.label, t.spend_next_3m,
            COALESCE((t.tenure_months  - s.m_tenure_months)  / NULLIF(s.s_tenure_months, 0), 0)::double precision AS z_tenure_months,
            COALESCE((t.monthly_fee    - s.m_monthly_fee)    / NULLIF(s.s_monthly_fee, 0), 0)::double precision AS z_monthly_fee,
            COALESCE((t.avg_gb         - s.m_avg_gb)         / NULLIF(s.s_avg_gb, 0), 0)::double precision AS z_avg_gb,
            COALESCE((t.complaints     - s.m_complaints)     / NULLIF(s.s_complaints, 0), 0)::double precision AS z_complaints,
            COALESCE((t.dropped_calls  - s.m_dropped_calls)  / NULLIF(s.s_dropped_calls, 0), 0)::double precision AS z_dropped_calls,
            COALESCE((t.late_payments  - s.m_late_payments)  / NULLIF(s.s_late_payments, 0), 0)::double precision AS z_late_payments,
            COALESCE((t.contract_type  - s.m_contract_type)  / NULLIF(s.s_contract_type, 0), 0)::double precision AS z_contract_type,
            COALESCE((t.has_bundle     - s.m_has_bundle)     / NULLIF(s.s_has_bundle, 0), 0)::double precision AS z_has_bundle,
            COALESCE((t.competitor_cov - s.m_competitor_cov) / NULLIF(s.s_competitor_cov, 0), 0)::double precision AS z_competitor_cov,
            COALESCE((t.noise_1        - s.m_noise_1)        / NULLIF(s.s_noise_1, 0), 0)::double precision AS z_noise_1,
            COALESCE((t.noise_2        - s.m_noise_2)        / NULLIF(s.s_noise_2, 0), 0)::double precision AS z_noise_2,
            COALESCE((t.noise_3        - s.m_noise_3)        / NULLIF(s.s_noise_3, 0), 0)::double precision AS z_noise_3,
            COALESCE((t.noise_4        - s.m_noise_4)        / NULLIF(s.s_noise_4, 0), 0)::double precision AS z_noise_4,
            COALESCE((t.noise_5        - s.m_noise_5)        / NULLIF(s.s_noise_5, 0), 0)::double precision AS z_noise_5
        FROM test_%s t CROSS JOIN %I s', test_norm, v_sz, stats_tbl);
    GET DIAGNOSTICS v_cnt_test = ROW_COUNT;

    EXECUTE format('ANALYZE %I', train_norm);
    EXECUTE format('ANALYZE %I', test_norm);

    RAISE NOTICE 'sz=%: созданы %, %, % (train_rows=% test_rows=%)', v_sz, stats_tbl, train_norm, test_norm, v_cnt_train, v_cnt_test;
END $$;

\timing off
