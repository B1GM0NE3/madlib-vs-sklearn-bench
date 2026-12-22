import gc, json, time, resource, argparse
from contextlib import closing

from sqlalchemy import create_engine
import psycopg2
import numpy as np
import pandas as pd
from sklearn.linear_model import LogisticRegression, LinearRegression, ElasticNet
from sklearn.svm import LinearSVC, LinearSVR
from sklearn.neighbors import KNeighborsClassifier, KNeighborsRegressor
from sklearn.ensemble import RandomForestClassifier, RandomForestRegressor
from sklearn.preprocessing import StandardScaler
from sklearn.pipeline import Pipeline
from sklearn.metrics import (
    roc_auc_score, r2_score, accuracy_score,
    mean_squared_error, f1_score, average_precision_score
)


FEATURES = ['tenure_months','monthly_fee','avg_gb','complaints','dropped_calls', 'contract_type', 'has_bundle',
            'late_payments','competitor_cov','noise_1','noise_2','noise_3','noise_4','noise_5']
SIZES = [10000, 100000, 1000000, 2000000, 3000000]
REPEATS = 5

DB_CONN = dict(            
    host='db', port=5432, 
    dbname='mlbench', user='postgres', 
    password='postgres'
)

MODELS = {
    'logreg': {
        'task': 'classification',
        'pipeline': lambda: Pipeline([
            ('scaler', StandardScaler()),
            ('model', LogisticRegression(max_iter=30, solver='newton-cg', tol=1e-6)),
        ]),
        'metrics': {
            'roc_auc': lambda y, prob: roc_auc(y, prob),
            'pr_auc': lambda y, prob: pr_auc(y, prob),
            'f1': lambda y, prob: f1(y, (prob >= 0.5).astype(int)),
        },
        'predict': lambda clf, X: clf.predict_proba(X)[:, 1],
    },
    'linreg': {
        'task': 'regression',
        'pipeline': lambda: Pipeline([
            ('scaler', StandardScaler()),
            ('model', LinearRegression())
        ]),
        'metrics': {
            'r2': lambda y, pred: r2(y, pred),
            'rmse': lambda y, pred: rmse(y, pred),
            'mape': lambda y, pred: mape(y, pred),
        },
        'predict': lambda clf, X: clf.predict(X),
    },
    'elasticnet':{
        'task': 'regression',
        'pipeline': lambda: Pipeline([
            ('scaler', StandardScaler()),
            ('model', ElasticNet(alpha=1.0, l1_ratio=0.5, max_iter=1000, tol=1e-4))
        ]),
        'metrics': {
            'r2':   lambda y, pred: r2(y, pred),
            'rmse': lambda y, pred: rmse(y, pred),
            'mape':  lambda y, pred: mape(y, pred),
        },
        'predict': lambda clf, X: clf.predict(X),
    },
    'svm': {
        'task': 'classification',
        'pipeline': lambda: Pipeline([
            ('scaler', StandardScaler()),
            ('model', LinearSVC(
                C=1.0, max_iter=5000, tol=1e-4, dual=True, random_state=42
            ))
        ]),
        'metrics': {
            'accuracy': lambda y, pred: accuracy_score(y, pred),
            'f1':       lambda y, pred: f1(y, pred),
        },
        'predict': lambda clf, X: clf.predict(X),
    },
    'svm_reg': {
        'task': 'regression',
        'pipeline': lambda: Pipeline([
            ('scaler', StandardScaler()),
            ('model', LinearSVR(
                C=1.0, epsilon=0.1, max_iter=5000, 
                tol=1e-4, dual=True, random_state=42
            ))
        ]),
        'metrics': {
            'r2':   lambda y, pred: r2(y, pred),
            'rmse': lambda y, pred: rmse(y, pred),
            'mape':  lambda y, pred: mape(y, pred),
        },
        'predict': lambda clf, X: clf.predict(X),
    },
    'knn': {
        'task': 'classification',
        'pipeline': lambda: Pipeline([
            ('scaler', StandardScaler()),
            ('model', KNeighborsClassifier(
                n_neighbors=5,
                algorithm='brute',
                n_jobs=4
            ))
        ]),
        'metrics': {
            'roc_auc': lambda y, score: roc_auc(y, score),
            'pr_auc':  lambda y, score: pr_auc(y, score),
            'f1':      lambda y, score: f1(y, (score >= 0.5).astype(int)),
        },
        'predict': lambda clf, X: clf.predict_proba(X)[:, 1],
    },
    'knn_reg': {
        'task': 'regression',
        'pipeline': lambda: Pipeline([
            ('scaler', StandardScaler()),
            ('model', KNeighborsRegressor(
                n_neighbors=5,
                algorithm='brute',
                n_jobs=4
            ))
        ]),
        'metrics': {
            'r2':   lambda y, pred: r2(y, pred),
            'rmse': lambda y, pred: rmse(y, pred),
            'mape':  lambda y, pred: mape(y, pred),
        },
        'predict': lambda clf, X: clf.predict(X),
    },
    'rf_clf': {
        'task': 'classification',
        'pipeline': lambda: Pipeline([
            ('model', RandomForestClassifier(
                n_estimators=30, max_depth=10, min_samples_leaf=1,
                n_jobs=4, random_state=42
            ))
        ]),
        'metrics': {
            'roc_auc': lambda y, score: roc_auc(y, score),
            'pr_auc':  lambda y, score: pr_auc(y, score),
            'f1':      lambda y, score: f1(y, (score >= 0.5).astype(int)),
        },
        'predict': lambda clf, X: clf.predict_proba(X)[:, 1],
    },
    'rf_reg': {
        'task': 'regression',
        'pipeline': lambda: Pipeline([
            ('model', RandomForestRegressor(
                n_estimators=30, max_depth=10, min_samples_leaf=1,
                n_jobs=4, random_state=42
            ))
        ]),
        'metrics': {
            'r2':   lambda y, pred: r2(y, pred),
            'rmse': lambda y, pred: rmse(y, pred),
            'mape':  lambda y, pred: mape(y, pred),
        },
        'predict': lambda clf, X: clf.predict(X),
    },
}


def r2(y_true, y_pred):
    return float(r2_score(y_true, y_pred))

def rmse(y_true, y_pred):
    return float(np.sqrt(mean_squared_error(y_true, y_pred)))

def mape(y_true, y_pred):
    y_true = np.asarray(y_true, dtype=float)
    y_pred = np.asarray(y_pred, dtype=float)
    mask = y_true != 0
    if not mask.any():
        return float('nan')
    return float(np.mean(np.abs((y_true[mask] - y_pred[mask]) / y_true[mask])) * 100)

def f1(y_true, y_pred):
    return float(f1_score(y_true, y_pred))

def roc_auc(y_true, prob):
    return float(roc_auc_score(y_true, prob))

def pr_auc(y_true, prob):
    return float(average_precision_score(y_true, prob))


def load_data(n_rows):
    engine = create_engine('postgresql+psycopg2://postgres:postgres@db:5432/mlbench')
    t0 = time.perf_counter()
    df_train = pd.read_sql(f'select * from train_{n_rows}', engine)
    df_test = pd.read_sql(f'select * from test_{n_rows}', engine)
    extract_sec = time.perf_counter() - t0
    engine.dispose()
    return df_train, df_test, extract_sec


def run_one(model_name, n_rows, run_no, df_train, df_test, extract_sec):
    cfg = MODELS[model_name]
    target = 'label' if cfg['task'] == 'classification' else 'spend_next_3m'

    X_train, y_train = df_train[FEATURES], df_train[target]
    X_test, y_test = df_test[FEATURES], df_test[target]

    # 2. Обучение
    t0 = time.perf_counter()
    clf = cfg['pipeline']()
    clf.fit(X_train, y_train)
    train_sec = time.perf_counter() - t0

    # 3. Скоринг и метрики
    t0 = time.perf_counter()
    pred = cfg['predict'](clf, X_test)
    score_sec = time.perf_counter() - t0
    metric_values = {}
    for name, fn in cfg['metrics'].items():
        try:
            val = fn(y_test, pred)
            if isinstance(val, float) and (np.isnan(val) or np.isinf(val)):
                val = None
            metric_values[name] = val
        except Exception as e:
            print(f'WARN metric {name} failed for model={model_name} '
                    f'n={n_rows} run={run_no}: {e}')
            metric_values[name] = None

    peak_mb = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024

    # Запись в БД
    with closing(psycopg2.connect(**DB_CONN)) as conn:
        with conn.cursor() as cur:
            cur.execute("""insert into experiment_runs 
                    (pipeline, model, n_rows, n_features, run_no)
                    values('sklearn', %s, %s, %s, %s) returning run_id""",
                (model_name, n_rows, len(FEATURES), run_no)
            )
            run_id = cur.fetchone()[0]

            for phase, sec in [
                ('extract', extract_sec), 
                ('train', train_sec), 
                ('score', score_sec)
            ]:
                cur.execute("""insert into experiment_metrics 
                        (run_id, phase, elapsed_sec, peak_mb, extra)
                        values (%s, %s, %s, %s, %s)""",
                    (run_id, phase, sec, peak_mb, json.dumps(
                        metric_values, 
                        allow_nan=False
                        ))
                )
        conn.commit()
    
    metrics_str = ' '.join(
        f'{k}={v:.4f}' if isinstance(v, (int, float)) and v is not None else f'{k}=None'
        for k, v in metric_values.items()
    )

    print(f'model={model_name} n={n_rows} run={run_no} '
            f'ext={extract_sec:.3f}s train={train_sec:.3f}s '
            f'score={score_sec:.3f}s mem={peak_mb:.0f}MB')
    print(metrics_str)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--model', required=False, choices=list(MODELS.keys()),
                        help='Если не указан - запускаются все модели')
    args = parser.parse_args()

    models_to_run = [args.model] if args.model else list(MODELS.keys())

    for n in [3000000]:
        print(f'=== Loading data for n={n} ===')
        df_train, df_test, extract_sec = load_data(n)
        print(f'Loaded n={n} in {extract_sec:.3f}s '
              f'(train={len(df_train)}, test={len(df_test)})')

        for model_name in models_to_run:
            print('\n' + '='*30 + ' ' + model_name + ' ' + '='*30, flush=True)
            for r in range(1, REPEATS + 1):
                try:
                    run_one(model_name, n, r, df_train, df_test, extract_sec)
                except Exception as e:
                    print(f'FAILED model={args.model} n={n} run={r}: {e}')
                    break

        del df_train, df_test
        gc.collect()
