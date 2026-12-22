CREATE OR REPLACE VIEW v_flat_metrics AS
SELECT r.run_id, r.pipeline, r.model, r.n_rows, r.n_features, r.run_no,
       m.phase, m.elapsed_sec, m.peak_mb,
       kv.key AS metric_name,
       kv.value::double precision AS metric_value
FROM experiment_runs r
JOIN experiment_metrics m ON m.run_id = r.run_id
CROSS JOIN LATERAL jsonb_each_text(m.extra) kv
WHERE m.extra IS NOT NULL
  AND jsonb_typeof(m.extra) = 'object'
  AND kv.value ~ '^-?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?$';

-- Одна строка метрик качества на прогон
CREATE OR REPLACE VIEW v_run_quality AS
WITH chosen AS (
    SELECT DISTINCT ON (m.run_id) m.run_id, m.extra
    FROM experiment_metrics m
    JOIN experiment_runs r ON r.run_id = m.run_id
    WHERE m.extra IS NOT NULL AND jsonb_typeof(m.extra) = 'object'
    ORDER BY m.run_id,
             CASE
                 WHEN r.pipeline = 'madlib' AND r.model IN ('knn', 'knn_reg') THEN 0
                 WHEN m.phase = 'score' THEN 0
                 WHEN m.phase = 'train' THEN 1
                 ELSE 2
             END
)
SELECT r.run_id, r.pipeline, r.model, r.n_rows, r.run_no,
       kv.key AS metric_name,
       kv.value::double precision AS metric_value
FROM chosen c
JOIN experiment_runs r ON r.run_id = c.run_id
CROSS JOIN LATERAL jsonb_each_text(c.extra) kv
WHERE kv.value ~ '^-?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?$';

-- Качество: медиана и квантили Q1/Q3 по всем повторам.
CREATE OR REPLACE VIEW v_agg_quality AS
SELECT pipeline, model, n_rows, metric_name,
       count(*) AS n_runs,
       percentile_cont(0.25) WITHIN GROUP (ORDER BY metric_value) AS q1,
       percentile_cont(0.50) WITHIN GROUP (ORDER BY metric_value) AS median,
       percentile_cont(0.75) WITHIN GROUP (ORDER BY metric_value) AS q3
FROM v_run_quality
GROUP BY pipeline, model, n_rows, metric_name;

-- Время и память по фазам, раздельно холодный (run_no=1) и тёплый старт.
-- Статистика: медиана и Q1/Q3. Для cold обычно n=1 (Q1 = медиана = Q3 = значение).
CREATE OR REPLACE VIEW v_agg_time_memory AS
SELECT r.pipeline, r.model, r.n_rows, m.phase,
       CASE WHEN r.run_no = 1 THEN 'cold' ELSE 'warm' END AS start_kind,
       count(*) AS n_runs,
       percentile_cont(0.25) WITHIN GROUP (ORDER BY m.elapsed_sec) AS q1_elapsed_sec,
       percentile_cont(0.50) WITHIN GROUP (ORDER BY m.elapsed_sec) AS median_elapsed_sec,
       percentile_cont(0.75) WITHIN GROUP (ORDER BY m.elapsed_sec) AS q3_elapsed_sec,
       percentile_cont(0.25) WITHIN GROUP (ORDER BY m.peak_mb) AS q1_peak_mb,
       percentile_cont(0.50) WITHIN GROUP (ORDER BY m.peak_mb) AS median_peak_mb,
       percentile_cont(0.75) WITHIN GROUP (ORDER BY m.peak_mb) AS q3_peak_mb
FROM experiment_runs r
JOIN experiment_metrics m ON m.run_id = r.run_id
WHERE r.pipeline IN ('sklearn', 'madlib')
GROUP BY r.pipeline, r.model, r.n_rows, m.phase,
         CASE WHEN r.run_no = 1 THEN 'cold' ELSE 'warm' END;

-- Время прогона в двух вариантах:
--   total_sec_incl_extract — end-to-end по всем фазам записи (у MADlib extract отсутствует);
--   total_sec_excl_extract — только train+score (compute-only; у MADlib knn train уже
--   включает predict, поэтому для knn сопоставим с суммой train+score у sklearn).
-- extract_sec — вклад фазы extract (у MADlib NULL: фазы нет).
CREATE OR REPLACE VIEW v_run_totals AS
SELECT r.run_id, r.pipeline, r.model, r.n_rows, r.run_no,
       CASE WHEN r.run_no = 1 THEN 'cold' ELSE 'warm' END AS start_kind,
       sum(m.elapsed_sec) FILTER (WHERE m.phase <> 'extract') AS total_sec_excl_extract,
       sum(m.elapsed_sec) AS total_sec_incl_extract,
       sum(m.elapsed_sec) FILTER (WHERE m.phase = 'extract') AS extract_sec,
       max(m.peak_mb) AS peak_mb
FROM experiment_runs r
JOIN experiment_metrics m ON m.run_id = r.run_id
WHERE r.pipeline IN ('sklearn', 'madlib')
GROUP BY r.run_id, r.pipeline, r.model, r.n_rows, r.run_no;

-- Итоги по прогону: медианы и Q1/Q3 отдельно для холодного и тёплого старта.
CREATE OR REPLACE VIEW v_agg_total_time AS
SELECT pipeline, model, n_rows, start_kind,
       count(*) AS n_runs,
       percentile_cont(0.25) WITHIN GROUP (ORDER BY total_sec_excl_extract) AS q1_total_sec_excl_extract,
       percentile_cont(0.50) WITHIN GROUP (ORDER BY total_sec_excl_extract) AS median_total_sec_excl_extract,
       percentile_cont(0.75) WITHIN GROUP (ORDER BY total_sec_excl_extract) AS q3_total_sec_excl_extract,
       percentile_cont(0.25) WITHIN GROUP (ORDER BY total_sec_incl_extract) AS q1_total_sec_incl_extract,
       percentile_cont(0.50) WITHIN GROUP (ORDER BY total_sec_incl_extract) AS median_total_sec_incl_extract,
       percentile_cont(0.75) WITHIN GROUP (ORDER BY total_sec_incl_extract) AS q3_total_sec_incl_extract,
       percentile_cont(0.25) WITHIN GROUP (ORDER BY extract_sec) AS q1_extract_sec,
       percentile_cont(0.50) WITHIN GROUP (ORDER BY extract_sec) AS median_extract_sec,
       percentile_cont(0.75) WITHIN GROUP (ORDER BY extract_sec) AS q3_extract_sec,
       percentile_cont(0.25) WITHIN GROUP (ORDER BY peak_mb) AS q1_peak_mb,
       percentile_cont(0.50) WITHIN GROUP (ORDER BY peak_mb) AS median_peak_mb,
       percentile_cont(0.75) WITHIN GROUP (ORDER BY peak_mb) AS q3_peak_mb
FROM v_run_totals
GROUP BY pipeline, model, n_rows, start_kind;

CREATE OR REPLACE VIEW v_coverage AS
WITH models(model) AS (
    VALUES ('logreg'), ('linreg'), ('elasticnet'), ('svm'), ('svm_reg'),
           ('rf_clf'), ('rf_reg'), ('knn'), ('knn_reg')
),
sizes(n_rows) AS (
    VALUES (10000), (100000), (1000000), (2000000), (3000000)
),
pipelines(pipeline) AS (
    VALUES ('sklearn'), ('madlib')
)
SELECT p.pipeline, m.model, s.n_rows,
       count(r.run_id) AS n_runs_present,
       count(DISTINCT r.run_no) AS n_run_no_present,
       CASE
           WHEN count(DISTINCT r.run_no) >= 5 THEN 'complete'
           WHEN count(r.run_id) = 0 THEN 'missing'
           ELSE 'partial'
       END AS status
FROM pipelines p
CROSS JOIN models m
CROSS JOIN sizes s
LEFT JOIN experiment_runs r
       ON r.pipeline = p.pipeline AND r.model = m.model AND r.n_rows = s.n_rows
GROUP BY p.pipeline, m.model, s.n_rows;

-- Парное сравнение качества по медианам (только где есть обе архитектуры).
CREATE OR REPLACE VIEW v_compare_quality AS
SELECT sk.model, sk.n_rows, sk.metric_name,
       sk.median AS sklearn_median, sk.q1 AS sklearn_q1, sk.q3 AS sklearn_q3,
       sk.n_runs AS sklearn_n,
       mad.median AS madlib_median, mad.q1 AS madlib_q1, mad.q3 AS madlib_q3,
       mad.n_runs AS madlib_n,
       mad.median - sk.median AS delta_mad_minus_sk,
       CASE WHEN sk.median <> 0 THEN (mad.median - sk.median) / abs(sk.median) END AS rel_delta
FROM v_agg_quality sk
JOIN v_agg_quality mad
  ON mad.model = sk.model AND mad.n_rows = sk.n_rows AND mad.metric_name = sk.metric_name
WHERE sk.pipeline = 'sklearn' AND mad.pipeline = 'madlib';

-- Парное сравнение времени прогона по медианам, отдельно cold/warm:
CREATE OR REPLACE VIEW v_compare_total_time AS
SELECT sk.model, sk.n_rows, sk.start_kind,
       sk.median_total_sec_excl_extract AS sklearn_median_total_sec_excl_extract,
       mad.median_total_sec_excl_extract AS madlib_median_total_sec_excl_extract,
       sk.median_total_sec_excl_extract / NULLIF(mad.median_total_sec_excl_extract, 0) AS speedup_excl_extract,
       sk.median_total_sec_incl_extract AS sklearn_median_total_sec_incl_extract,
       mad.median_total_sec_incl_extract AS madlib_median_total_sec_incl_extract,
       sk.median_total_sec_incl_extract / NULLIF(mad.median_total_sec_incl_extract, 0) AS speedup_incl_extract,
       sk.median_extract_sec AS sklearn_median_extract_sec,
       coalesce(mad.median_extract_sec, 0) AS madlib_median_extract_sec,
       sk.median_peak_mb AS sklearn_median_peak_mb,
       mad.median_peak_mb AS madlib_median_peak_mb
FROM v_agg_total_time sk
JOIN v_agg_total_time mad
  ON mad.model = sk.model AND mad.n_rows = sk.n_rows AND mad.start_kind = sk.start_kind
WHERE sk.pipeline = 'sklearn' AND mad.pipeline = 'madlib';

-- Парное сравнение по фазам train/score по медианам
CREATE OR REPLACE VIEW v_compare_phase_time AS
SELECT sk.model, sk.n_rows, sk.phase, sk.start_kind,
       sk.median_elapsed_sec AS sklearn_median_elapsed_sec,
       mad.median_elapsed_sec AS madlib_median_elapsed_sec,
       sk.median_elapsed_sec / NULLIF(mad.median_elapsed_sec, 0) AS speedup_sk_over_mad
FROM v_agg_time_memory sk
JOIN v_agg_time_memory mad
  ON mad.model = sk.model AND mad.n_rows = sk.n_rows AND mad.phase = sk.phase
 AND mad.start_kind = sk.start_kind
WHERE sk.pipeline = 'sklearn' AND mad.pipeline = 'madlib'
  AND sk.phase IN ('train', 'score');
