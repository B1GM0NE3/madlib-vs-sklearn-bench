#!/usr/bin/env bash
# run_all_madlib.sh — нормализация + запуск всех MADlib-пайплайнов
# Использование: ./run_all_madlib.sh [dry-run]

set -euo pipefail
export MSYS_NO_PATHCONV=1

MODELS=(logreg linreg elasticnet svm svm_reg knn knn_reg rf_clf rf_reg)
SIZES=(10000 100000 1000000 2000000 3000000)
REPEATS=5

DRY_RUN="${1:-}"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

# ← ВОТ ЭТОТ БЛОК БЫЛ ПОТЕРЯН
psql_exec() {
    docker compose exec -T db psql -U postgres -d mlbench -v ON_ERROR_STOP=1 "$@"
}

log "=== Начало MADlib-экспериментов ==="
log "Модели: ${MODELS[*]}"
log "Размеры: ${SIZES[*]}"
log "Повторы: $REPEATS"

TOTAL=$(( ( ${#MODELS[@]} + 1 ) * ${#SIZES[@]} ))
CURRENT=0

for sz in "${SIZES[@]}"; do
    CURRENT=$((CURRENT + 1))

    if [[ "$DRY_RUN" == "dry-run" ]]; then
        NORM_EXISTS=0
    else
        NORM_EXISTS=$(psql_exec -t -A -c "
            SELECT count(*) FROM information_schema.tables
            WHERE table_schema = 'public'
              AND table_name IN ('train_norm_${sz}', 'test_norm_${sz}')
        " 2>/dev/null | tr -d '[:space:]' || echo 0)
        NORM_EXISTS=${NORM_EXISTS:-0}
    fi

    if [[ "$NORM_EXISTS" == "2" ]]; then
        log "[$CURRENT/$TOTAL] sz=$sz нормализация: пропуск (таблицы уже есть)"
    else
        log "[$CURRENT/$TOTAL] sz=$sz нормализация..."
        if [[ "$DRY_RUN" == "dry-run" ]]; then
            log "  [dry-run] psql -v sz=$sz -f /sql/normalize.sql"
        else
            T0=$(date +%s)
            psql_exec -v sz="$sz" -f /sql/normalize.sql \
                2>&1 | tee "/tmp/norm_${sz}.log"
            T1=$(date +%s)
            log "  нормализация за $((T1 - T0))s (лог: /tmp/norm_${sz}.log)"
        fi
    fi

    for model in "${MODELS[@]}"; do
        CURRENT=$((CURRENT + 1))

        # Проверка: не наплодить дубликаты в experiment_runs при перезапуске
        if [[ "$DRY_RUN" == "dry-run" ]]; then
            DONE=0
        else
            DONE=$(psql_exec -t -A -c "
                SELECT count(*) FROM experiment_runs
                WHERE pipeline = 'madlib' AND model = '${model}' AND n_rows = ${sz}
            " 2>/dev/null | tr -d '[:space:]' || echo 0)
            DONE=${DONE:-0}
        fi

        if [[ "$DONE" -ge "$REPEATS" ]]; then
            log "[$CURRENT/$TOTAL] sz=$sz model=$model: пропуск (уже $DONE прогонов)"
            continue
        fi

        log "[$CURRENT/$TOTAL] sz=$sz model=$model..."
        if [[ "$DRY_RUN" == "dry-run" ]]; then
            log "  [dry-run] psql -v sz=$sz -v repeats=$REPEATS -f /sql/pipeline_madlib_${model}.sql"
            continue
        fi

        T0=$(date +%s)
        psql_exec -v sz="$sz" -v repeats="$REPEATS" \
            -f "/sql/pipeline_madlib_${model}.sql" \
            2>&1 | tee "/tmp/madlib_${model}_${sz}.log"
        T1=$(date +%s)
        log "  завершено за $((T1 - T0))s (лог: /tmp/madlib_${model}_${sz}.log)"
    done
done

log "=== Все MADlib-эксперименты завершены ==="