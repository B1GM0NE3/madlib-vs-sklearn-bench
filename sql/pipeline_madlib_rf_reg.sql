\timing on

-- psql-переменные не подставляются внутри DO-блока, передаём через GUC
SELECT set_config('app.sz', :'sz', false), set_config('app.repeats', :'repeats', false);

DO $$
BEGIN
    IF to_regprocedure('bench_peak_mb()') IS NULL THEN
        RAISE EXCEPTION 'bench_peak_mb missing: run bench_peak.sql first';
    END IF;
END $$;

DO $$
DECLARE
    v_sz INT := current_setting('app.sz')::int;
    v_repeats INT := current_setting('app.repeats')::int;
    r INT;
    v_run_id BIGINT;
    t0 TIMESTAMPTZ;
    train_sec DOUBLE PRECISION;
    score_sec DOUBLE PRECISION;
    r2_val DOUBLE PRECISION;
    rmse_val DOUBLE PRECISION;
    mape_val DOUBLE PRECISION;
    model_tbl TEXT;
    pred_tbl TEXT;
    pred_col TEXT;
    train_raw TEXT;
    test_raw TEXT;
BEGIN
    train_raw := 'rf_train_raw_' || v_sz;
    test_raw  := 'rf_test_raw_' || v_sz;

    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', train_raw);
    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', test_raw);

    EXECUTE format('
        CREATE TABLE %I AS
        SELECT id::integer AS id, tenure_months, monthly_fee, avg_gb, complaints, dropped_calls,
               late_payments, contract_type, has_bundle, competitor_cov,
               noise_1, noise_2, noise_3, noise_4, noise_5, label, spend_next_3m
        FROM train_%s', train_raw, v_sz);

    EXECUTE format('
        CREATE TABLE %I AS
        SELECT id::integer AS id, tenure_months, monthly_fee, avg_gb, complaints, dropped_calls,
               late_payments, contract_type, has_bundle, competitor_cov,
               noise_1, noise_2, noise_3, noise_4, noise_5, label, spend_next_3m
        FROM test_%s', test_raw, v_sz);

    FOR r IN 1..v_repeats LOOP
        model_tbl := 'rf_reg_model_' || v_sz || '_r' || r;
        pred_tbl  := 'pred_rf_reg_' || v_sz || '_r' || r;

        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', pred_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl || '_summary');
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl || '_group');

        INSERT INTO experiment_runs (pipeline, model, n_rows, n_features, run_no)
        VALUES ('madlib', 'rf_reg', v_sz, 14, r)
        RETURNING run_id INTO v_run_id;

        -- 1. Обучение
        -- Соответствие sklearn RandomForestRegressor(n_estimators=30, max_depth=10, min_samples_leaf=1,
        --   random_state=42, n_jobs=4; дефолты min_samples_split=2, max_features=1.0):
        -- num_trees=30, max_tree_depth=10, min_bucket=1 (=min_samples_leaf), min_split=2 (=min_samples_split);
        -- num_random_features=14 — все фичи на сплит (= sklearn max_features=1.0 при 14 фичах;
        -- дефолт MADlib n/3 дал бы 4); num_splits=20 — дефолт MADlib.
        -- random_state и n_jobs аналога в forest_train нет.
        t0 := clock_timestamp();
        PERFORM madlib.forest_train(
            train_raw, model_tbl, 'id', 'spend_next_3m',
            'tenure_months, monthly_fee, avg_gb, complaints, dropped_calls,
             late_payments, contract_type, has_bundle, competitor_cov,
             noise_1, noise_2, noise_3, noise_4, noise_5',
            NULL, NULL,
            30::integer, 14::integer, FALSE::boolean, 1::integer,
            10::integer, 2::integer, 1::integer, 20::integer
        );
        train_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'train', train_sec, bench_peak_mb());

        -- 2. Скоринг и метрики
        t0 := clock_timestamp();
        PERFORM madlib.forest_predict(
            model_tbl, test_raw, pred_tbl, 'response'
        );
        score_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'score', score_sec, bench_peak_mb());

        -- Имя столбца предсказания (estimated_<dependent_variable>)
        EXECUTE format('
            SELECT column_name FROM information_schema.columns
            WHERE table_name = %L AND column_name = ''estimated_spend_next_3m''
            LIMIT 1', pred_tbl) INTO pred_col;
        IF pred_col IS NULL THEN RAISE EXCEPTION 'Не найдена колонка estimated_spend_next_3m в таблице %', pred_tbl; END IF;

        EXECUTE format('
            SELECT
                1 - sum((fact - pred)^2) / NULLIF(sum((fact - avg_fact)^2), 0),
                sqrt(avg((fact - pred)^2)),
                avg(abs((fact - pred) / NULLIF(fact, 0))) * 100
            FROM (
                SELECT t.spend_next_3m AS fact, p.%I AS pred,
                       (SELECT avg(spend_next_3m) FROM %I) AS avg_fact
                FROM %I p JOIN %I t USING (id)
            ) sub', pred_col, test_raw, pred_tbl, test_raw)
        INTO r2_val, rmse_val, mape_val;

        UPDATE experiment_metrics
        SET extra = jsonb_build_object('r2', r2_val, 'rmse', rmse_val, 'mape', mape_val)
        WHERE run_id = v_run_id AND phase = 'score';

        RAISE NOTICE 'sz=% run=% train=%.3fs score=%.3fs R2=%.4f RMSE=%.2f MAPE=%.2f%%',
            v_sz, r, train_sec, score_sec, r2_val, rmse_val, mape_val;

        
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', pred_tbl);
    END LOOP;

    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', train_raw);
    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', test_raw);
END $$;

\timing off
