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
    r2_val DOUBLE PRECISION;
    rmse_val DOUBLE PRECISION;
    mape_val DOUBLE PRECISION;
    train_arr TEXT;
    test_arr TEXT;
    knn_out TEXT;
BEGIN
    train_arr := 'knn_reg_train_arr_' || v_sz;
    test_arr  := 'knn_reg_test_arr_' || v_sz;

    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', train_arr);
    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', test_arr);

    EXECUTE format('
        CREATE TABLE %I AS
        SELECT id::integer AS id, spend_next_3m::double precision AS spend_next_3m,
               ARRAY[z_tenure_months, z_monthly_fee, z_avg_gb, z_complaints, z_dropped_calls,
                     z_late_payments, z_contract_type, z_has_bundle, z_competitor_cov,
                     z_noise_1, z_noise_2, z_noise_3, z_noise_4, z_noise_5]::DOUBLE PRECISION[] AS features
        FROM train_norm_%s', train_arr, v_sz);

    EXECUTE format('
        CREATE TABLE %I AS
        SELECT id::integer AS id, spend_next_3m::double precision AS spend_next_3m,
                ARRAY[z_tenure_months, z_monthly_fee, z_avg_gb, z_complaints, z_dropped_calls,
                     z_late_payments, z_contract_type, z_has_bundle, z_competitor_cov,
                     z_noise_1, z_noise_2, z_noise_3, z_noise_4, z_noise_5]::DOUBLE PRECISION[] AS features
        FROM test_norm_%s', test_arr, v_sz);

    FOR r IN 1..v_repeats LOOP
        knn_out := 'pred_knn_reg_' || v_sz || '_r' || r;

        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', knn_out);

        INSERT INTO experiment_runs (pipeline, model, n_rows, n_features, run_no)
        VALUES ('madlib', 'knn_reg', v_sz, 14, r)
        RETURNING run_id INTO v_run_id;

        -- Соответствие sklearn KNeighborsRegressor(n_neighbors=5, algorithm='brute'):
        -- k=5; algorithm='brute' — дефолт MADlib (brute_force); weights='uniform' (дефолт sklearn)
        -- = weighted_avg=FALSE (дефолт MADlib): предсказание — среднее по 5 соседям в обоих случаях;
        -- p=2 — squared_dist_norm2 даёт тот же порядок соседей. n_jobs аналога нет.
        -- MADlib 2.1: knn(..., point_id='id', label_column, ..., k=5); регрессия определяется
        -- тем, что spend_next_3m — double precision. Аргумента 'r' больше нет.
        t0 := clock_timestamp();
        PERFORM madlib.knn(
            train_arr, 'features', 'id', 'spend_next_3m',
            test_arr, 'features', 'id',
            knn_out, 5
        );
        train_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'train', train_sec, bench_peak_mb());

        EXECUTE format('
            SELECT
                1 - sum((fact - pred)^2) / NULLIF(sum((fact - avg_fact)^2), 0),
                sqrt(avg((fact - pred)^2)),
                avg(abs((fact - pred) / NULLIF(fact, 0))) * 100
            FROM (
                SELECT t.spend_next_3m AS fact, p.prediction AS pred,
                       (SELECT avg(spend_next_3m) FROM %I) AS avg_fact
                FROM %I p JOIN %I t USING (id)
            ) sub', test_arr, knn_out, test_arr)
        INTO r2_val, rmse_val, mape_val;

        UPDATE experiment_metrics
        SET extra = jsonb_build_object('r2', r2_val, 'rmse', rmse_val, 'mape', mape_val)
        WHERE run_id = v_run_id AND phase = 'train';

        RAISE NOTICE 'sz=% run=% train=%.3fs R2=%.4f RMSE=%.2f MAPE=%.2f%%',
            v_sz, r, train_sec, r2_val, rmse_val, mape_val;


        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', knn_out);
    END LOOP;


    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', train_arr);
    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', test_arr);
END $$;

\timing off
