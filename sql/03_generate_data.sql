TRUNCATE TABLE features_full;

INSERT INTO features_full (
    id, tenure_months, monthly_fee, avg_gb, complaints, dropped_calls,
    late_payments, contract_type, region, has_bundle, competitor_cov,
    noise_1, noise_2, noise_3, noise_4, noise_5,
    label, spend_next_3m, split
)
SELECT
    i,
    (u(i,1)*48)::int + 1 AS tenure_months,
    u(i,2)*1500 + 200 AS monthly_fee,
    u(i,3)*50 AS avg_gb,
    (u(i,4)*10)::int AS complaints,
    (u(i,5)*20)::int AS dropped_calls,
    (u(i,6)*5)::int AS late_payments,
    (u(i,7)*3)::int AS contract_type,
    (u(i,8)*8)::int AS region,
    (u(i,9)>0.5)::int AS has_bundle,
    u(i,10) AS competitor_cov,
    
    -- Шум (просто случайные числа)
    u(i,11), u(i,12), u(i,13), u(i,14), u(i,15),
    
    -- Целевая переменная (КЛАССИФИКАЦИЯ)
    -- Формула: Линейная часть + Нелинейное взаимодействие + Шум
    CASE WHEN u(i,99) < 1/(1+exp(-(
        -6.3 
        - 0.045*((u(i,1)*48)::int+1)
        + 0.0002*(u(i,2)*1500+200)
        + 0.55*(u(i,4)*10)::int
        + 0.30*(u(i,5)*20)::int
        -- НЕЛИНЕЙНОСТЬ: Резкий скачок оттока для новых клиентов с дорогим тарифом
        + 1.5 * CASE WHEN ((u(i,1)*48)::int+1) < 12 AND (u(i,2)*1500+200) > 1000 THEN 1 ELSE 0 END
        -- Нелинейность 2: Синусоидальная зависимость от жалоб (имитация сложного порога)
        + 0.4 * sin((u(i,4)*10)::int)
    ))) THEN 1 ELSE 0 END AS label,
    
    -- Целевая переменная (РЕГРЕССИЯ)
    3*(u(i,2)*1500+200) 
    + 120*((u(i,9)>0.5)::int)
    - 40*(u(i,4)*10)::int
    + 25*sqrt(-2*ln(greatest(u(i,50),1e-12)))*cos(2*pi()*u(i,51)) AS spend_next_3m,
    
    CASE WHEN abs(hashtext(i::text)) % 100 < 80 THEN 'train' ELSE 'test' END AS split

FROM generate_series(1, :total) AS i;

ANALYZE features_full;