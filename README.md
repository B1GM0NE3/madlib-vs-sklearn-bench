# MADlib vs scikit-learn — сравнение in-database и внешнего обучения моделей

[![build-madlib-image](https://github.com/B1GM0NE3/madlib-vs-sklearn-bench/actions/workflows/ci.yml/badge.svg)](https://github.com/B1GM0NE3/madlib-vs-sklearn-bench/actions/workflows/ci.yml)

Сравнение двух архитектур обучения моделей машинного обучения на одних и тех же табличных данных:

- **in-database**: Apache MADlib 2.1.0 внутри PostgreSQL 15 (SQL-пайплайны `sql/pipeline_madlib_*.sql`), данные из базы не выгружаются;
- **external**: Python-пайплайн на scikit-learn (`bench/run_bench.py`), который читает те же таблицы из той же базы в pandas.

Сравнение ведётся на синтетическом датасете до 3 млн строк для 9 моделей (классификация и регрессия), пяти размеров выборки и пяти повторов. Время по фазам (extract / train / score), метрики качества и пик памяти каждого прогона записываются в таблицы `experiment_runs` / `experiment_metrics`, агрегаты считаются SQL-представлениями, графики строит `visualize.py`.

> MADlib 2.1.0 — последний релиз проекта (август 2023); в 2026 году Apache перевёл MADlib в Attic (статус *retired*). Поэтому стенд собирает расширение из исходников и пинит версии: PostgreSQL 15.20 + MADlib 2.1.0.

## Быстрый старт

```bash
git clone https://github.com/B1GM0NE3/madlib-vs-sklearn-bench.git
cd madlib-vs-sklearn-bench

cp .env.example .env
./setup.sh                     # поднять PostgreSQL+MADlib и установить расширение

# схема, генератор, функция пика памяти, генерация данных, срезы
docker compose exec -T db psql -U postgres -d mlbench -v ON_ERROR_STOP=1 -f /sql/01_schema.sql
docker compose exec -T db psql -U postgres -d mlbench -v ON_ERROR_STOP=1 -f /sql/02_functions.sql
docker compose exec -T db psql -U postgres -d mlbench -v ON_ERROR_STOP=1 -f /sql/04_bench_peak.sql
docker compose exec -T db psql -U postgres -d mlbench -v ON_ERROR_STOP=1 -v total=3000000 -f /sql/03_generate_data.sql
docker compose exec -T db psql -U postgres -d mlbench -v ON_ERROR_STOP=1 -f /sql/05_make_subsets.sql

./run_all_madlib.sh            # MADlib: все модели × размеры (нормализация — автоматически)
docker compose run --rm bench python run_bench.py   # scikit-learn: все модели × размеры

# аналитика, экспорт CSV, графики
docker compose exec -T db psql -U postgres -d mlbench -v ON_ERROR_STOP=1 -f /sql/06_analytics.sql
mkdir -p csv figures
for pair in \
  "v_coverage:analytics_coverage.csv" \
  "v_agg_quality:analytics_quality_agg.csv" \
  "v_agg_time_memory:analytics_time_agg.csv" \
  "v_agg_total_time:analytics_total_agg.csv" \
  "v_compare_total_time:analytics_compare_total_time.csv"; do
  view="${pair%%:*}"; file="${pair##*:}"
  docker compose exec -T db psql -U postgres -d mlbench -v ON_ERROR_STOP=1 \
    -c "COPY ${view} TO STDOUT WITH (FORMAT csv, HEADER true)" > "csv/${file}"
done

pip install -r requirements.txt   # только matplotlib, нужен Python на хосте
python visualize.py --views-dir csv --out-dir figures
```

Итог: в `figures/` появятся `fig1_coverage`, `fig2_quality_classif`, `fig3_quality_regression`, `fig4_time_by_phase`, `fig5_total_time_extract`, `fig6_speedup`, `fig7_memory_peak` — каждый в PNG (300 dpi) и PDF.

Полный прогон (генерация 3 млн строк + обе реализации + 5 повторов) занимает часы; случайный лес и KNN в MADlib на больших размерах — десятки минут и более на один повтор. Для проверки окружения достаточно шагов `setup.sh` и запроса `SELECT madlib.version();` (должно напечатать `2.1.0`).

## Требования

- Docker с Docker Compose v2 (Linux/macOS; на Windows — WSL2 или Git Bash: скрипты `setup.sh` и `run_all_madlib.sh` написаны на bash, в `run_all_madlib.sh` уже выставлен `MSYS_NO_PATHCONV=1` для Git Bash);
- свободный порт **5434** на хосте (PostgreSQL контейнера опубликован как `5434:5432`);
- несколько гигабайт свободного места: том `pgdata` хранит исходную таблицу на 3 млн строк, срезы `train_<n>/test_<n>` пяти размеров и их нормализованные копии `*_norm_<n>`;
- Python 3 на хосте — только для `visualize.py` (`matplotlib>=3.8` из `requirements.txt`). Для `bench` Python не нужен: он работает в контейнере.

Оба контейнера ограничены `mem_limit: 4g` — это часть методики: реализации сравниваются при равных потолках памяти.

## Окружение и установка MADlib

Сервис `db` использует готовый образ
`ghcr.io/b1gm0ne3/madlib-vs-sklearn-bench/madlib-pg15:${MADLIB_VERSION}` (`MADLIB_VERSION=2.1.0` из `.env`), собранный `docker/Dockerfile`. Если образ недоступен, его можно собрать локально с тем же тегом:

```bash
docker build -f docker/Dockerfile -t ghcr.io/b1gm0ne3/madlib-vs-sklearn-bench/madlib-pg15:2.1.0 .
```

Сборка двухстадийная: стадия `builder` компилирует MADlib 2.1.0 из исходников с archive.apache.org под PostgreSQL 15.20 (Debian bookworm); runtime-стадия содержит только PostgreSQL, `plpython3u`, клиент и runtime-библиотеки Boost. Перед компиляцией Dockerfile автоматически добавляет `#include <array>` в файлы MADlib, использующие `std::array`, — без этого MADlib 2.1.0 не собирается современным GCC 12/libstdc++.

Установка расширения в базу выполняется скриптом `docker/init-madlib.sh` (вызывается из `setup.sh` внутри контейнера `db`):

1. создаёт расширения `plpython3u` и `pg_stat_statements`;
2. выполняет `madpack install -s madlib -p postgres` (пропускает, если схема `madlib` уже есть);
3. печатает версию: `SELECT madlib.version();`

Проверка после установки:

```bash
docker compose ps
docker compose exec db psql -U postgres -d mlbench -c "SELECT madlib.version();"
```

CI (`.github/workflows/ci.yml`) при push в `docker/**` собирает образ, поднимает базу, устанавливает MADlib, обучает демо-модель и только после этого публикует образ в GHCR/Docker Hub. Ручной запуск workflow (`verify-image`) дополнительно проверяет опубликованный образ на float8-данных.

> **Учётные данные.** Значения по умолчанию — `postgres / postgres / mlbench` (см. `.env.example`). Если меняете их в `.env`, поправьте также захардкоженные в `bench/run_bench.py` (`DB_CONN`, строка подключения в `load_data`) и в `setup.sh`.

## Данные

Генерация (`sql/02_functions.sql` + `sql/03_generate_data.sql`) полностью детерминирована и выполняется внутри PostgreSQL: функция `u(i, k)` возвращает равномерное псевдослучайное число из MD5 строки `i:k`, поэтому датасет воспроизводится бит-в-бит на любой машине.

Таблица `features_full` (3 млн строк при `total=3000000`) содержит:

- 14 модельных признаков: `tenure_months`, `monthly_fee`, `avg_gb`, `complaints`, `dropped_calls`, `late_payments`, `contract_type`, `has_bundle`, `competitor_cov`, `noise_1…noise_5`;
- колонку `region`, которая присутствует в таблице, но **не используется ни в одной модели** (одинаково в обеих реализациях);
- две целевые переменные:
  - `label` — бинарная метка обучаемости: сигмоида от `tenure_months`, `monthly_fee`, `complaints`, `dropped_calls` + нелинейные члены (индикатор «tenure < 12 и fee > 1000», синус от жалоб);
  - `spend_next_3m` — регрессия: `3·monthly_fee + 120·has_bundle − 40·complaints + 25·N(0,1)` (шум получен преобразованием Бокса–Мюллера). Поэтому теоретический пол RMSE регрессии — 25;
- колонку `split`: детерминированное распределение train/test ≈ 80/20 по `hashtext(id)`.

`sql/05_make_subsets.sql` нарезает срезы `train_<n>`/`test_<n>` для `n ∈ {10 тыс., 100 тыс., 1 млн, 2 млн, 3 млн}` (условие `id <= n`, срезы вложены друг в друга). `sql/normalize.sql` для каждого размера считает `avg`/`stddev_pop` только по train и строит `train_norm_<n>`/`test_norm_<n>` с z-колонками — статистики теста в обучение не попадают. В sklearn ту же роль играет `StandardScaler` внутри `Pipeline`. Случайный лес в обеих реализациях обучается на исходных (не нормализованных) признаках.

## Модели

| Модель | Задача | scikit-learn | MADlib |
|---|---|---|---|
| `logreg` | классификация | `LogisticRegression(max_iter=30, solver='newton-cg', tol=1e-6)` | `logregr_train(…, 30, 'newton', 1e-6)` |
| `linreg` | регрессия | `LinearRegression()` | `linregr_train` |
| `elasticnet` | регрессия | `ElasticNet(alpha=1.0, l1_ratio=0.5, max_iter=1000, tol=1e-4)` | `elastic_net_train(…, 'fista', …)` |
| `svm` | классификация | `LinearSVC(C=1.0, max_iter=5000, tol=1e-4, dual=True)` | `svm_classification(…, lambda=0.5/n_train, …)` |
| `svm_reg` | регрессия | `LinearSVR(C=1.0, epsilon=0.1, max_iter=5000, tol=1e-4, dual=True)` | `svm_regression(…)` с предварительной стандартизацией цели |
| `knn` | классификация | `KNeighborsClassifier(n_neighbors=5, algorithm='brute', n_jobs=4)` | `knn(…, k=5)` |
| `knn_reg` | регрессия | `KNeighborsRegressor(n_neighbors=5, algorithm='brute', n_jobs=4)` | `knn(…, k=5)` |
| `rf_clf` | классификация | `RandomForestClassifier(n_estimators=30, max_depth=10, random_state=42, n_jobs=4)` | `forest_train(…, num_trees=30, max_depth=10, num_splits=20, …)` |
| `rf_reg` | регрессия | `RandomForestRegressor(n_estimators=30, max_depth=10, random_state=42, n_jobs=4)` | `forest_train(…, num_trees=30, max_depth=10, num_splits=20, …)` |

Гиперпараметры выровнены насколько позволяет API обеих библиотек, но **не тождественны**: например, L2-штрафа у MADlib `logregr_train` нет, у ElasticNet другой оптимизатор (FISTA вместо coordinate descent), у SVM — primal SGD с hinge-loss вместо dual liblinear, у случайного леса MADlib дискретизирует пороги (`num_splits=20`) и не принимает `random_state`/`n_jobs`. Расхождения по каждой модели зафиксированы комментариями в SQL-скриптах и обсуждаются в курсовой работе (см. «Ограничения» ниже).

## Запуск экспериментов

### MADlib (in-database)

```bash
./run_all_madlib.sh            # все размеры и модели, repeats=5
./run_all_madlib.sh dry-run    # только показать команды, ничего не выполнять
```

Скрипт для каждого размера при необходимости выполняет `normalize.sql`, затем вызывает `pipeline_madlib_<model>.sql`. Перед запуском комбинации он считает уже существующие строки в `experiment_runs` и пропускает готовые (`>= repeats`), поэтому перезапуск после падения не плодит дублей.

Одна комбинация вручную:

```bash
docker compose exec -T db psql -U postgres -d mlbench -v ON_ERROR_STOP=1 \
  -v sz=1000000 -v repeats=5 -f /sql/pipeline_madlib_logreg.sql
```

Перед MADlib-прогонами обязательно применить `sql/04_bench_peak.sql` (функция `bench_peak_mb()`): пайплайны проверяют её наличие и останавливаются с ошибкой, если функции нет.

### scikit-learn (внешний Python)

```bash
docker compose run --rm bench python run_bench.py                  # все модели и размеры
docker compose run --rm bench python run_bench.py --model svm      # одна модель, все размеры
```

`run_bench.py` читает срезы из базы (`pd.read_sql`), обучает Pipeline (`StandardScaler` + модель; у случайного леса scaler нет), считает метрики и пишет результаты в те же таблицы, что и MADlib-ветка. В отличие от `run_all_madlib.sh` защиты от повторного запуска нет: каждый старт добавляет новые строки в `experiment_runs` — для чистого замера начинайте с чистой БД (или учитывайте накопленные повторы при анализе).

## Хранение результатов и аналитика

- `experiment_runs`: `run_id, pipeline, model, n_rows, n_features (=14), run_no, started_at` — одна строка на прогон. У sklearn `started_at` — время записи результата (строка вставляется после обучения), поэтому для анализа времени он не используется.
- `experiment_metrics`: `run_id, phase (extract|train|score), elapsed_sec, peak_mb, extra (jsonb)`. В `extra` лежат метрики качества конкретной модели (`f1`, `roc_auc`, `pr_auc`, `accuracy`, `r2`, `rmse`, `mape` — в зависимости от модели). У sklearn один и тот же `extra` дублируется во все три фазы, у MADlib пишется в фазу `score` (у KNN — в `train`, потому что отдельной фазы score у MADlib-KNN нет: `madlib.knn` сразу находит соседей и предсказывает).

`sql/06_analytics.sql` создаёт представления:

| Представление | Содержимое |
|---|---|
| `v_flat_metrics`, `v_run_quality` | плоские метрики качества по прогонам (разворачивание jsonb) |
| `v_agg_quality` | медиана/Q1/Q3 качества по pipeline × model × n × метрика |
| `v_agg_time_memory` | медиана/Q1/Q3 времени и памяти по фазам, cold/warm раздельно |
| `v_run_totals`, `v_agg_total_time` | итоги прогона с extract и без extract; медианы по cold/warm |
| `v_coverage` | полнота матрицы pipeline × model × размер |
| `v_compare_quality`, `v_compare_total_time`, `v_compare_phase_time` | парные сравнения sklearn против MADlib (дельты качества, speedup) |

Экспорт представлений в CSV — командами `COPY … TO STDOUT` из «Быстрого старта» выше. `visualize.py` читает пять файлов: `analytics_coverage.csv`, `analytics_quality_agg.csv`, `analytics_time_agg.csv`, `analytics_total_agg.csv`, `analytics_compare_total_time.csv`. Папки `csv/` и `figures/` в `.gitignore` — артефакты локальные и в репозиторий не коммитятся, как и `.env`.

## Методика сравнения

- **Фазы времени.** `extract` — только у sklearn (чтение `train_<n>`/`test_<n>` в pandas; измеряется один раз на размер и записывается константой во все прогоны этого размера). `train` — обучение (`fit` / `*_train`), `score` — только построение предсказаний; расчёт метрик в `score` не входит ни в одной реализации.
- **Итоги.** Полное время считается дважды: end-to-end (с extract) и compute-only (без extract). Ускорение: `speedup = t_sklearn / t_MADlib`; `> 1` — MADlib быстрее, `< 1` — быстрее sklearn.
- **Cold/warm.** Повтор `run_no = 1` — «холодный» старт (по одному наблюдению, n=1): хранится отдельно (`start_kind='cold'`) и в графики не попадает. Основные выводы — по тёплым повторам (`run_no > 1`), медианы и квартили Q1–Q3.
- **Качество.** Классификация: F1, ROC-AUC, PR-AUC (average precision), у SVM также accuracy (ROC-AUC для SVM по протоколу не считается; у MADlib-KNN ROC/PR-AUC не считаются, потому что `madlib.knn` возвращает метку, а не вероятность). Регрессия: R², RMSE, MAPE.
- **Память.** `peak_mb` у sklearn — пик RSS Python-процесса (`resource.getrusage().ru_maxrss`), у MADlib — пик RSS backend-процесса PostgreSQL (PL/Python-функция `bench_peak_mb()`). Это разные процессы и методики (shared buffers СУБД и кэш ОС в MADlib-цифру не входят), поэтому абсолютные значения между архитектурами напрямую не сравниваются — информативна только динамика внутри каждой реализации.

## Результаты (кратко)

По итогам полного замера автора (380 выполненных прогонов из 450 запланированных):

- Качество линейных моделей и ElasticNet совпало между реализациями практически до машинной точности там, где совпадают целевые функции; SVM-регрессия после стандартизации цели в MADlib сопоставима по качеству.
- MADlib быстрее sklearn по compute-only только в SVM-классификации на больших размерах (speedup до ≈13 на 3 млн с extract и без), но там же зафиксирована потеря accuracy ≈0.06 относительно sklearn и необъяснённая без логов итераций аномалия времени на 2 млн — это другая модель (SGD + hinge), а не «та же, только быстрее».
- ElasticNet, SVM-регрессия, случайный лес и KNN в одноузловом MADlib на этих размерах по времени проигрывают sklearn на порядки; end-to-end для лёгких линейных моделей на больших размерах выигрыш MADlib даёт только учтённый extract (на 3 млн — 38.3 с против секунд собственного обучения).
- Матрица MADlib неполна: `rf_clf` нет на 2 и 3 млн, `rf_reg` — только на 10/100 тыс., `knn` — только на 10 тыс., `knn_reg` — данных нет. Отсутствующие комбинации на графиках не дорисовываются.

Подробный разбор — в курсовой работе, которой посвящён этот репозиторий.

## Структура репозитория

```text
.
├── docker-compose.yml       # сервисы db (PostgreSQL 15 + MADlib) и bench (Python/sklearn)
├── .env.example             # MADLIB_VERSION=2.1.0, PGUSER/PGPASSWORD/PGDATABASE
├── setup.sh                 # поднять db, дождаться готовности, установить MADlib
├── run_all_madlib.sh        # последовательный разгон MADlib: размер → normalize → модели
├── docker/
│   ├── Dockerfile           # двухстадийная сборка MADlib 2.1.0 из исходников под PostgreSQL 15
│   └── init-madlib.sh       # madpack install в схему madlib, проверка версии
├── bench/
│   ├── Dockerfile           # python:3.11-slim + pandas / scikit-learn / psycopg2 / sqlalchemy
│   └── run_bench.py         # внешний sklearn-пайплайн: 9 моделей, фазы, метрики, запись в БД
├── sql/
│   ├── 01_schema.sql        # features_full, experiment_runs, experiment_metrics
│   ├── 02_functions.sql     # детерминированный генератор u(i,k) на MD5
│   ├── 03_generate_data.sql # генерация датасета и обеих целевых переменных
│   ├── 04_bench_peak.sql    # bench_peak_mb() для замера пика памяти backend'а
│   ├── 05_make_subsets.sql  # срезы train_<n>/test_<n> пяти размеров
│   ├── 06_analytics.sql     # представления агрегации и парных сравнений
│   ├── normalize.sql        # z-нормализация по статистике train
│   └── pipeline_madlib_*.sql# 9 in-database пайплайнов MADlib
├── visualize.py             # fig1–fig7 из CSV представлений (PNG + PDF)
├── requirements.txt         # matplotlib>=3.8 (хостовая визуализация)
└── .github/workflows/ci.yml # сборка образа, смоук-тесты, публикация в GHCR
```

## Ограничения и воспроизводимость

- **Версии Python-библиотек в bench-образе не запинены** (`bench/Dockerfile` ставит pandas/scikit-learn/SQLAlchemy/psycopg2-binary без версий): абсолютные времена sklearn-части могут дрейфовать между сборками образа. Перед публикацией замеров версии стоит зафиксировать. Версии PostgreSQL/MADlib, напротив, запинены (15.20 / 2.1.0).
- **Характеристики хоста не зафиксированы** (CPU/RAM/ОС): сравнения внутри одного стенда валидны, абсолютные секунды на другой машине не переносятся.
- **MADlib в отставке**: проект retired и переведён в Apache Attic; стенд сознательно пинит последнюю версию 2.1.0 и собирает её из исходников.
- **Данные синтетические**, причём таргет регрессии почти точно линеен — выводы о качестве для реальных данных требуют отдельной проверки.
- **Extract у sklearn** измеряется один раз на размер (константа на размер), а не независимо на каждый повтор: итог «с extract» — это сценарий запуска приложения с нуля.
- **Peak_mb** между архитектурами напрямую несравним (см. «Методика сравнения»).
- **Диск**: срезы и нормализованные копии пяти размеров хранятся одновременно; при нехватке места старые размеры можно удалять (`DROP TABLE train_norm_<n>, test_norm_<n>`), а полный сброс данных — только осознанно: `docker compose down -v` удаляет том `pgdata` вместе с результатами.

## Troubleshooting

- `bench_peak_mb missing` при запуске MADlib-пайплайна — не применён `sql/04_bench_peak.sql` (см. «Быстрый старт», шаг 3).
- `SELECT madlib.version()` падает/пусто — переустановить расширение: `./setup.sh`; логи: `docker compose logs db`.
- Порт 5434 занят — измените левую часть маппинга портов в `docker-compose.yml` (например, `5435:5432`); внутри сети Compose порт 5432 не меняется.
- Пустые/нулевые срезы — после генерации не были созданы subsets или `03_generate_data.sql` выполнялась с малым `total`: перевыполните шаги 3–5 из быстрого старта с полным `total=3000000`.
- Ошибки `read_sql` в bench — проверьте, что `.env` совпадает с захардкоженными доступом в `bench/run_bench.py` и что сервис `db` здоров (`docker compose ps`).
