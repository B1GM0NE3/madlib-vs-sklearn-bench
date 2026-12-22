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
    auc_val DOUBLE PRECISION;
    pr_auc_val DOUBLE PRECISION;
    f1_val DOUBLE PRECISION;
    model_tbl TEXT;
    pred_tbl TEXT;
    auc_tbl TEXT;
    prob_col TEXT;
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
        model_tbl   := 'rf_clf_model_' || v_sz || '_r' || r;
        pred_tbl    := 'pred_rf_clf_' || v_sz || '_r' || r;
        auc_tbl     := 'auc_rf_clf_' || v_sz || '_r' || r;

        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', pred_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', auc_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl || '_summary');
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl || '_group');

        INSERT INTO experiment_runs (pipeline, model, n_rows, n_features, run_no)
        VALUES ('madlib', 'rf_clf', v_sz, 14, r)
        RETURNING run_id INTO v_run_id;

        -- 1. Обучение
        -- Соответствие sklearn RandomForestClassifier(n_estimators=30, max_depth=10, min_samples_leaf=1,
        --   random_state=42, n_jobs=4; дефолты min_samples_split=2, max_features='sqrt'):
        -- num_trees=30, max_tree_depth=10, min_bucket=1 (=min_samples_leaf), min_split=2 (=min_samples_split);
        -- num_random_features=NULL — дефолт MADlib sqrt(n) (= sklearn 'sqrt');
        -- num_splits=20 — дефолт MADlib (sklearn пороги не биннирует — ближайший аналог);
        -- random_state и n_jobs аналога в forest_train нет.
        t0 := clock_timestamp();
        PERFORM madlib.forest_train(
            train_raw, model_tbl, 'id', 'label',
            'tenure_months, monthly_fee, avg_gb, complaints, dropped_calls,
             late_payments, contract_type, has_bundle, competitor_cov,
             noise_1, noise_2, noise_3, noise_4, noise_5',
            NULL, NULL,
            30::integer, NULL::integer, FALSE::boolean, 1::integer,
            10::integer, 2::integer, 1::integer, 20::integer
        );
        train_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'train', train_sec, bench_peak_mb());

        -- 2. Скоринг и метрики
        t0 := clock_timestamp();
        PERFORM madlib.forest_predict(
            model_tbl, test_raw, pred_tbl, 'prob'
        );
        score_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'score', score_sec, bench_peak_mb());

        -- Имя столбца вероятности
        EXECUTE format('
            SELECT column_name FROM information_schema.columns
            WHERE table_name = %L AND column_name = ''estimated_prob_1''
            LIMIT 1', pred_tbl) INTO prob_col;
        IF prob_col IS NULL THEN RAISE EXCEPTION 'Не найдена колонка estimated_prob_1 в таблице % (проверьте фактический вывод forest_predict)', pred_tbl; END IF;

        -- Приводим таблицу предсказаний к виду (id, fact, prob) для area_under_roc:
        -- forest_predict с output_type='prob' даёт estimated_prob_0/1 — копируем нужную в prob,
        -- чтобы PR-AUC/F1 ниже могли работать с буквальным именем prob (как в logreg)
        EXECUTE format('ALTER TABLE %I ADD COLUMN IF NOT EXISTS fact INT', pred_tbl);
        EXECUTE format('ALTER TABLE %I ADD COLUMN IF NOT EXISTS prob DOUBLE PRECISION', pred_tbl);
        EXECUTE format('UPDATE %I SET prob = %I', pred_tbl, prob_col);
        EXECUTE format('
            UPDATE %I p SET fact = t.label
            FROM %I t WHERE p.id = t.id', pred_tbl, test_raw);

        -- ROC-AUC
        -- Порядок аргументов MADlib: (prediction_col, observed_col)
        PERFORM madlib.area_under_roc(pred_tbl, auc_tbl, 'prob', 'fact');
        EXECUTE format('SELECT area_under_roc FROM %I', auc_tbl) INTO auc_val;

        -- PR-AUC в виде average precision, включая первую точку (см. logreg)
        EXECUTE format('
            WITH ranked AS (
                SELECT fact, prob,
                       ROW_NUMBER() OVER (ORDER BY prob DESC) AS rn,
                       SUM(CASE WHEN fact = 1 THEN 1 ELSE 0 END) OVER () AS total_pos
                FROM %I
            ),
            precision_recall AS (
                SELECT rn,
                       SUM(CASE WHEN fact = 1 THEN 1 ELSE 0 END) OVER (ORDER BY rn) / rn::float AS precision,
                       SUM(CASE WHEN fact = 1 THEN 1 ELSE 0 END) OVER (ORDER BY rn) / NULLIF(total_pos, 0)::float AS recall
                FROM ranked
            ),
            with_delta AS (
                SELECT precision,
                       recall - LAG(recall, 1, 0) OVER (ORDER BY rn) AS delta_recall
                FROM precision_recall
            )
            SELECT SUM(precision * delta_recall) FROM with_delta', pred_tbl) INTO pr_auc_val;

        -- F1 по порогу 0.5 напрямую из pred-таблицы (см. logreg про confusion_matrix)
        EXECUTE format('
            SELECT 2.0 * tp / NULLIF(2.0 * tp + fp + fn, 0)
            FROM (
                SELECT
                    sum(CASE WHEN fact = 1 AND prob > 0.5 THEN 1 ELSE 0 END) AS tp,
                    sum(CASE WHEN fact = 0 AND prob > 0.5 THEN 1 ELSE 0 END) AS fp,
                    sum(CASE WHEN fact = 1 AND prob <= 0.5 THEN 1 ELSE 0 END) AS fn
                FROM %I
            ) s', pred_tbl) INTO f1_val;

        UPDATE experiment_metrics
        SET extra = jsonb_build_object('roc_auc', auc_val, 'pr_auc', pr_auc_val, 'f1', f1_val)
        WHERE run_id = v_run_id AND phase = 'score';

        RAISE NOTICE 'sz=% run=% train=%.3fs score=%.3fs AUC=%.4f PR-AUC=%.4f F1=%.4f',
            v_sz, r, train_sec, score_sec, auc_val, pr_auc_val, f1_val;

        
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', pred_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', auc_tbl);        
    END LOOP;

    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', train_raw);
    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', test_raw);
END $$;

\timing off
