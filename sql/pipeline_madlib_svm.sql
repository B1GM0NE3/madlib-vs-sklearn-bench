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
    acc_val DOUBLE PRECISION;
    f1_val DOUBLE PRECISION;
    model_tbl TEXT;
    pred_tbl TEXT;
    v_n_train BIGINT;
    v_params TEXT;
BEGIN
    FOR r IN 1..v_repeats LOOP
        model_tbl := 'svm_model_' || v_sz || '_r' || r;
        pred_tbl  := 'pred_svm_' || v_sz || '_r' || r;

        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', pred_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl || '_summary');

        INSERT INTO experiment_runs (pipeline, model, n_rows, n_features, run_no)
        VALUES ('madlib', 'svm', v_sz, 14, r)
        RETURNING run_id INTO v_run_id;

        -- 1. Обучение
        -- Соответствие sklearn LinearSVC(C=1.0, max_iter=5000, tol=1e-4, dual=True, random_state=42):
        -- sklearn: min 0.5||w||^2 + C*sum(loss); MADlib: min lambda||w||^2 + (1/n)*sum(loss)
        -- => lambda = 0.5/(C*n_train) при C=1.0 (n_train считаем по фактическим строкам train).
        -- norm=L2 = penalty='l2' (дефолт sklearn). Неизбежные отличия: MADlib loss — hinge,
        -- в sklearn по умолчанию squared_hinge; MADlib — primal SGD вместо dual liblinear;
        -- random_state аналога среди params для линейного ядра нет.
        EXECUTE format('SELECT count(*) FROM %I', 'train_norm_' || v_sz) INTO v_n_train;
        v_params := format('norm=L2, lambda=%s, max_iter=5000, tolerance=1e-4', 0.5::double precision / v_n_train);
        t0 := clock_timestamp();
        PERFORM madlib.svm_classification(
            'train_norm_' || v_sz, model_tbl, 'label',
            'ARRAY[z_tenure_months, z_monthly_fee, z_avg_gb, z_complaints,
                   z_dropped_calls, z_late_payments, z_contract_type, z_has_bundle,
                   z_competitor_cov, z_noise_1, z_noise_2, z_noise_3, z_noise_4, z_noise_5]',
            'linear', NULL, NULL,
            v_params
        );
        train_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'train', train_sec, bench_peak_mb());

        -- 2. Скоринг и метрики
        -- MADlib 2.1: табличный svm_predict, выходная таблица — id, prediction, decision_function
        t0 := clock_timestamp();
        PERFORM madlib.svm_predict(model_tbl, 'test_norm_' || v_sz, 'id', pred_tbl);
        score_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'score', score_sec, bench_peak_mb());

        -- Accuracy и F1 напрямую (madlib.confusion_matrix в 2.1 возвращает confusion_arr, а не tp/fp/fn)
        EXECUTE format('
            SELECT avg(CASE WHEN p.prediction = t.label THEN 1.0 ELSE 0.0 END)
            FROM %I p JOIN test_norm_%s t USING (id)', pred_tbl, v_sz) INTO acc_val;

        EXECUTE format('
            SELECT 2.0 * tp / NULLIF(2.0 * tp + fp + fn, 0)
            FROM (
                SELECT
                    sum(CASE WHEN t.label = 1 AND p.prediction = 1 THEN 1 ELSE 0 END) AS tp,
                    sum(CASE WHEN t.label = 0 AND p.prediction = 1 THEN 1 ELSE 0 END) AS fp,
                    sum(CASE WHEN t.label = 1 AND p.prediction <> 1 THEN 1 ELSE 0 END) AS fn
                FROM %I p JOIN test_norm_%s t USING (id)
            ) s', pred_tbl, v_sz) INTO f1_val;

        UPDATE experiment_metrics SET extra = jsonb_build_object('accuracy', acc_val, 'f1', f1_val)
        WHERE run_id = v_run_id AND phase = 'score';

        RAISE NOTICE 'sz=% run=% train=%.3fs score=%.3fs acc=%.4f F1=%.4f', v_sz, r, train_sec, score_sec, acc_val, f1_val;


        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', pred_tbl);       
    END LOOP;
END $$;

\timing off
