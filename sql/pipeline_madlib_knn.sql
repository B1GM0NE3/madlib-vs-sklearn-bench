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
    f1_val DOUBLE PRECISION;
    train_arr TEXT;
    test_arr TEXT;
    knn_out TEXT;
BEGIN
    train_arr := 'knn_train_arr_' || v_sz;
    test_arr  := 'knn_test_arr_' || v_sz;

    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', train_arr);
    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', test_arr);

    EXECUTE format('
        CREATE TABLE %I AS
        SELECT id::integer AS id, label::integer AS label,
               ARRAY[z_tenure_months, z_monthly_fee, z_avg_gb, z_complaints, z_dropped_calls,
                     z_late_payments, z_contract_type, z_has_bundle, z_competitor_cov,
                     z_noise_1, z_noise_2, z_noise_3, z_noise_4, z_noise_5]::DOUBLE PRECISION[] AS features
        FROM train_norm_%s', train_arr, v_sz);

    EXECUTE format('
        CREATE TABLE %I AS
        SELECT id::integer AS id,
               ARRAY[z_tenure_months, z_monthly_fee, z_avg_gb, z_complaints, z_dropped_calls,
                     z_late_payments, z_contract_type, z_has_bundle, z_competitor_cov,
                     z_noise_1, z_noise_2, z_noise_3, z_noise_4, z_noise_5]::DOUBLE PRECISION[] AS features
        FROM test_norm_%s', test_arr, v_sz);

    FOR r IN 1..v_repeats LOOP
        knn_out     := 'pred_knn_' || v_sz || '_r' || r;

        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', knn_out);

        INSERT INTO experiment_runs (pipeline, model, n_rows, n_features, run_no)
        VALUES ('madlib', 'knn', v_sz, 14, r)
        RETURNING run_id INTO v_run_id;

        -- Соответствие sklearn KNeighborsClassifier(n_neighbors=5, algorithm='brute'):
        -- k=5; algorithm='brute' — дефолт MADlib (brute_force, точный перебор);
        -- weights='uniform' (дефолт sklearn) = weighted_avg=FALSE (дефолт MADlib);
        -- p=2 (евклидова метрика) — squared_dist_norm2 MADlib даёт тот же порядок соседей.
        -- n_jobs аналога в madlib.knn нет. Вероятностей madlib.knn не возвращает,
        -- поэтому ROC/PR AUC (в sklearn — по predict_proba) здесь посчитать нельзя, только F1 по метке.
        -- MADlib 2.1: knn(point_source, point_column, point_id, label_column, test_source, test_column, test_id, output, k);
        -- тип задачи определяется типом label (int — классификация), аргумента 'c' больше нет
        t0 := clock_timestamp();
        PERFORM madlib.knn(
            train_arr, 'features', 'id', 'label',
            test_arr, 'features', 'id',
            knn_out, 5
        );
        train_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'train', train_sec, bench_peak_mb());

        -- F1 (KNN возвращает метки, порог не нужен)
        EXECUTE format('
            SELECT
                2.0 * sum(CASE WHEN p.prediction = 1 AND t.label = 1 THEN 1.0 ELSE 0.0 END) /
                NULLIF(
                    sum(CASE WHEN p.prediction = 1 THEN 1.0 ELSE 0.0 END) +
                    sum(CASE WHEN t.label = 1 THEN 1.0 ELSE 0.0 END), 0
                )
            FROM %I p
            JOIN test_norm_%s t USING (id)',
            knn_out, v_sz)
        INTO f1_val;

        UPDATE experiment_metrics
        SET extra = jsonb_build_object('f1', f1_val)
        WHERE run_id = v_run_id AND phase = 'train';

        RAISE NOTICE 'sz=% run=% train=%.3fs F1=%.4f', v_sz, r, train_sec, f1_val;


        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', knn_out);
    END LOOP;


    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', train_arr);
    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', test_arr);   
END $$;

\timing off
