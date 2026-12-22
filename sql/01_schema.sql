CREATE TABLE IF NOT EXISTS features_full (
    id              bigint PRIMARY KEY,
    tenure_months   int,             -- Срок обслуживания
    monthly_fee     double precision,-- Ежемесячный платеж
    avg_gb          double precision,-- Трафик
    complaints      int,             -- Жалобы
    dropped_calls   int,             -- Сбросы звонков
    late_payments   int,             -- Просрочки
    contract_type   smallint,        -- Тип контракта (0,1,2)
    region          smallint,        -- Регион (0..7)
    has_bundle      smallint,        -- Пакет услуг (0/1)
    competitor_cov  double precision,-- Покрытие конкурентов
    -- Шумовые признаки (не влияют на таргет, но засоряют пространство для KNN)
    noise_1         double precision,
    noise_2         double precision,
    noise_3         double precision,
    noise_4         double precision,
    noise_5         double precision,
    label           smallint,        -- 0: ушел, 1: остался
    spend_next_3m   double precision,-- Таргет для регрессии
    split           text NOT NULL    -- train/test
);

CREATE TABLE IF NOT EXISTS experiment_runs (
    run_id     bigserial PRIMARY KEY,
    pipeline   text NOT NULL,
    model      text NOT NULL,
    n_rows     bigint NOT NULL,
    n_features int NOT NULL,
    run_no     int NOT NULL,
    started_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS experiment_metrics (
    run_id      bigint REFERENCES experiment_runs(run_id),
    phase       text NOT NULL,
    elapsed_sec double precision NOT NULL,
    peak_mb     double precision,
    extra       jsonb
);