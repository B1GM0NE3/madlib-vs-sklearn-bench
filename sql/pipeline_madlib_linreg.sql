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
BEGIN
    FOR r IN 1..v_repeats LOOP
        model_tbl := 'linreg_model_' || v_sz || '_r' || r;
        pred_tbl  := 'pred_linreg_' || v_sz || '_r' || r;

        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', pred_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl || '_summary');

        INSERT INTO experiment_runs (pipeline, model, n_rows, n_features, run_no)
        VALUES ('madlib', 'linreg', v_sz, 14, r)
        RETURNING run_id INTO v_run_id;

        -- 1. Обучение
        -- Соответствие sklearn LinearRegression() (дефолты): без регуляризации;
        -- fit_intercept=True соответствует явному ARRAY[1, ...]
        t0 := clock_timestamp();
        PERFORM madlib.linregr_train(
            'train_norm_' || v_sz, model_tbl, 'spend_next_3m',
            'ARRAY[1, z_tenure_months, z_monthly_fee, z_avg_gb, z_complaints,
                   z_dropped_calls, z_late_payments, z_contract_type, z_has_bundle,
                   z_competitor_cov, z_noise_1, z_noise_2, z_noise_3, z_noise_4, z_noise_5]',
            NULL, FALSE);
        train_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'train', train_sec, bench_peak_mb());

        -- 2. Скоринг и метрики
        t0 := clock_timestamp();
        EXECUTE format('
            CREATE TABLE %I AS
            SELECT t.id, t.spend_next_3m AS fact,
                   madlib.linregr_predict(m.coef,
                       ARRAY[1, t.z_tenure_months, t.z_monthly_fee, t.z_avg_gb, t.z_complaints,
                             t.z_dropped_calls, t.z_late_payments, t.z_contract_type, t.z_has_bundle,
                             t.z_competitor_cov, t.z_noise_1, t.z_noise_2, t.z_noise_3, t.z_noise_4, t.z_noise_5]) AS pred
            FROM test_norm_%s t, %I m', pred_tbl, v_sz, model_tbl);
        score_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'score', score_sec, bench_peak_mb());

        -- R², RMSE, MAPE — все по тестовой выборке.
        -- Раньше r2 брался из таблицы модели, а это train R² (in-sample) — несопоставимо с тестовыми RMSE/MAPE.
        EXECUTE format('
            SELECT
                1 - sum((fact - pred)^2) / NULLIF(sum((fact - (SELECT avg(fact) FROM %I))^2), 0),
                sqrt(avg((fact - pred)^2)),
                avg(abs((fact - pred) / NULLIF(fact, 0))) * 100
            FROM %I', pred_tbl, pred_tbl) INTO r2_val, rmse_val, mape_val;

        UPDATE experiment_metrics SET extra = jsonb_build_object('r2', r2_val, 'rmse', rmse_val, 'mape', mape_val)
        WHERE run_id = v_run_id AND phase = 'score';

        RAISE NOTICE 'sz=% run=% train=%.3fs score=%.3fs R2=%.4f RMSE=%.2f MAPE=%.2f%%', v_sz, r, train_sec, score_sec, r2_val, rmse_val, mape_val;


        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', pred_tbl);
    END LOOP;
END $$;

\timing off
