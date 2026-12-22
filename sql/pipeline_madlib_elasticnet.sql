\timing on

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
        model_tbl := 'elasticnet_model_' || v_sz || '_r' || r;
        pred_tbl  := 'pred_elasticnet_' || v_sz || '_r' || r;

        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', pred_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl || '_summary');

        INSERT INTO experiment_runs (pipeline, model, n_rows, n_features, run_no)
        VALUES ('madlib', 'elasticnet', v_sz, 14, r)
        RETURNING run_id INTO v_run_id;

        -- 1. Обучение
        t0 := clock_timestamp();
        -- Соответствие sklearn ElasticNet(alpha=1.0, l1_ratio=0.5, max_iter=1000, tol=1e-4):
        -- MADlib lambda_value=1.0 (= sklearn alpha), alpha=0.5 (= sklearn l1_ratio) — формы objective
        -- совпадают: 1/(2n)*RSS + lambda*((1-alpha)/2*||w||^2 + alpha*||w||_1).
        -- intercept хранится отдельно (ARRAY[1, ...] не нужен), standardize=FALSE — данные уже
        -- нормализованы в normalize.sql (как Pipeline со StandardScaler в sklearn);
        -- оптимизатора 'cd' (cyclic coordinate descent в sklearn) в SQL-API нет — ближайший 'fista'.
        PERFORM madlib.elastic_net_train(
            'train_norm_' || v_sz, model_tbl, 'spend_next_3m',
            'ARRAY[z_tenure_months, z_monthly_fee, z_avg_gb, z_complaints,
                   z_dropped_calls, z_late_payments, z_contract_type, z_has_bundle,
                   z_competitor_cov, z_noise_1, z_noise_2, z_noise_3, z_noise_4, z_noise_5]',
            'gaussian', 0.5, 1.0, FALSE, NULL, 'fista', '', NULL, 1000, 1e-4);
        train_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'train', train_sec, bench_peak_mb());

        -- 2. Скоринг и метрики
        t0 := clock_timestamp();
        EXECUTE format('
            CREATE TABLE %I AS
            SELECT t.id, t.spend_next_3m AS fact,
                   madlib.elastic_net_gaussian_predict(m.coef_all, m.intercept,
                       ARRAY[t.z_tenure_months, t.z_monthly_fee, t.z_avg_gb, t.z_complaints,
                             t.z_dropped_calls, t.z_late_payments, t.z_contract_type, t.z_has_bundle,
                             t.z_competitor_cov, t.z_noise_1, t.z_noise_2, t.z_noise_3, t.z_noise_4, t.z_noise_5]) AS pred
            FROM test_norm_%s t, %I m', pred_tbl, v_sz, model_tbl);
        score_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'score', score_sec, bench_peak_mb());

        -- R², RMSE, MAPE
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
