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
    train_bool TEXT;
BEGIN
    -- MADlib logregr внутри делает (label)::boolean, а каста smallint->boolean в PostgreSQL нет.
    -- Плюс dep-выражение вида '(label = 1)' привело к нативному крэшу MADlib
    -- (free(): invalid size, SIGABRT): видимо, на этапе опроса метаданных колонки.
    -- Поэтому train-таблица с настоящей boolean-колонкой; test/pred (fact boolean) не меняются.
    train_bool := 'logreg_train_' || v_sz;
    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', train_bool);
    EXECUTE format('
        CREATE TABLE %I AS
        SELECT id, (label = 1) AS label,
               z_tenure_months, z_monthly_fee, z_avg_gb, z_complaints, z_dropped_calls,
               z_late_payments, z_contract_type, z_has_bundle, z_competitor_cov,
               z_noise_1, z_noise_2, z_noise_3, z_noise_4, z_noise_5
        FROM train_norm_%s', train_bool, v_sz);

    FOR r IN 1..v_repeats LOOP
        model_tbl := 'logreg_model_' || v_sz || '_r' || r;
        pred_tbl  := 'pred_logreg_' || v_sz || '_r' || r;
        auc_tbl   := 'auc_logreg_' || v_sz || '_r' || r;

        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', pred_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', auc_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', model_tbl || '_summary');

        INSERT INTO experiment_runs (pipeline, model, n_rows, n_features, run_no)
        VALUES ('madlib', 'logreg', v_sz, 14, r)
        RETURNING run_id INTO v_run_id;

        -- 1. Обучение
        -- Соответствие sklearn LogisticRegression(max_iter=30, solver='newton-cg', tol=1e-6):
        -- max_iter=30 и tolerance=1e-6 совпадают 1-в-1; 'newton' — ближайший аналог newton-cg
        -- (точный метод Ньютона вместо ньютоновского с CG-подрешениями; оптимум выпуклой задачи тот же).
        -- ВАЖНО: штраф l2 с C=1.0 (дефолт sklearn, в dict не указан явно) в madlib.logregr_train
        -- не поддерживается — здесь нерегуляризованная MLE, полностью повторить sklearn нельзя.
        -- Метка — настоящая boolean-колонка из staging logreg_train_<sz> (см. выше): dep-выражение
        -- MADlib роняет нативным крэшем, а smallint без каста даёт CannotCoerce.
        t0 := clock_timestamp();
        PERFORM madlib.logregr_train(
            train_bool, model_tbl, 'label',
            'ARRAY[1, z_tenure_months, z_monthly_fee, z_avg_gb, z_complaints,
                   z_dropped_calls, z_late_payments, z_contract_type, z_has_bundle,
                   z_competitor_cov, z_noise_1, z_noise_2, z_noise_3, z_noise_4, z_noise_5]',
            NULL, 30, 'newton', 1e-6);
        train_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'train', train_sec, bench_peak_mb());

        -- 2. Скоринг и метрики
        t0 := clock_timestamp();
        EXECUTE format('
            CREATE TABLE %I AS
            SELECT t.id, (t.label = 1) AS fact,
                   madlib.logregr_predict_prob(m.coef,
                       ARRAY[1, t.z_tenure_months, t.z_monthly_fee, t.z_avg_gb, t.z_complaints,
                             t.z_dropped_calls, t.z_late_payments, t.z_contract_type, t.z_has_bundle,
                             t.z_competitor_cov, t.z_noise_1, t.z_noise_2, t.z_noise_3, t.z_noise_4, t.z_noise_5]) AS prob
            FROM test_norm_%s t, %I m', pred_tbl, v_sz, model_tbl);
        score_sec := extract(epoch from clock_timestamp() - t0);

        INSERT INTO experiment_metrics (run_id, phase, elapsed_sec, peak_mb)
        VALUES (v_run_id, 'score', score_sec, bench_peak_mb());

        -- ROC-AUC
        -- Порядок аргументов MADlib: (prediction_col, observed_col)
        PERFORM madlib.area_under_roc(pred_tbl, auc_tbl, 'prob', 'fact');
        EXECUTE format('SELECT area_under_roc FROM %I', auc_tbl) INTO auc_val;

        -- PR-AUC в виде average precision (шаговая аппроксимация): суммируем все точки,
        -- включая первую. Исходная версия с WHERE rn > 1 отрезала первый сегмент кривой.
        EXECUTE format('
            WITH ranked AS (
                SELECT fact, prob,
                       ROW_NUMBER() OVER (ORDER BY prob DESC) AS rn,
                       SUM(CASE WHEN fact THEN 1 ELSE 0 END) OVER () AS total_pos
                FROM %I
            ),
            precision_recall AS (
                SELECT rn,
                       SUM(CASE WHEN fact THEN 1 ELSE 0 END) OVER (ORDER BY rn) / rn::float AS precision,
                       SUM(CASE WHEN fact THEN 1 ELSE 0 END) OVER (ORDER BY rn) / NULLIF(total_pos, 0)::float AS recall
                FROM ranked
            ),
            with_delta AS (
                SELECT precision,
                       recall - LAG(recall, 1, 0) OVER (ORDER BY rn) AS delta_recall
                FROM precision_recall
            )
            SELECT SUM(precision * delta_recall) FROM with_delta', pred_tbl) INTO pr_auc_val;

        -- F1 по порогу 0.5 напрямую из pred-таблицы.
        -- madlib.confusion_matrix в 2.1 возвращает (row_id, class, confusion_arr)
        EXECUTE format('
            SELECT 2.0 * tp / NULLIF(2.0 * tp + fp + fn, 0)
            FROM (
                SELECT
                    sum(CASE WHEN fact AND prob > 0.5 THEN 1 ELSE 0 END) AS tp,
                    sum(CASE WHEN NOT fact AND prob > 0.5 THEN 1 ELSE 0 END) AS fp,
                    sum(CASE WHEN fact AND prob <= 0.5 THEN 1 ELSE 0 END) AS fn
                FROM %I
            ) s', pred_tbl) INTO f1_val;

        UPDATE experiment_metrics SET extra = jsonb_build_object('roc_auc', auc_val, 'pr_auc', pr_auc_val, 'f1', f1_val)
        WHERE run_id = v_run_id AND phase = 'score';

        RAISE NOTICE 'sz=% run=% train=%.3fs score=%.3fs AUC=%.4f PR-AUC=%.4f F1=%.4f', v_sz, r, train_sec, score_sec, auc_val, pr_auc_val, f1_val;


        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', pred_tbl);
        EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', auc_tbl);
    END LOOP;


    EXECUTE format('DROP TABLE IF EXISTS %I CASCADE', train_bool);
END $$;

\timing off
