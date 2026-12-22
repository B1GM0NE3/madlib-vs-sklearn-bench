import argparse
import csv
import textwrap
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.lines import Line2D


SIZES = [10000, 100000, 1000000, 2000000, 3000000]
SIZE_LABELS = ["10 тыс.", "100 тыс.", "1 млн", "2 млн", "3 млн"]

MODEL_ORDER = ["logreg", "linreg", "elasticnet", "svm", "svm_reg",
               "rf_clf", "rf_reg", "knn", "knn_reg"]
MODEL_LABELS = {
    "logreg": "Лог. регрессия", "linreg": "Лин. регрессия", "elasticnet": "ElasticNet",
    "svm": "SVM (классиф.)", "svm_reg": "SVM (регрессия)",
    "rf_clf": "Случайный лес (классиф.)", "rf_reg": "Случайный лес (регрессия)",
    "knn": "KNN (классиф.)", "knn_reg": "KNN (регрессия)",
}
CLF_MODELS = ["logreg", "svm", "rf_clf", "knn"]
REG_MODELS = ["linreg", "elasticnet", "svm_reg", "rf_reg", "knn_reg"]

SK_COLOR = "#4C78A8" 
MAD_COLOR = "#E45756"
MODEL_COLORS = {  # цвет модели на fig2/fig3
    "logreg": "#4C78A8", "linreg": "#F58518", "elasticnet": "#54A24B",
    "svm": "#E45756", "svm_reg": "#72B7B2", "rf_clf": "#EECA3B",
    "rf_reg": "#B279A2", "knn": "#FF9DA6", "knn_reg": "#9D755D",
}


def read_csv(path):
    """Прочитать один CSV представлений; строки сразу сортируем по размеру выборки."""
    if not path.exists():
        raise SystemExit(
            f"Нет файла {path} (экспорт должен лежать в папке csv/).\n"
            "Сначала создай представления и экспортируй их из БД: "
            "команды \\copy лежат в конце analytics_aggregation.sql")
    with open(path, newline="", encoding="utf-8") as fh:
        rows = list(csv.DictReader(fh))
    rows.sort(key=lambda r: int(r["n_rows"]))
    return rows


def load_all(folder):
    """Все пять CSV представлений одним словарём."""
    return {
        "coverage": read_csv(folder / "analytics_coverage.csv"),
        "quality": read_csv(folder / "analytics_quality_agg.csv"),
        "time": read_csv(folder / "analytics_time_agg.csv"),
        "total": read_csv(folder / "analytics_total_agg.csv"),
        "compare": read_csv(folder / "analytics_compare_total_time.csv"),
    }


def points(rows, value, q1=None, q3=None, **cond):
    """Точки для графика: строки rows, подходящие под cond
    (напр. pipeline='sklearn', start_kind='warm').

    value — колонка медианы, q1/q3 — колонки квантилей (или None).
    Возвращает (размеры, медианы, отступ вниз до Q1, вверх до Q3) по возрастанию
    размера — готово для errorbar с асимметричными усами [вниз, вверх].
    Пустые значения (например, extract у MADlib) пропускаются.
    """
    xs, ys, lo, hi = [], [], [], []
    for r in rows:
        if r[value] in ("", None):
            continue
        if all(r[k] == str(v) for k, v in cond.items()):
            med = float(r[value])
            xs.append(int(r["n_rows"]))
            ys.append(med)
            lo.append(med - float(r[q1]) if q1 and r[q1] != "" else 0.0)
            hi.append(float(r[q3]) - med if q3 and r[q3] != "" else 0.0)
    return xs, ys, lo, hi


def setup_ax(ax, xlabel=True):
    """Общая ось X во всех панелях: log-шкала размеров с подписями на русском."""
    ax.set_xscale("log")
    ax.set_xticks(SIZES)
    ax.set_xticklabels(SIZE_LABELS, rotation=30, ha="right")
    ax.grid(True, which="both", alpha=0.3)
    if xlabel:
        ax.set_xlabel("Размер выборки, строк (n)")


def save(fig, out_dir, name):
    fig.savefig(out_dir / f"{name}.png", dpi=300)
    fig.savefig(out_dir / f"{name}.pdf")
    plt.close(fig)
    print(f"  saved {name}")


def gaps_note(coverage_rows):
    """Сноска о пропусках MADlib — считается из v_coverage, а не зашита строкой."""
    cov = {(r["pipeline"], r["model"], int(r["n_rows"])): int(r["n_run_no_present"])
           for r in coverage_rows}
    parts = []
    for model in MODEL_ORDER:
        missing = [SIZE_LABELS[i] for i, sz in enumerate(SIZES)
                   if cov.get(("madlib", model, sz), 0) == 0]
        if len(missing) == len(SIZES):
            parts.append(f"{model} — нет данных")
        elif missing:
            parts.append(f"{model} — нет " + ", ".join(missing))
    return ("Пропуски MADlib: " + "; ".join(parts) + " (см. fig1_coverage)."
            if parts else "Пропусков MADlib нет: матрица полная.")


def extract_note(total_rows):
    """Сноска про extract у sklearn — диапазон значений из v_agg_total_time."""
    xs, ys, _, _ = points(total_rows, "median_extract_sec",
                          pipeline="sklearn", model="logreg", start_kind="warm")
    if not xs:
        return "extract: фазы нет ни у одной архитектуры. "
    labels = dict(zip(SIZES, SIZE_LABELS))
    return (f"extract у sklearn: {ys[0]:.3f} с @{labels[xs[0]]} … {ys[-1]:.2f} с "
            f"@{labels[xs[-1]]} (константа на размер); у MADlib фазы нет. ")


def fig_coverage(rows, out_dir):
    """fig1: полнота матрицы — сколько повторов (run_no) есть в каждой клетке."""
    cov = {(r["pipeline"], r["model"], int(r["n_rows"])): int(r["n_run_no_present"])
           for r in rows}
    fig, axes = plt.subplots(1, 2, figsize=(11, 5.2), sharey=True)
    fig.suptitle("Полнота матрицы экспериментов (число повторов run_no из 5)", fontsize=13)
    for ax, pipe, title in zip(axes, ("sklearn", "madlib"), ("sklearn", "MADlib")):
        mat = [[cov.get((pipe, m, sz), 0) for sz in SIZES] for m in MODEL_ORDER]
        ax.imshow(mat, vmin=0, vmax=5, cmap="RdYlGn", aspect="auto")
        ax.set_title(title)
        ax.set_xticks(range(len(SIZES)))
        ax.set_xticklabels(SIZE_LABELS, rotation=20)
        ax.set_yticks(range(len(MODEL_ORDER)))
        ax.set_yticklabels([MODEL_LABELS[m] for m in MODEL_ORDER])
        for i in range(len(MODEL_ORDER)):
            for j in range(len(SIZES)):
                v = mat[i][j]
                ax.text(j, i, str(v), ha="center", va="center", fontsize=10,
                        color="black" if v > 0 else "#888888")
    fig.tight_layout(rect=[0, 0.04, 1, 0.94])
    fig.text(0.01, 0.005, "0 — комбинация не запускалась (не дорисовывается).",
             fontsize=9, color="#555555")
    save(fig, out_dir, "fig1_coverage")


def fig_quality(name, title, models, metrics, rows, out_dir, footnote):
    """fig2/fig3: качество. metrics — список (имя метрики в CSV, заголовок панели, log по Y)."""
    fig, axes = plt.subplots(1, len(metrics), figsize=(4.8 * len(metrics), 4.6),
                             sharex=True)
    if len(metrics) == 1:
        axes = [axes]
    fig.suptitle(title, fontsize=13)
    for ax, (metric, panel_title, logy) in zip(axes, metrics):
        for model in models:
            if metric == "roc_auc" and model == "svm":
                continue  # у SVM ROC-AUC в результатах нет
            for pipe, ls, mk in (("sklearn", "-", "o"), ("madlib", "--", "s")):
                xs, ys, lo, hi = points(rows, "median", "q1", "q3", pipeline=pipe,
                                        model=model, metric_name=metric)
                if xs:
                    ax.errorbar(xs, ys, yerr=[lo, hi], color=MODEL_COLORS[model],
                                linestyle=ls, marker=mk, markersize=5, linewidth=2,
                                capsize=3, label=f"{MODEL_LABELS[model]} · {pipe}")
        ax.set_title(panel_title)
        setup_ax(ax)
        ax.set_ylabel(panel_title)
        if logy:
            ax.set_yscale("log")
    handles, labels = axes[0].get_legend_handles_labels()
    fig.legend(handles, labels, loc="lower center", bbox_to_anchor=(0.5, 0.055),
               ncol=4, fontsize=9, frameon=False)
    fig.tight_layout(rect=[0, 0.13, 1, 0.94])
    fig.text(0.01, 0.005, "\n".join(textwrap.wrap(footnote, 140)),
             fontsize=9, color="#555555")
    save(fig, out_dir, name)


def small_multiples(name, title, ylabel, panels, out_dir, footnote, legend):
    """Сетка 3x3 по моделям (fig4-fig7).

    panels: [(модель, [(подпись, цвет, стиль линии, маркер, xs, ys, es), ...]), ...]
    """
    fig, axes = plt.subplots(3, 3, figsize=(12, 9), sharex=True, sharey="row")
    fig.suptitle(title, fontsize=14)
    for ax, (model, series) in zip(axes.flat, panels):
        for label, color, ls, mk, xs, ys, es in series:
            if xs:
                ax.errorbar(xs, ys, yerr=es, color=color, linestyle=ls, marker=mk,
                            markersize=5, linewidth=2, capsize=3, label=label)
        ax.set_title(MODEL_LABELS[model])
        setup_ax(ax, xlabel=False)
        ax.set_yscale("log")
        ax.set_ylabel(ylabel)
    for ax in axes[-1]:
        ax.set_xlabel("Размер выборки, строк (n)")
    fig.legend(legend, [e.get_label() for e in legend], loc="lower center",
               bbox_to_anchor=(0.5, 0.055), ncol=4, fontsize=10, frameon=False)
    fig.tight_layout(rect=[0, 0.12, 1, 0.96])
    fig.text(0.01, 0.005, "\n".join(textwrap.wrap(footnote, 140)),
             fontsize=9, color="#555555")
    save(fig, out_dir, name)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--views-dir", default="csv",
                    help="каталог с CSV представлений analytics_*.csv")
    ap.add_argument("--out-dir", default="figures")
    args = ap.parse_args()

    data = load_all(Path(args.views_dir))
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    print(f"данные: CSV представлений из {args.views_dir}\nout:    {out_dir}/")

    gaps = gaps_note(data["coverage"])

    # fig1 — полнота
    fig_coverage(data["coverage"], out_dir)

    # fig2 и fig3 — качество классификации и регрессии
    fig_quality("fig2_quality_classif", "Качество классификации: медиана по повторам (Q1–Q3)",
                CLF_MODELS, [("f1", "F1", False), ("roc_auc", "ROC-AUC", False)],
                data["quality"], out_dir,
                gaps + " MADlib knn: только F1 (train); ROC-AUC не считается.")
    fig_quality("fig3_quality_regression", "Качество регрессии: медиана по повторам (Q1–Q3)",
                REG_MODELS, [("r2", "R²", False), ("rmse", "RMSE, ед. spend (log)", True),
                             ("mape", "MAPE, %", False)],
                data["quality"], out_dir, gaps)

    # fig4 — время по фазам train/score
    panels = []
    for model in MODEL_ORDER:
        series = []
        for phase, ls in (("train", "-"), ("score", "--")):
            for pipe, color, mk in (("sklearn", SK_COLOR, "o"), ("madlib", MAD_COLOR, "s")):
                xs, ys, lo, hi = points(data["time"], "median_elapsed_sec",
                                        "q1_elapsed_sec", "q3_elapsed_sec",
                                        pipeline=pipe, model=model, phase=phase,
                                        start_kind="warm")
                if xs:
                    series.append((f"{pipe} {phase}", color, ls, mk, xs, ys, [lo, hi]))
        panels.append((model, series))
    legend4 = [
        Line2D([0], [0], color=SK_COLOR, lw=2, marker="o", label="sklearn, train"),
        Line2D([0], [0], color=MAD_COLOR, lw=2, linestyle="-", marker="s", label="MADlib, train"),
        Line2D([0], [0], color=SK_COLOR, lw=2, linestyle="--", marker="o", label="sklearn, score"),
        Line2D([0], [0], color=MAD_COLOR, lw=2, linestyle="--", marker="s", label="MADlib, score"),
    ]
    small_multiples("fig4_time_by_phase", "Время по фазам: train и score (медиана тёплых прогонов, Q1–Q3, log)",
                    "секунды (log)", panels, out_dir,
                    "Тёплые прогоны (run_no > 1); холодный первый прогон — отдельно в CSV "
                    "(start_kind='cold'). MADlib knn: train включает и predict (отдельной фазы score нет). " + gaps,
                    legend4)

    # fig5 — полное время: с extract (end-to-end) и без (compute-only)
    panels = []
    for model in MODEL_ORDER:
        series = []
        for med_col, q1_col, q3_col, ls, lab in (
                ("median_total_sec_incl_extract", "q1_total_sec_incl_extract",
                 "q3_total_sec_incl_extract", "-", "с extract"),
                ("median_total_sec_excl_extract", "q1_total_sec_excl_extract",
                 "q3_total_sec_excl_extract", "--", "без extract")):
            for pipe, color, mk in (("sklearn", SK_COLOR, "o"), ("madlib", MAD_COLOR, "s")):
                xs, ys, lo, hi = points(data["total"], med_col, q1_col, q3_col,
                                        pipeline=pipe, model=model, start_kind="warm")
                if xs:
                    series.append((f"{pipe} {lab}", color, ls, mk, xs, ys, [lo, hi]))
        panels.append((model, series))
    legend5 = [
        Line2D([0], [0], color=SK_COLOR, lw=2, marker="o", label="sklearn, с extract"),
        Line2D([0], [0], color=SK_COLOR, lw=2, linestyle="--", marker="o", label="sklearn, без extract"),
        Line2D([0], [0], color=MAD_COLOR, lw=2, marker="s",
               label="MADlib (extract нет: линии совпадают)"),
    ]
    small_multiples("fig5_total_time_extract",
                    "Полное время прогона: end-to-end (с extract) и compute-only (медиана тёплых прогонов, Q1–Q3, log)",
                    "секунды (log)", panels, out_dir,
                    extract_note(data["total"]) + gaps, legend5)

    # fig6 — speedup sklearn/MADlib из v_compare_total_time (>1 — MADlib быстрее)
    panels = []
    for model in MODEL_ORDER:
        series = []
        for col, ls, lab in (("speedup_incl_extract", "-", "с extract"),
                             ("speedup_excl_extract", "--", "без extract")):
            xs, ys, _, _ = points(data["compare"], col, model=model, start_kind="warm")
            if xs:
                series.append((lab, "#333333", ls, "o", xs, ys, [0.0] * len(xs)))
        # линия speedup = 1 в каждой панели
        series.append(("speedup = 1", "#999999", ":", "", SIZES, [1.0] * len(SIZES),
                       [0.0] * len(SIZES)))
        panels.append((model, series))
    legend6 = [
        Line2D([0], [0], color="#333333", lw=2, marker="o", label="speedup с extract"),
        Line2D([0], [0], color="#333333", lw=2, linestyle="--", marker="o",
               label="speedup без extract"),
        Line2D([0], [0], color="#999999", lw=1.5, linestyle=":", label="speedup = 1"),
    ]
    small_multiples("fig6_speedup",
                    "Ускорение MADlib относительно sklearn по полному времени: медианы тёплых прогонов (log)",
                    "sklearn / MADlib", panels, out_dir,
                    "> 1 — MADlib быстрее; < 1 — sklearn быстрее. " + gaps, legend6)

    # fig7 — пиковая память по прогону
    panels = []
    for model in MODEL_ORDER:
        series = []
        for pipe, color, ls, mk in (("sklearn", SK_COLOR, "-", "o"),
                                    ("madlib", MAD_COLOR, "--", "s")):
            xs, ys, lo, hi = points(data["total"], "median_peak_mb",
                                    "q1_peak_mb", "q3_peak_mb",
                                    pipeline=pipe, model=model, start_kind="warm")
            if xs:
                series.append((pipe, color, ls, mk, xs, ys, [lo, hi]))
        panels.append((model, series))
    legend7 = [
        Line2D([0], [0], color=SK_COLOR, lw=2, marker="o", label="sklearn"),
        Line2D([0], [0], color=MAD_COLOR, lw=2, linestyle="--", marker="s", label="MADlib"),
    ]
    small_multiples("fig7_memory_peak", "Пиковое потребление памяти по прогону (медиана тёплых прогонов, Q1–Q3)",
                    "peak_mb (log)", panels, out_dir,
                    "Осторожно: у sklearn это пик RSS процесса, у MADlib — пик backend'а "
                    "Postgres; абсолютные значения между архитектурами напрямую не сравнивать. "
                    + gaps, legend7)


if __name__ == "__main__":
    main()
