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
    v_n_train BIGINT;
    v_params TEXT;
    v_mean DOUBLE PRECISION;
    v_sd DOUBLE PRECISION;
    v_dep TEXT;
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
        -- norm=L2 = penalty='l2' (дефолт).
        -- Отличие: MADlib — absolute epsilon-insensitive loss, sklearn LinearSVR — squared epsilon-insensitive.
        -- ВАЖНО про масштаб/оптимизатор: SGD MADlib с дефолтами (init_stepsize=0.01,
        -- decay_factor=0.9 — экспоненциальное затухание шага) на центрированных фичах и цели
        -- масштаба ~тысяч не доезжает до оптимума: бюджет перемещения весов ~0.1, градиент
        -- по фичам в нуле ~0 (среднее z = 0) — модель оставалась нулевой (наблюдалось:
        -- предсказания ~0, R²=-2274, обучение за 0.05 с). Поэтому цель стандартизуется
        -- внутри скрипта ((y-mean)/sd; epsilon и lambda пересчитаны тем же sd), шаг
        -- постоянный (decay_factor=0), предсказания после svm_predict возвращаются в
        -- исходный масштаб. Оптимум задачи при этом тот же; intercept добавляется сам
        -- (fit_intercept=true, как дефолт sklearn fit_intercept=True).
        EXECUTE format('SELECT count(*), avg(spend_next_3m), COALESCE(NULLIF(stddev_pop(spend_next_3m), 0), 1) FROM %I', 'train_norm_' || v_sz) INTO v_n_train, v_mean, v_sd;
        v_dep := format('(spend_next_3m - %s) / %s', v_mean, v_sd);
        v_params := format('norm=L2, lambda=%s, epsilon=%s, max_iter=5000, tolerance=1e-4, init_stepsize=0.01, decay_factor=0', 0.5::double precision / v_n_train * v_sd, 0.1::double precision / v_sd);
        t0 := clock_timestamp();
        PERFORM madlib.svm_regression(
            'train_norm_' || v_sz, model_tbl, v_dep,
            'ARRAY[z_tenure_months, z_monthly_fee, z_avg_gb, z_complaints,
                   z_dropped_calls, z_late_payments, z_contract_type, z_has_bundle,
                   z_competitor_cov, z_noise_1, z_noise_2, z_noise_3, z_noise_4, z_noise_5]',
            'linear', 'fit_intercept=true', NULL,
            v_params);
        train_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'train', train_sec, bench_peak_mb());

        -- 2. Скоринг и метрики
        -- MADlib 2.1: табличный svm_predict, выходная таблица — id, prediction, decision_function
        t0 := clock_timestamp();
        PERFORM madlib.svm_predict(model_tbl, 'test_norm_' || v_sz, 'id', pred_tbl);
        -- предсказания в стандартизованном масштабе цели — вернуть в исходный
        EXECUTE format('UPDATE %I SET prediction = prediction * %s + %s', pred_tbl, v_sd, v_mean);
        score_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'score', score_sec, bench_peak_mb());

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


        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', pred_tbl);      
    END LOOP;
END $$;

\timing off