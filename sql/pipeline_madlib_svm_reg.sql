\timing on

-- psql-переменные не подставляются внутри DO-блока, передаём через GUC
SELECT set_config('app.sz', :'sz', false), set_config('app.repeats', :'repeats', false);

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
    v_n_train BIGINT;
    v_params TEXT;
BEGIN
    FOR r IN 1..v_repeats LOOP
        model_tbl := 'svm_reg_model_' || v_sz || '_r' || r;
        pred_tbl  := 'pred_svm_reg_' || v_sz || '_r' || r;

        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', pred_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl || '_summary');

        INSERT INTO experiment_runs (pipeline, model, n_rows, n_features, run_no)
        VALUES ('madlib', 'svm_reg', v_sz, 14, r)
        RETURNING run_id INTO v_run_id;

        -- 1. Обучение
        -- Соответствие sklearn LinearSVR(C=1.0, epsilon=0.1, max_iter=5000, tol=1e-4, dual=True, random_state=42):
        -- lambda = 0.5/(C*n_train) при C=1.0 — как в svm.sql (вывод из форм objective);
        -- epsilon=0.1 совпадает 1-в-1, norm=L2 = penalty='l2' (дефолт).
        -- Отличие: MADlib — absolute epsilon-insensitive loss, sklearn LinearSVR — squared epsilon-insensitive.
        EXECUTE format('SELECT count(*) FROM %I', 'train_norm_' || v_sz) INTO v_n_train;
        v_params := format('norm=L2, lambda=%s, epsilon=0.1, max_iter=5000, tolerance=1e-4', 0.5::double precision / v_n_train);
        t0 := clock_timestamp();
        PERFORM madlib.svm_regression(
            'train_norm_' || v_sz, model_tbl, 'spend_next_3m',
            'ARRAY[z_tenure_months, z_monthly_fee, z_avg_gb, z_complaints,
                   z_dropped_calls, z_late_payments, z_contract_type, z_has_bundle,
                   z_competitor_cov, z_noise_1, z_noise_2, z_noise_3, z_noise_4, z_noise_5]',
            'linear', NULL, NULL,
            v_params);
        train_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec)
        VALUES (v_run_id, 'train', train_sec);

        -- 2. Скоринг и метрики
        -- MADlib 2.1: табличный svm_predict, выходная таблица — id, prediction, decision_function
        t0 := clock_timestamp();
        PERFORM madlib.svm_predict(model_tbl, 'test_norm_' || v_sz, 'id', pred_tbl);
        score_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec)
        VALUES (v_run_id, 'score', score_sec);

        -- R², RMSE, MAPE по тестовой выборке
        EXECUTE format('
            SELECT
                1 - sum((t.spend_next_3m - p.prediction)^2) / NULLIF(sum((t.spend_next_3m - (SELECT avg(spend_next_3m) FROM test_norm_%s))^2), 0),
                sqrt(avg((t.spend_next_3m - p.prediction)^2)),
                avg(abs((t.spend_next_3m - p.prediction) / NULLIF(t.spend_next_3m, 0))) * 100
            FROM %I p JOIN test_norm_%s t USING (id)', v_sz, pred_tbl, v_sz) INTO r2_val, rmse_val, mape_val;

        UPDATE experiment_metrics SET extra = jsonb_build_object('r2', r2_val, 'rmse', rmse_val, 'mape', mape_val)
        WHERE run_id = v_run_id AND phase = 'score';

        RAISE NOTICE 'sz=% run=% train=%.3fs score=%.3fs R2=%.4f RMSE=%.2f MAPE=%.2f%%', v_sz, r, train_sec, score_sec, r2_val, rmse_val, mape_val;
    END LOOP;
END $$;

\timing off
