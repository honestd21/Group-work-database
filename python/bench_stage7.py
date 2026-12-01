"""
bench_stage7.py: замеры EXPLAIN (ANALYZE, BUFFERS) для ресурсоёмких запросов (этап 7).

Что делает скрипт и зачем (требование задания: "запросы кешируются, для начальной
статистики запрос нужно убирать из кеша"):
  * PostgreSQL не кеширует РЕЗУЛЬТАТЫ запросов. Кешируются страницы данных в
    shared_buffers и в кеше ОС. Поэтому для каждого запроса снимаются два числа:
      холодное время  первый прогон после перезапуска сервера (кеш страниц пуст);
      тёплое время    медиана N повторов подряд (страницы уже в памяти).
    Условия холодного прогона видны в плане: строка "Buffers: shared hit=.. read=..",
    где read это страницы, прочитанные с диска.
  * Перед каждым запросом сбрасывается статистика (pg_stat_statements_reset,
    pg_stat_reset), после него читается pg_stat_user_indexes: так видно, какие
    индексы запрос реально использовал.
  * Перезапуск сервера делает команда --restart-cmd (она зависит от ОС, см. ниже).
    Без неё первый прогон в серии не будет по-настоящему холодным, в сводке это
    отмечено.

Порядок работы (подробно: docs/stage7_runbook.md), из корня репозитория:
    python python/bench_stage7.py --drop-indexes                    # состояние "до"
    python python/bench_stage7.py --label before --runs 5 --restart-cmd "<команда>"
    python python/bench_stage7.py --create-indexes                  # состояние "после"
    python python/bench_stage7.py --label after  --runs 5 --restart-cmd "<команда>"
    python python/bench_stage7.py --compare                         # таблица для README

Примеры --restart-cmd:
    Linux:   "sudo systemctl stop postgresql && sync && echo 3 | sudo tee /proc/sys/vm/drop_caches && sudo systemctl start postgresql"
    Docker:  "docker restart pg16"
    Windows: "net stop postgresql-x64-16 && net start postgresql-x64-16"   (от администратора;
             кеш самой ОС на Windows так не сбросить, это нужно честно указать в README)

Что учтено после ревью:
  * счётчики pg_stat_user_indexes читаются из НОВОГО соединения после закрытия рабочего:
    при закрытии сессии накопленная статистика гарантированно сбрасывается в общую память
    (раньше sleep(1.5) не всегда успевал, и idx_scan у быстрых запросов оказывался пустым);
  * в сводку пишутся и использованные индексы (idx_scan > 0, накопленно за холодный и все
    тёплые прогоны), и неиспользованные (idx_scan = 0, без audit_log);
  * включается track_io_timing (если прав хватает), тогда в планах есть строки I/O Timings;
  * если тёплые повторы пропущены (медленный запрос), в планах это прямо сказано;
  * --compare даёт ускорение отдельно по холодному и по тёплому времени, быстрые запросы
    (< 1 мс) выводятся с тремя знаками.

Результаты: docs/stage7/plans_<метка>.txt (планы), docs/stage7/summary_<метка>.csv.
Настройки подключения берутся из python/.env через db_access.get_connection().
"""

import argparse
import csv
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import psycopg  # noqa: E402
from db_access import get_connection  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent
OUT_DIR = REPO_ROOT / "docs" / "stage7"
SCHEMA_SQL = REPO_ROOT / "sql" / "schema.sql"

# Запросы. Q1, Q4, Q6 совпадают с queries.sql; Q_BORROWER совпадает с SQL_BORROWER
# из db_access.py. Q2 дан в двух вариантах: исходный (коррелированный подзапрос,
# он же база для оптимизации "изменение запроса") и переписанный через CTE col_sum
# (он лежит в queries.sql).
QUERIES = [
    ("Q1", """
        WITH last_year AS (
            SELECT max(fiscal_year) AS fy FROM client_financials
        ),
        top5 AS (
            SELECT f.client_id, f.fiscal_year, f.revenue, f.net_profit
            FROM client_financials f
            JOIN last_year ly ON ly.fy = f.fiscal_year
            ORDER BY f.net_profit DESC, f.client_id
            LIMIT 5
        ),
        debt AS (
            SELECT a.client_id, count(*) AS contracts_cnt, sum(lc.outstanding_amount) AS outstanding_total
            FROM top5 t
            JOIN application    a  ON a.client_id = t.client_id
            JOIN loan_contract  lc ON lc.application_id = a.application_id
            JOIN ref_dictionary s  ON s.ref_id = lc.status_ref_id AND s.category = 'loan_status'
            WHERE s.code IN ('действует', 'просрочен')
            GROUP BY a.client_id
        )
        SELECT t.client_id, t.fiscal_year, t.revenue, t.net_profit,
               COALESCE(d.contracts_cnt, 0) AS active_contracts_cnt,
               COALESCE(d.outstanding_total, 0) AS outstanding_total
        FROM top5 t
        LEFT JOIN debt d ON d.client_id = t.client_id
        ORDER BY t.net_profit DESC, t.client_id
    """),
    ("Q2 исходный (коррелированный подзапрос)", """
        WITH coverage AS (
            SELECT lc.contract_id, lc.application_id, lc.contract_number, lc.loan_amount,
                   COALESCE((SELECT sum(c.appraised_value)
                             FROM collateral c
                             WHERE c.contract_id = lc.contract_id), 0) AS collateral_total
            FROM loan_contract lc
        )
        SELECT cv.contract_id, cv.contract_number, cv.loan_amount, cv.collateral_total,
               round(100.0 * cv.collateral_total / cv.loan_amount, 1) AS coverage_pct,
               round(0.8 * cv.loan_amount - cv.collateral_total, 2) AS shortfall,
               rank() OVER (ORDER BY 0.8 * cv.loan_amount - cv.collateral_total DESC) AS shortfall_rank
        FROM coverage cv
        WHERE cv.collateral_total < 0.8 * cv.loan_amount
        ORDER BY shortfall_rank, cv.contract_id
    """),
    ("Q2 переписанный (CTE col_sum)", """
        WITH col_sum AS (
            SELECT contract_id, sum(appraised_value) AS collateral_total
            FROM collateral
            GROUP BY contract_id
        ),
        coverage AS (
            SELECT lc.contract_id, lc.application_id, lc.contract_number, lc.loan_amount,
                   COALESCE(cs.collateral_total, 0) AS collateral_total
            FROM loan_contract lc
            LEFT JOIN col_sum cs ON cs.contract_id = lc.contract_id
        )
        SELECT cv.contract_id, cv.contract_number, cv.loan_amount, cv.collateral_total,
               round(100.0 * cv.collateral_total / cv.loan_amount, 1) AS coverage_pct,
               round(0.8 * cv.loan_amount - cv.collateral_total, 2) AS shortfall,
               rank() OVER (ORDER BY 0.8 * cv.loan_amount - cv.collateral_total DESC) AS shortfall_rank
        FROM coverage cv
        WHERE cv.collateral_total < 0.8 * cv.loan_amount
        ORDER BY shortfall_rank, cv.contract_id
    """),
    ("Q4", """
        WITH monthly AS (
            SELECT date_trunc('month', p.due_date)::date AS due_month,
                   count(*) AS payments_cnt,
                   count(*) FILTER (WHERE COALESCE(p.payment_date, current_date) > p.due_date) AS late_cnt,
                   count(*) FILTER (WHERE COALESCE(p.payment_date, current_date) - p.due_date > 90) AS severe_late_cnt
            FROM installments_payments p
            WHERE p.contract_id IS NOT NULL
              AND p.due_date <= current_date
            GROUP BY 1
        )
        SELECT m.due_month, m.payments_cnt, m.late_cnt, m.severe_late_cnt,
               round(100.0 * m.late_cnt / m.payments_cnt, 2) AS late_pct,
               round(avg(100.0 * m.late_cnt / m.payments_cnt)
                     OVER (ORDER BY m.due_month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 2) AS late_pct_3m_avg
        FROM monthly m
        ORDER BY m.due_month
    """),
    ("Q6", """
        WITH refusals AS (
            SELECT pa.client_id, count(*) AS refused_cnt
            FROM previous_application pa
            JOIN ref_dictionary ps ON ps.ref_id = pa.status_ref_id AND ps.category = 'prev_contract_status'
            WHERE ps.code = 'Refused'
            GROUP BY pa.client_id
        ),
        bureau_overdue AS (
            SELECT b.client_id, max(b.credit_day_overdue) AS max_overdue_days
            FROM bureau b
            GROUP BY b.client_id
        )
        SELECT CASE WHEN COALESCE(r.refused_cnt, 0) = 0 THEN '0 отказов'
                    WHEN r.refused_cnt = 1 THEN '1 отказ'
                    ELSE '2+ отказов' END AS refusals_group,
               CASE WHEN COALESCE(bo.max_overdue_days, 0) > 0 THEN 'есть просрочка в бюро'
                    ELSE 'нет просрочки в бюро' END AS bureau_group,
               count(*) AS applications_cnt,
               sum(a.target) AS problem_cnt,
               round(100.0 * avg(a.target), 2) AS problem_pct,
               round(100.0 * sum(sum(a.target)) OVER () / sum(count(*)) OVER (), 2) AS overall_problem_pct
        FROM application a
        JOIN loan_contract lc ON lc.application_id = a.application_id
        JOIN ref_dictionary st ON st.ref_id = lc.status_ref_id AND st.category = 'loan_status'
        LEFT JOIN refusals r ON r.client_id = a.client_id
        LEFT JOIN bureau_overdue bo ON bo.client_id = a.client_id
        WHERE st.code <> 'ожидает утверждения'
          AND (st.code = 'закрыт' OR lc.issue_date <= current_date - 180)
        GROUP BY 1, 2
        HAVING count(*) >= 5
        ORDER BY 1, 2
    """),
    ("Q_BORROWER (client_id=1000)", """
        SELECT c.client_id, c.gender, c.birth_year, c.cnt_children, c.own_car, c.own_realty,
               f.fiscal_year, f.revenue, f.net_profit,
               COALESCE(d.open_contracts, 0) AS open_contracts,
               COALESCE(d.total_outstanding, 0) AS total_outstanding
        FROM client c
        LEFT JOIN client_financials f
               ON f.client_id = c.client_id
              AND f.fiscal_year = (SELECT max(fiscal_year) FROM client_financials)
        LEFT JOIN (
            SELECT a.client_id, COUNT(*) AS open_contracts, SUM(lc.outstanding_amount) AS total_outstanding
            FROM loan_contract lc
            JOIN application a ON a.application_id = lc.application_id
            WHERE lc.outstanding_amount > 0 AND a.client_id = 1000
            GROUP BY a.client_id
        ) d ON d.client_id = c.client_id
        WHERE c.client_id = 1000
    """),
]

# Все пользовательские индексы схемы, кроме PK, UNIQUE и индексов журнала audit_log.
DROP_INDEXES_SQL = """
DO $$
DECLARE r record;
BEGIN
    FOR r IN
        SELECT i.indexrelid::regclass AS idx
        FROM pg_index i
        JOIN pg_class c ON c.oid = i.indexrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = current_schema()
          AND NOT i.indisprimary AND NOT i.indisunique
          AND i.indrelid <> to_regclass('audit_log')
          AND NOT EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = i.indexrelid)
    LOOP
        EXECUTE format('DROP INDEX %s', r.idx);
    END LOOP;
END $$;
"""


# ---------------------------------------------------------------------
# Разбор планов (чистые функции, без обращения к БД)
# ---------------------------------------------------------------------
def exec_ms(plan: str) -> float:
    """Execution Time из плана, мс."""
    m = re.search(r"Execution Time:\s*([0-9.]+)\s*ms", plan)
    if not m:
        raise ValueError("В плане нет строки Execution Time")
    return float(m.group(1))


def root_buffers(plan: str) -> tuple[int, int]:
    """(hit, read) корневого узла: первая строка Buffers в плане."""
    m = re.search(r"Buffers:\s*shared([^\n]*)", plan)
    if not m:
        return 0, 0
    hit = re.search(r"hit=(\d+)", m.group(1))
    read = re.search(r"read=(\d+)", m.group(1))
    return int(hit.group(1)) if hit else 0, int(read.group(1)) if read else 0


def scan_summary(plan: str) -> str:
    """Типы сканирования по таблицам, например 'Seq Scan(bureau), Index Only Scan(collateral)'."""
    found = re.findall(
        r"(Parallel )?(Seq Scan|Index Only Scan|Index Scan|Bitmap Heap Scan)( Backward)?"
        r" (?:using \w+ )?on (\w+)", plan)
    return ", ".join(dict.fromkeys(f"{p}{kind}{b}({tbl})" for p, kind, b, tbl in found))


# ---------------------------------------------------------------------
# Работа с БД
# ---------------------------------------------------------------------
def run_sql(statements: list[str]) -> None:
    with get_connection() as conn:
        conn.autocommit = True      # VACUUM и ANALYZE нельзя внутри транзакции
        for stmt in statements:
            conn.execute(stmt)


def drop_indexes() -> None:
    """Состояние "до": остаются только PK и UNIQUE."""
    run_sql([DROP_INDEXES_SQL, "ANALYZE"])
    print("Пользовательские индексы удалены, выполнен ANALYZE. Состояние 'до' готово.")


def create_indexes() -> None:
    """Состояние "после": индексы берутся из sql/schema.sql, чтобы не расходиться с ним."""
    text = SCHEMA_SQL.read_text(encoding="utf-8")
    stmts = []
    for st in re.findall(r"CREATE\s+INDEX\s+\w+.*?;", text, re.S | re.I):
        if re.search(r"\bON\s+audit_log\b", st, re.I):
            continue
        stmts.append(re.sub(r"CREATE\s+INDEX\s+", "CREATE INDEX IF NOT EXISTS ", st, count=1, flags=re.I))
    run_sql(stmts + ["VACUUM ANALYZE"])
    print(f"Создано индексов: {len(stmts)}, выполнен VACUUM ANALYZE. Состояние 'после' готово.")


def restart_server(cmd: str) -> None:
    """Перезапуск сервера (сбрасывает shared_buffers) и ожидание готовности."""
    print(f"  перезапуск сервера: {cmd}")
    subprocess.run(cmd, shell=True, check=True)
    for _ in range(60):
        try:
            with get_connection() as conn:
                conn.execute("SELECT 1")
            return
        except psycopg.OperationalError:
            time.sleep(1)
    raise RuntimeError("Сервер не поднялся за 60 секунд")


def reset_stats(cur: psycopg.Cursor) -> None:
    """Сброс статистики: pg_stat_statements (если расширение есть) и счётчики индексов."""
    for stmt in ("SELECT pg_stat_statements_reset()", "SELECT pg_stat_reset()"):
        try:
            cur.execute(stmt)
        except psycopg.Error as e:
            print(f"  предупреждение: {stmt}: {str(e).splitlines()[0]}")


def index_usage(cur: psycopg.Cursor) -> tuple[str, str]:
    """(использованные 'имя(idx_scan)', неиспользованные через запятую); только idx_*, без audit_log."""
    cur.execute("SELECT indexrelname, idx_scan FROM pg_stat_user_indexes "
                "WHERE schemaname = current_schema() AND indexrelname ~ '^idx_' "
                "AND relname <> 'audit_log' ORDER BY idx_scan DESC, indexrelname")
    rows = cur.fetchall()
    used = ", ".join(f"{name}({n})" for name, n in rows if n > 0)
    unused = ", ".join(name for name, n in rows if n == 0)
    return used, unused


def explain(cur: psycopg.Cursor, sql_text: str) -> str:
    cur.execute("EXPLAIN (ANALYZE, BUFFERS) " + sql_text)
    return "\n".join(r[0] for r in cur.fetchall())


def bench_query(sql_text: str, runs: int, restart_cmd: str | None, slow_ms: float) -> dict:
    """Холодный прогон после перезапуска, затем runs тёплых; сбор статистики."""
    if restart_cmd:
        restart_server(restart_cmd)
    with get_connection() as conn:
        conn.autocommit = True
        cur = conn.cursor()
        reset_stats(cur)
        try:
            cur.execute("SET track_io_timing = on")     # нужны права суперпользователя
        except psycopg.Error:
            pass
        cold_plan = explain(cur, sql_text)
        cold_ms = exec_ms(cold_plan)
        warm, warm_plan = [], ""
        if cold_ms <= slow_ms:
            for _ in range(runs):
                warm_plan = explain(cur, sql_text)
                warm.append(exec_ms(warm_plan))
    # Рабочее соединение закрыто: статистика сессии сброшена в общую память.
    # Читаем счётчики индексов из нового соединения.
    with get_connection() as conn:
        conn.autocommit = True
        indexes_used, indexes_unused = index_usage(conn.cursor())
    hit, read = root_buffers(cold_plan)
    return {
        "cold_ms": cold_ms,
        "warm_median_ms": round(statistics.median(warm), 3) if warm else "",
        "warm_min_ms": min(warm) if warm else "",
        "runs": len(warm),
        "cold_hit": hit, "cold_read": read,
        "scans": scan_summary(cold_plan),
        "indexes_used": indexes_used,
        "indexes_unused": indexes_unused,
        "cold_plan": cold_plan,
        "warm_plan": warm_plan or "(тёплые повторы пропущены: холодный прогон дольше --slow-ms)",
    }


def run_label(label: str, runs: int, restart_cmd: str | None, slow_ms: float) -> None:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    run_sql(["ANALYZE"])
    if not restart_cmd:
        print("Внимание: --restart-cmd не задан, первый прогон НЕ будет холодным "
              "(кеш страниц мог быть прогрет предыдущими запросами). Отметьте это в README.\n")
    rows, plans = [], []
    print(f"{'Запрос':<42} | {'холодный, мс':>13} | {'тёплый (мед.), мс':>17} | read (диск) | индексы")
    print("-" * 125)
    for name, sql_text in QUERIES:
        r = bench_query(sql_text, runs, restart_cmd, slow_ms)
        warm = f"{r['warm_median_ms']}" if r["warm_median_ms"] != "" else "нет (медленный)"
        print(f"{name:<42} | {r['cold_ms']:>13.3f} | {warm:>17} | {r['cold_read']:>11} | {r['indexes_used']}")
        plans.append(f"{'=' * 80}\n{name}: ХОЛОДНЫЙ прогон\n{'=' * 80}\n{r['cold_plan']}\n"
                     f"{'-' * 80}\n{name}: последний ТЁПЛЫЙ прогон\n{'-' * 80}\n{r['warm_plan']}\n")
        rows.append({"query": name, **{k: v for k, v in r.items() if not k.endswith("_plan")}})
    (OUT_DIR / f"plans_{label}.txt").write_text("\n".join(plans), encoding="utf-8")
    with open(OUT_DIR / f"summary_{label}.csv", "w", newline="", encoding="utf-8-sig") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0]))
        w.writeheader()
        w.writerows(rows)
    print(f"\nПланы: {OUT_DIR / f'plans_{label}.txt'}\nСводка: {OUT_DIR / f'summary_{label}.csv'}")


# ---------------------------------------------------------------------
# Сводная таблица для README
# ---------------------------------------------------------------------
def read_summary(label: str) -> dict[str, dict]:
    with open(OUT_DIR / f"summary_{label}.csv", newline="", encoding="utf-8-sig") as f:
        return {r["query"]: r for r in csv.DictReader(f)}


def compare() -> None:
    before, after = read_summary("before"), read_summary("after")

    def fmt(x):
        if x in ("", None):
            return "-"
        v = float(x)
        return f"{v:.3f}" if v < 1 else f"{v:.1f}"

    def ratio(b, a):
        """b / a, либо '-' если одного из значений нет."""
        if b in ("", None) or a in ("", None) or float(a) == 0:
            return "-"
        return f"x{float(b) / float(a):.1f}"

    print("| Запрос | Холодный до, мс | Холодный после, мс | Тёплый до, мс | Тёплый после, мс "
          "| Ускорение (холодное) | Ускорение (тёплое) | Сканирование до / после "
          "| Использованные индексы после (idx_scan, накопленно) |")
    print("|---|---|---|---|---|---|---|---|---|")
    for name in before:
        if name not in after:
            continue
        b, a = before[name], after[name]
        print(f"| {name} | {fmt(b['cold_ms'])} | {fmt(a['cold_ms'])} | {fmt(b['warm_median_ms'])} | "
              f"{fmt(a['warm_median_ms'])} | {ratio(b['cold_ms'], a['cold_ms'])} | "
              f"{ratio(b['warm_median_ms'], a['warm_median_ms'])} | {b['scans']} / {a['scans']} | "
              f"{a['indexes_used'] or '-'} |")

    # Q2 переписанный (после) против Q2 исходного (до): холодное с холодным
    orig = next((n for n in before if n.startswith("Q2 исходный")), None)
    rew = next((n for n in after if n.startswith("Q2 переписанный")), None)
    if orig and rew:
        print(f"\nQ2: исходный без индексов -> переписанный с индексами: "
              f"холодное {ratio(before[orig]['cold_ms'], after[rew]['cold_ms'])} "
              f"({fmt(before[orig]['cold_ms'])} -> {fmt(after[rew]['cold_ms'])} мс). "
              f"Тёплое до у исходного Q2 не снималось (холодный прогон дольше --slow-ms).")

    # Индексы, которые не использовал ни один запрос (пересечение списков idx_scan = 0)
    sets = [set(filter(None, (x.strip() for x in r.get("indexes_unused", "").split(","))))
            for r in after.values()]
    if sets and all("indexes_unused" in r for r in after.values()):
        never = sorted(set.intersection(*sets))
        print("\nИндексы с idx_scan = 0 во всех замеренных запросах (состояние 'после'): "
              + (", ".join(never) if never else "нет"))


def main() -> int:
    p = argparse.ArgumentParser(description="Замеры EXPLAIN ANALYZE для этапа 7")
    p.add_argument("--label", help="метка прогона: before или after")
    p.add_argument("--runs", type=int, default=5, help="тёплых повторов на запрос (по умолчанию 5)")
    p.add_argument("--restart-cmd", help="команда перезапуска сервера перед каждым запросом (холодный кеш)")
    p.add_argument("--slow-ms", type=float, default=20000,
                   help="если холодный прогон дольше, тёплые повторы пропускаются (по умолчанию 20000)")
    p.add_argument("--drop-indexes", action="store_true", help="удалить пользовательские индексы (состояние до)")
    p.add_argument("--create-indexes", action="store_true", help="создать индексы из sql/schema.sql (состояние после)")
    p.add_argument("--compare", action="store_true", help="сводная таблица до и после для README")
    args = p.parse_args()
    if args.drop_indexes:
        drop_indexes()
    elif args.create_indexes:
        create_indexes()
    elif args.compare:
        compare()
    elif args.label:
        run_label(args.label, args.runs, args.restart_cmd, args.slow_ms)
    else:
        p.print_help()
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
