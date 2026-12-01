"""
db_access.py: доступ к БД потребительского кредитования (Home Credit) из Python
СУБД: PostgreSQL 14+ (проверено на 16), драйвер psycopg 3, pandas, SQLAlchemy.
Нужен Python 3.10 или новее.

Пункты этапа 6 и команды запуска (из корня репозитория):
  6.1  подключение к БД через .env                 python python/db_access.py
  6.2  параметризованный SELECT, защита от         python python/db_access.py borrower 1
       SQL-инъекции                                python python/db_access.py borrower 1 --anon
                                                   python python/db_access.py injection-demo
  6.3  вставка и обновление в транзакции с         python python/db_access.py tx-demo [--commit]
       откатом при ошибке
  6.4  витрина mv_borrower_risk в pandas и CSV     python python/db_access.py export-mart [--refresh]
  6.5  batch загрузка CSV в набор таблиц           python python/db_access.py batch-demo --rows 100
                                                   python python/db_access.py batch-load [--commit]
  6.6  проверка качества данных                    python python/db_access.py quality
  6.7  паттерн "Backfill батчами + Retry with      python python/db_access.py batch-load --strategy batched --commit
       Backoff" (методичка про переливку, п. 1.2   python python/db_access.py pattern-demo
       и 1.6)

Допущения:
  1. Параметры подключения берутся из переменных окружения или из python/.env
     (шаблон python/.env.example). Пароль в коде и в git не хранится.
  2. Имя схемы берётся из DB_SCHEMA (по умолчанию credit: в этой схеме schema.sql
     создаёт таблицы, а roles.sql выдаёт права, см. access_matrix 2.4). Менять
     DB_SCHEMA нужно только при нестандартном имени схемы в schema.sql и roles.sql.
  3. Чтение идёт в режиме read-only (случайная запись отклоняется самой СУБД).
  4. Под какой ролью что работает (access_matrix 2.2 и 2.4):
       borrower N            credit_manager, underwriter (читают таблицу client)
       borrower N --anon     data_analyst (читает только витрину, без ПДн)
       tx-demo, batch-*      credit_manager для client, client_personal,
                             client_financials; полная загрузка 12 таблиц
                             выполняется один раз под владельцем схемы, потому
                             что остальные таблицы не пишет ни одна бизнес-роль
       export-mart           data_analyst (SELECT на витрину); --refresh нужна
                             fn_refresh_borrower_risk от администратора
       quality               владелец схемы; под бизнес-ролями закрытые
                             таблицы получат статус NO_ACCESS (это не ошибка)
       pattern-demo          владелец схемы (нужен LOCK TABLE client)
     Права ролей: docs/analysis/access_matrix.md (этапы 2.2 и 2.4).
  5. Staging использует временные таблицы: роли нужен GRANT TEMPORARY ON
     DATABASE (после REVOKE ALL ... FROM PUBLIC он отозван).
  6. Загрузка запускает триггеры: аудит (4.3) запишет строки в audit_log, а
     триггер 4.2 может отклонить договор. Для первичной загрузки аудит на время
     загрузки отключает администратор (access_matrix 2.3, п. 2.4).
  7. Выгрузки (data/export) и файлы загрузки (data/load) не коммитятся в git.
"""

import argparse
import csv
import logging
import os
import random
import re
import secrets
import sys
import tempfile
import threading
import time
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime
from decimal import Decimal
from pathlib import Path
from typing import Callable, Iterator, TypeVar

import pandas as pd
import psycopg
from dotenv import load_dotenv
from psycopg import sql
from psycopg.rows import dict_row
from sqlalchemy import create_engine, text
from sqlalchemy.engine import URL, Engine

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s", datefmt="%H:%M:%S")
log = logging.getLogger("db_access")
load_dotenv(Path(__file__).resolve().parent / ".env", override=False)

REPO_ROOT = Path(__file__).resolve().parent.parent
EXPORT_DIR, LOAD_DIR = REPO_ROOT / "data" / "export", REPO_ROOT / "data" / "load"
MART_NAME, MIN_TOTAL_ROWS = "mv_borrower_risk", 1_000_000
EXPECTED_TABLES = [
    "ref_dictionary", "audit_log", "client", "client_personal", "client_financials",
    "application", "application_housing", "loan_contract", "collateral", "guarantor",
    "previous_application", "bureau", "installments_payments",
]
LOAD_ORDER = [t for t in EXPECTED_TABLES if t != "audit_log"]   # порядок учитывает внешние ключи

# Какой категории ref_dictionary должен принадлежать каждый столбец *_ref_id.
# Внешний ключ проверяет только существование ref_id, но не категорию
# (tables_overview.md, п. 2.13). Эту проверку выполняют Python: при загрузке
# (_quality_gate) и в отчёте качества (quality_report).
REF_COLUMNS = {
    "client": [("client_type_ref_id", "client_type"), ("education_ref_id", "education"),
               ("family_status_ref_id", "family_status"), ("income_type_ref_id", "income_type"),
               ("occupation_ref_id", "occupation")],
    "application": [("contract_type_ref_id", "contract_type")],
    "application_housing": [("housing_type_ref_id", "housing_type"),
                            ("walls_material_ref_id", "walls_material"),
                            ("house_type_ref_id", "house_type")],
    "loan_contract": [("status_ref_id", "loan_status")],
    "collateral": [("collateral_type_ref_id", "collateral_type")],
    "guarantor": [("relation_ref_id", "guarantor_relation")],
    "previous_application": [("contract_type_ref_id", "contract_type"),
                             ("status_ref_id", "prev_contract_status"),
                             ("reject_reason_ref_id", "reject_reason"),
                             ("goods_category_ref_id", "goods_category")],
    "bureau": [("credit_active_ref_id", "credit_active"), ("credit_type_ref_id", "credit_type")],
}

_PG_MESSAGES = {
    "23505": "нарушена уникальность", "23514": "нарушено ограничение CHECK",
    "23503": "нарушена ссылка на другую таблицу (FOREIGN KEY)",
    "23502": "не заполнено обязательное поле", "P0001": "отказ триггера или функции БД",
    "42501": "недостаточно прав у текущей роли",
}
RETRYABLE_SQLSTATES = frozenset({"40001", "40P01", "55P03", "57014"})
T = TypeVar("T")


class DbError(RuntimeError):
    """Ошибка конфигурации, записи или пакетной загрузки."""


# =====================================================================
# 6.1. Подключение к PostgreSQL (psycopg 3 + SQLAlchemy)
# =====================================================================
def get_db_config() -> dict:
    """Читает параметры подключения из переменных окружения / python/.env."""
    missing = [v for v in ("DB_NAME", "DB_USER", "DB_PASSWORD") if not os.getenv(v)]
    if missing:
        raise DbError(f"Не заданы переменные: {', '.join(missing)}. Заполните python/.env.")
    schema = os.getenv("DB_SCHEMA", "credit")
    if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", schema):
        raise DbError(f"Недопустимое имя схемы: {schema!r}")
    return {
        "host": os.getenv("DB_HOST", "localhost"), "port": int(os.getenv("DB_PORT", "5432")),
        "dbname": os.environ["DB_NAME"], "user": os.environ["DB_USER"],
        "password": os.environ["DB_PASSWORD"], "schema": schema,
        "sslmode": os.getenv("DB_SSLMODE", "prefer"),
    }


def _pg_options(schema: str, read_only: bool = False) -> str:
    return f"-c search_path={schema}" + (" -c default_transaction_read_only=on" if read_only else "")


def get_connection(read_only: bool = False) -> psycopg.Connection:
    cfg = get_db_config()
    return psycopg.connect(
        host=cfg["host"], port=cfg["port"], dbname=cfg["dbname"], user=cfg["user"],
        password=cfg["password"], sslmode=cfg["sslmode"], connect_timeout=10,
        options=_pg_options(cfg["schema"], read_only),
        application_name="credit_db_ro" if read_only else "credit_db_rw",
    )


def get_engine(read_only: bool = False) -> Engine:
    cfg = get_db_config()
    url = URL.create(
        drivername="postgresql+psycopg", username=cfg["user"], password=cfg["password"],
        host=cfg["host"], port=cfg["port"], database=cfg["dbname"],
        query={"sslmode": cfg["sslmode"], "options": _pg_options(cfg["schema"], read_only)},
    )
    return create_engine(url, pool_pre_ping=True)


@contextmanager
def read_connection() -> Iterator[psycopg.Connection]:
    with get_connection(read_only=True) as conn:
        yield conn


@contextmanager
def write_connection() -> Iterator[psycopg.Connection]:
    with get_connection(read_only=False) as conn:
        yield conn


def _table_ident(table: str) -> sql.Identifier:
    """Имя таблицы только из белого списка: так его безопасно подставлять в SQL."""
    if table not in EXPECTED_TABLES:
        raise ValueError(f"Неизвестная таблица: {table!r}")
    return sql.Identifier(table)


def _explain_db_error(e: psycopg.Error) -> str:
    """
    Понятное сообщение по ошибке PostgreSQL. Имена ограничений в схеме
    осмысленные (chk_fin_net_profit, uq_client_personal_passport), поэтому по
    ним сразу видно, какое правило нарушено.
    """
    d = e.diag
    kind = _PG_MESSAGES.get(e.sqlstate, f"ошибка БД {e.sqlstate}")
    detail = d.constraint_name or d.column_name or d.message_primary or str(e).splitlines()[0]
    hint = ""
    if e.sqlstate == "42501" and "temporary" in str(e).lower():
        hint = " (нужен GRANT TEMPORARY ON DATABASE для этой роли)"
    return f"{kind}: {detail}{hint}"


def check_connection() -> bool:
    """
    Проверяет подключение, наличие 13 таблиц, оценку числа строк, SQLAlchemy
    Engine и показывает, каких объектов других этапов ещё нет (витрина Q7,
    функции этапа 4, триггеры).
    """
    cfg = get_db_config()
    log.info("Подключение: %s@%s:%s/%s (схема %s)", cfg["user"], cfg["host"], cfg["port"], cfg["dbname"], cfg["schema"])
    with read_connection() as conn, conn.cursor() as cur:
        cur.execute("SELECT version(), current_user, current_database(), current_schema()")
        ver, user, db, schema = cur.fetchone()
        log.info("Сервер: %s | сессия: %s@%s (%s)", ver.split(",")[0], user, db, schema)
        cur.execute("SELECT table_name FROM information_schema.tables "
                    "WHERE table_schema = %s AND table_type = 'BASE TABLE'", (schema,))
        found = {r[0] for r in cur.fetchall()}
        missing = [t for t in EXPECTED_TABLES if t not in found]
        if missing:
            log.error("Нет таблиц: %s. Выполнен ли schema.sql? Схема сейчас %r (DB_SCHEMA): она должна "
                      "совпадать со схемой, где schema.sql создал таблицы (по умолчанию credit).",
                      ", ".join(missing), schema)
            return False
        log.info("Все %d таблиц на месте", len(EXPECTED_TABLES))
        cur.execute("SELECT c.relname, c.reltuples::bigint FROM pg_class c "
                    "JOIN pg_namespace n ON n.oid = c.relnamespace "
                    "WHERE n.nspname = %s AND c.relkind = 'r' ORDER BY c.reltuples DESC", (schema,))
        for name, rows in cur.fetchall():
            log.info("  %-24s ~%s строк", name, f"{rows:,}".replace(",", " "))

        # Объекты других этапов: Python ими пользуется, но не создаёт
        cur.execute("SELECT matviewname FROM pg_matviews WHERE schemaname = %s", (schema,))
        mviews = {r[0] for r in cur.fetchall()}
        cur.execute("SELECT DISTINCT p.proname FROM pg_proc p JOIN pg_namespace n "
                    "ON n.oid = p.pronamespace WHERE n.nspname = %s", (schema,))
        funcs = {r[0] for r in cur.fetchall()}
        for label, ok in ((f"витрина {MART_NAME} (queries.sql, Q7)", MART_NAME in mviews),
                          ("функция fn_credit_risk_level (этап 4.1)", "fn_credit_risk_level" in funcs),
                          ("функция fn_refresh_borrower_risk (запрос к администратору)",
                           "fn_refresh_borrower_risk" in funcs)):
            log.info("  %-58s %s", label, "есть" if ok else "нет")
    engine = get_engine(read_only=True)
    try:
        with engine.connect() as sa_conn:
            log.info("SQLAlchemy Engine работает (SELECT 1 = %s)", sa_conn.execute(text("SELECT 1")).scalar_one())
    finally:
        engine.dispose()
    log.info("Проверка подключения пройдена")
    return True


# =====================================================================
# 6.7 (часть 1). Retry with Backoff
# Источник: паттерны_переливка_и_версионирование.md, п. 1.6.
# Повторяются только временные ошибки, которые проходят при повторе:
#   40001 serialization_failure, 40P01 deadlock_detected,
#   55P03 lock_not_available (сработал lock_timeout),
#   57014 query_canceled (сработал statement_timeout).
# Нарушения UNIQUE, CHECK, FOREIGN KEY, нехватка прав и отказ проверки
# качества не повторяются: повтор их не исправит.
# =====================================================================
def with_retry(fn: Callable[[], T], max_attempts: int = 5, base_delay: float = 0.5,
               max_delay: float = 30.0, label: str = "операция",
               on_retry: Callable[[], None] | None = None) -> T:
    """
    Вызывает fn(); при временной ошибке ждёт и повторяет. Задержка перед
    попыткой n+1: min(base_delay * 2**(n-1), max_delay) плюс случайные 0..1 с
    (джиттер, чтобы несколько загрузчиков не повторяли в одну секунду).
    fn должна работать в своей транзакции: при ошибке она откатывается, и
    повтор начинается с чистого состояния.
    """
    if max_attempts < 1:
        raise ValueError("max_attempts должно быть не меньше 1")
    for attempt in range(1, max_attempts + 1):
        try:
            return fn()
        except psycopg.Error as e:
            if getattr(e, "sqlstate", None) not in RETRYABLE_SQLSTATES or attempt == max_attempts:
                raise
            delay = min(base_delay * 2 ** (attempt - 1), max_delay) + random.uniform(0, 1)
            log.warning("%s: временная ошибка (%s), попытка %d/%d, повтор через %.1f с",
                        label, e.sqlstate, attempt, max_attempts, delay)
            if on_retry:
                on_retry()
            time.sleep(delay)
    raise RuntimeError("Недостижимое состояние в with_retry")


# =====================================================================
# 6.2. Параметризованный SELECT и демонстрация защиты от SQL-инъекций
# Значение client_id передаётся серверу отдельно от текста запроса (метка
# %(client_id)s), поэтому оно не может стать частью SQL-команды. Дополнительно
# тип проверяется в Python. Запрос не читает client_personal и guarantor (ПДн):
# для карточки они не нужны (152-ФЗ ст. 5 ч. 5, минимизация). Таблицу client
# читают credit_manager и underwriter; аналитик берёт обезличенную строку из
# витрины (anon=True). Уровень риска считает серверная функция
# fn_credit_risk_level (этап 4.1), Python только вызывает её.
# =====================================================================
SQL_BORROWER = """
SELECT c.client_id, c.gender, c.birth_year, c.cnt_children, c.own_car, c.own_realty,
       f.fiscal_year, f.revenue, f.net_profit,
       COALESCE(d.open_contracts, 0) AS open_contracts,
       COALESCE(d.total_outstanding, 0) AS total_outstanding
FROM client c
LEFT JOIN client_financials f
       ON f.client_id = c.client_id AND f.fiscal_year = (SELECT max(fiscal_year) FROM client_financials)
LEFT JOIN (
    SELECT a.client_id, COUNT(*) AS open_contracts, SUM(lc.outstanding_amount) AS total_outstanding
    FROM loan_contract lc JOIN application a ON a.application_id = lc.application_id
    WHERE lc.outstanding_amount > 0 AND a.client_id = %(client_id)s GROUP BY a.client_id
) d ON d.client_id = c.client_id
WHERE c.client_id = %(client_id)s
"""


def _check_client_id(client_id) -> int:
    if isinstance(client_id, bool) or not isinstance(client_id, int) or client_id <= 0:
        raise ValueError(f"client_id должен быть положительным целым числом, получено: {client_id!r}")
    return client_id


def get_borrower(client_id: int, anon: bool = False) -> dict | None:
    """Возвращает карточку заёмщика (или обезличенную строку из mv_borrower_risk при anon=True)."""
    client_id = _check_client_id(client_id)

    def _read() -> dict | None:
        with read_connection() as conn, conn.cursor(row_factory=dict_row) as cur:
            if anon:
                cur.execute(sql.SQL("SELECT * FROM {} WHERE client_id = %s").format(sql.Identifier(MART_NAME)), (client_id,))
                return cur.fetchone()
            cur.execute(SQL_BORROWER, {"client_id": client_id})
            row = cur.fetchone()
            if row:
                try:
                    with conn.transaction():
                        cur.execute("SELECT fn_credit_risk_level(%s)", (client_id,))
                        row["risk_level"] = cur.fetchone()["fn_credit_risk_level"]
                except (psycopg.errors.UndefinedFunction, psycopg.errors.InsufficientPrivilege):
                    row["risk_level"] = None
            return row

    return with_retry(_read, label="get_borrower")


def print_borrower(row: dict | None) -> None:
    if not row:
        print("Заёмщик не найден")
        return
    print(f"Заёмщик client_id = {row['client_id']}")
    for k, v in row.items():
        if k != "client_id" and v is not None:
            print(f"  {k}: {v}")


def injection_demo() -> None:
    """Показывает, что '1 OR 1=1' отсекается и в Python, и параметризованным запросом PostgreSQL."""
    evil = "1 OR 1=1"
    try:
        get_borrower(evil)
    except ValueError as e:
        print(f"Шаг 1 (проверка в Python): {e}")
    try:
        with read_connection() as conn, conn.cursor() as cur:
            cur.execute("SELECT client_id FROM client WHERE client_id = %s", (evil,))
            print(f"Шаг 2: вернулось строк {len(cur.fetchall())} (неожиданно)")
    except psycopg.Error as e:
        print(f"Шаг 2 (сервер воспринял строку как значение): {type(e).__name__}: {str(e).splitlines()[0]}")


# =====================================================================
# 6.3. Транзакции INSERT/UPDATE с откатом при нарушении ограничений
# Регистрация клиента это три INSERT (client, client_personal,
# client_financials): либо сохраняются все, либо ни одной. Блок
# conn.transaction() делает COMMIT при выходе без ошибки и ROLLBACK при
# исключении. Справочные значения передаются кодами (ref_dictionary, пара
# category + code), поэтому в education_ref_id не попадёт значение чужой
# категории. Проверки в два слоя: формат и ссылки проверяет сама БД (CHECK,
# UNIQUE, FOREIGN KEY), Python переводит её ошибку в понятное сообщение.
# Права: credit_manager (INSERT и UPDATE на эти таблицы есть в матрице).
# =====================================================================
def _ref_id(cur: psycopg.Cursor, category: str, code: str) -> int:
    cur.execute("SELECT ref_id FROM ref_dictionary WHERE category = %s AND code = %s", (category, code))
    row = cur.fetchone()
    if not row:
        raise DbError(f"В ref_dictionary нет {category}/{code!r}")
    return row[0]


def register_client(c: dict, commit: bool = True) -> int:
    """Атомарно вставляет клиента в client, client_personal и client_financials."""
    try:
        with write_connection() as conn, conn.transaction(force_rollback=not commit), conn.cursor() as cur:
            refs = {k: _ref_id(cur, k, c[k]) for k in ("client_type", "education", "family_status", "income_type")}
            cur.execute(
                "INSERT INTO client (client_type_ref_id, gender, birth_year, education_ref_id, "
                "family_status_ref_id, income_type_ref_id, cnt_children, own_car, own_realty) "
                "VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s) RETURNING client_id",
                (refs["client_type"], c["gender"], c["birth_year"], refs["education"], refs["family_status"],
                 refs["income_type"], c.get("cnt_children", 0), c.get("own_car", False), c.get("own_realty", False)),
            )
            client_id = cur.fetchone()[0]
            cur.execute(
                "INSERT INTO client_personal (client_id, last_name, first_name, middle_name, "
                "passport_no, phone, email, registration_address) VALUES (%s,%s,%s,%s,%s,%s,%s,%s)",
                (client_id, c["last_name"], c["first_name"], c.get("middle_name"),
                 c["passport_no"], c["phone"], c.get("email"), c["registration_address"]),
            )
            cur.execute(
                "INSERT INTO client_financials (client_id, fiscal_year, revenue, net_profit) VALUES (%s,%s,%s,%s)",
                (client_id, c["fiscal_year"], c["revenue"], c["net_profit"]),
            )
        log.info("Клиент client_id=%s %s", client_id, "сохранён (COMMIT)" if commit else "откатан (dry run)")
        return client_id
    except psycopg.Error as e:
        log.warning("Транзакция откатана: %s", str(e).splitlines()[0])
        raise DbError(_explain_db_error(e)) from e


def update_client_financials(client_id: int, fiscal_year: int, revenue: Decimal,
                             net_profit: Decimal, commit: bool = True) -> dict:
    """Обновляет выручку и прибыль клиента за год в транзакции."""
    client_id = _check_client_id(client_id)
    try:
        with write_connection() as conn, conn.transaction(force_rollback=not commit), conn.cursor(row_factory=dict_row) as cur:
            cur.execute(
                "UPDATE client_financials SET revenue = %s, net_profit = %s "
                "WHERE client_id = %s AND fiscal_year = %s RETURNING client_id, fiscal_year, revenue, net_profit",
                (revenue, net_profit, client_id, fiscal_year),
            )
            row = cur.fetchone()
            if not row:
                raise DbError(f"Нет финансов клиента {client_id} за {fiscal_year} год")
        log.info("Финансы клиента %s обновлены (%s)", client_id, "COMMIT" if commit else "dry run")
        return row
    except psycopg.Error as e:
        log.warning("Обновление откатано: %s", str(e).splitlines()[0])
        raise DbError(_explain_db_error(e)) from e


def _count(table: str) -> int:
    with read_connection() as conn, conn.cursor() as cur:
        cur.execute(sql.SQL("SELECT count(*) FROM {}").format(_table_ident(table)))
        return cur.fetchone()[0]


def _demo_client() -> dict:
    with read_connection() as conn, conn.cursor() as cur:
        codes = {}
        for cat in ("client_type", "education", "family_status", "income_type"):
            cur.execute("SELECT code FROM ref_dictionary WHERE category = %s ORDER BY ref_id LIMIT 1", (cat,))
            row = cur.fetchone()
            if not row:
                raise DbError(f"Справочник пуст для категории {cat!r}")
            codes[cat] = row[0]
    return {
        **codes, "gender": "M", "birth_year": 1990, "cnt_children": 1,
        "last_name": "Тестов", "first_name": "Демо", "middle_name": "Транзакционович",
        "passport_no": "9" + "".join(str(secrets.randbelow(10)) for _ in range(9)),
        "phone": "+7" + "".join(str(secrets.randbelow(10)) for _ in range(10)),
        "email": f"demo.{secrets.token_hex(4)}@example.com",
        "registration_address": "г. Москва, ул. Демонстрационная, д. 1",
        "fiscal_year": 2025, "revenue": Decimal("1200000.00"), "net_profit": Decimal("200000.00"),
    }


def transaction_demo(commit: bool = False) -> None:
    """Демонстрирует COMMIT, ROLLBACK при дубликате паспорта, ROLLBACK при CHECK и UPDATE."""
    print(f"Режим: {'COMMIT' if commit else 'dry run (ROLLBACK)'}")
    demo, before = _demo_client(), _count("client")
    new_id = register_client(demo, commit=commit)
    print(f"1. Успех: client_id={new_id}; строк в client: {before} -> {_count('client')}")

    with read_connection() as conn, conn.cursor() as cur:
        cur.execute("SELECT passport_no FROM client_personal LIMIT 1")
        existing = cur.fetchone()
    if existing:
        dup = {**_demo_client(), "passport_no": existing[0]}
        b = _count("client")
        try:
            register_client(dup)
        except DbError as e:
            print(f"2. Дубликат паспорта отклонён ({e}); строк в client: {b} -> {_count('client')}")

    bad = _demo_client()
    bad["net_profit"] = bad["revenue"] + Decimal("1")
    b = (_count("client"), _count("client_personal"))
    try:
        register_client(bad)
    except DbError as e:
        print(f"3. Прибыль > выручки отклонена ({e}); строк: {b} -> {(_count('client'), _count('client_personal'))}")

    # 4. UPDATE. При COMMIT обновляется клиент из шага 1. В dry run он уже откатан,
    # поэтому берётся любая существующая строка финансов: обновление выполняется
    # внутри транзакции и откатывается, а проверка ниже показывает, что данные не изменились.
    if commit:
        target = (new_id, demo["fiscal_year"], demo["revenue"], demo["net_profit"])
    else:
        with read_connection() as conn, conn.cursor() as cur:
            cur.execute("SELECT client_id, fiscal_year, revenue, net_profit FROM client_financials LIMIT 1")
            target = cur.fetchone()
    if not target:
        print("4. UPDATE пропущен: в client_financials нет строк для демонстрации")
        return
    cid, year, revenue, profit = target
    row = update_client_financials(cid, year, revenue * Decimal("1.10"), profit, commit=commit)
    if commit:
        print(f"4. UPDATE выполнен и сохранён: выручка клиента {cid} {revenue} -> {row['revenue']}")
    else:
        print(f"4. UPDATE выполнен в транзакции и откатан (dry run): выручка клиента {cid} {revenue} -> {row['revenue']}")
        with read_connection() as conn, conn.cursor() as cur:
            cur.execute("SELECT revenue FROM client_financials WHERE client_id = %s AND fiscal_year = %s", (cid, year))
            print(f"   После отката в БД: выручка = {cur.fetchone()[0]} (не изменилась)")
    try:
        update_client_financials(cid, year, Decimal("100"), Decimal("200"), commit=False)
    except DbError as e:
        print(f"   Некорректный UPDATE (прибыль > выручки) откатан: {e}")


# =====================================================================
# 6.4. Выгрузка витрины mv_borrower_risk в pandas и CSV
# =====================================================================
def refresh_mart() -> str:
    """Обновляет витрину через fn_refresh_borrower_risk() или REFRESH MATERIALIZED VIEW."""
    with write_connection() as conn, conn.cursor() as cur:
        for label, stmt in [
            ("fn_refresh_borrower_risk()", sql.SQL("SELECT fn_refresh_borrower_risk()")),
            ("REFRESH CONCURRENTLY", sql.SQL("REFRESH MATERIALIZED VIEW CONCURRENTLY {}").format(sql.Identifier(MART_NAME))),
            ("REFRESH", sql.SQL("REFRESH MATERIALIZED VIEW {}").format(sql.Identifier(MART_NAME))),
        ]:
            try:
                with conn.transaction():
                    cur.execute(stmt)
                return label
            except (psycopg.errors.UndefinedFunction, psycopg.errors.InsufficientPrivilege,
                    psycopg.errors.ObjectNotInPrerequisiteState):
                continue
    raise DbError(f"Не удалось обновить витрину {MART_NAME}: нужна функция fn_refresh_borrower_risk "
                  "от администратора (access_matrix 2.4) или права владельца витрины.")


def export_mart(csv_path: Path | None = None, refresh: bool = False) -> tuple[pd.DataFrame, Path]:
    """Читает mv_borrower_risk в DataFrame, печатает сводку и сохраняет CSV."""
    if refresh:
        log.info("Витрина обновлена: %s", refresh_mart())
    engine = get_engine(read_only=True)
    try:
        df = pd.read_sql_query(f"SELECT * FROM {MART_NAME} ORDER BY client_id", engine)
    except Exception as e:
        raise DbError(f"Ошибка чтения витрины {MART_NAME}: {e}") from e
    finally:
        engine.dispose()

    print(f"\nВитрина {MART_NAME}: {len(df)} строк")
    if not df.empty and "risk_level" in df.columns:
        print(df["risk_level"].value_counts().to_string())
    out = Path(csv_path) if csv_path else EXPORT_DIR / f"{MART_NAME}_{datetime.now():%Y%m%d_%H%M%S}.csv"
    out.parent.mkdir(parents=True, exist_ok=True)
    df.to_csv(out, index=False, encoding="utf-8-sig")
    log.info("CSV сохранён: %s", out)
    return df, out


# =====================================================================
# 6.5 и 6.7. Batch-загрузка (COPY / staging) + Backfill батчами + Retry
# =====================================================================
@dataclass
class TableLoadResult:
    table: str
    file_rows: int
    affected: int
    skipped: int
    seconds: float
    batches: int = 0
    retries: int = 0


def generate_demo_batch(directory: Path = LOAD_DIR, rows: int = 100, seed: int = 42) -> dict[str, Path]:
    """Генерирует демо-CSV (client, client_personal, client_financials) для проверки batch-load."""
    rng, directory = random.Random(seed), Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    with read_connection() as conn, conn.cursor() as cur:
        cur.execute("SELECT COALESCE(max(client_id), 0) FROM client")
        start = cur.fetchone()[0] + 1
        refs = {}
        for cat in ("client_type", "education", "family_status", "income_type"):
            cur.execute("SELECT ref_id FROM ref_dictionary WHERE category = %s ORDER BY ref_id", (cat,))
            refs[cat] = [r[0] for r in cur.fetchall()]
            if not refs[cat]:
                raise DbError(f"Справочник пуст для {cat!r}")
        cur.execute("SELECT COALESCE(max(fiscal_year), 2025) FROM client_financials")
        year = cur.fetchone()[0]

    paths = {t: directory / f"{t}.csv" for t in ("client", "client_personal", "client_financials")}
    with open(paths["client"], "w", newline="", encoding="utf-8") as fc, \
         open(paths["client_personal"], "w", newline="", encoding="utf-8") as fp, \
         open(paths["client_financials"], "w", newline="", encoding="utf-8") as ff:
        wc, wp, wf = csv.writer(fc), csv.writer(fp), csv.writer(ff)
        wc.writerow(["client_id", "client_type_ref_id", "gender", "birth_year", "education_ref_id",
                     "family_status_ref_id", "income_type_ref_id", "cnt_children", "own_car", "own_realty"])
        wp.writerow(["client_id", "last_name", "first_name", "middle_name", "passport_no", "phone", "email", "registration_address"])
        wf.writerow(["client_id", "fiscal_year", "revenue", "net_profit"])
        for i in range(rows):
            cid, rev = start + i, round(rng.uniform(300_000, 5_000_000), 2)
            wc.writerow([cid, rng.choice(refs["client_type"]), rng.choice("MF"), rng.randint(1955, 2004),
                         rng.choice(refs["education"]), rng.choice(refs["family_status"]),
                         rng.choice(refs["income_type"]), rng.randint(0, 3), "false", "true"])
            wp.writerow([cid, f"Фамилия{cid}", "Иван", "Иванович", f"{7_000_000_000 + cid:010d}",
                         f"+79{rng.randrange(10**9):09d}", f"u{cid}.{rng.randrange(10**6):06d}@example.com",
                         f"г. Москва, д. {rng.randint(1, 100)}"])
            wf.writerow([cid, year, f"{rev:.2f}", f"{round(rev * rng.uniform(-0.05, 0.25), 2):.2f}"])
    log.info("Созданы демо-CSV (%d строк, client_id %d..%d) в %s", rows, start, start + rows - 1, directory)
    return paths


@dataclass
class TableMeta:
    """Сведения о таблице из системного каталога."""
    columns: set        # все столбцы
    pk: list            # столбцы первичного ключа
    identity: list      # столбцы GENERATED ... AS IDENTITY
    required: list      # NOT NULL без значения по умолчанию (их обязан дать CSV)


def _table_meta(cur: psycopg.Cursor, table: str) -> TableMeta:
    cur.execute("SELECT attname, attnotnull, attidentity <> '', atthasdef FROM pg_attribute "
                "WHERE attrelid = to_regclass(%s) AND attnum > 0 AND NOT attisdropped", (table,))
    rows = cur.fetchall()
    if not rows:
        raise DbError(f"Таблица {table} не найдена в схеме (проверьте DB_SCHEMA)")
    cur.execute("SELECT array_agg(a.attname ORDER BY k.ord) FROM pg_index i "
                "CROSS JOIN LATERAL unnest(i.indkey::int2[]) WITH ORDINALITY AS k(attnum, ord) "
                "JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum "
                "WHERE i.indrelid = to_regclass(%s) AND i.indisprimary", (table,))
    pk = cur.fetchone()
    return TableMeta(
        columns={r[0] for r in rows},
        pk=list(pk[0]) if pk and pk[0] else [],
        identity=[r[0] for r in rows if r[2]],
        required=[r[0] for r in rows if r[1] and not r[2] and not r[3]],
    )


def _check_header(table: str, header: list[str], meta: TableMeta) -> None:
    unknown = [c for c in header if c not in meta.columns]
    missing = [c for c in meta.required if c not in header]
    if unknown or missing:
        raise DbError(f"[{table}] заголовок CSV не подходит: неизвестные столбцы {unknown}, "
                      f"не хватает обязательных {missing}")


def _quality_gate(cur: psycopg.Cursor, table: str, header: list[str],
                  stg: sql.Identifier, meta: TableMeta) -> list[str]:
    """
    Проверка порции в staging до переноса в боевую таблицу: пустые обязательные
    поля, дубли первичного ключа внутри порции, справочные значения не той
    категории (внешний ключ категорию не проверяет). CHECK-ограничения
    (например, net_profit <= revenue) проверяет сама база при переносе.
    """
    problems = []
    required = [c for c in header if c in meta.required]
    if required:
        cur.execute(sql.SQL("SELECT {} FROM {}").format(
            sql.SQL(", ").join(sql.SQL("count(*) FILTER (WHERE {} IS NULL)").format(sql.Identifier(c))
                               for c in required), stg))
        problems += [f"пустое значение в обязательном столбце {c}: {n} строк"
                     for c, n in zip(required, cur.fetchone()) if n]
    if meta.pk and set(meta.pk) <= set(header):
        pk_sql = sql.SQL(", ").join(map(sql.Identifier, meta.pk))
        cur.execute(sql.SQL("SELECT count(*) FROM (SELECT 1 FROM {} GROUP BY {} HAVING count(*) > 1) d")
                    .format(stg, pk_sql))
        if (n := cur.fetchone()[0]):
            problems.append(f"дубли первичного ключа внутри порции: {n}")
    for col, category in REF_COLUMNS.get(table, []):
        if col in header:
            cur.execute(sql.SQL("SELECT count(*) FROM {} s WHERE s.{c} IS NOT NULL AND NOT EXISTS "
                                "(SELECT 1 FROM ref_dictionary r WHERE r.ref_id = s.{c} AND r.category = %s)")
                        .format(stg, c=sql.Identifier(col)), (category,))
            if (n := cur.fetchone()[0]):
                problems.append(f"{col}: {n} строк со значением не из категории {category!r}")
    return problems


def _stage_and_pour(cur: psycopg.Cursor, table: str, header: list[str], rows: list[list],
                    meta: TableMeta, mode: str) -> tuple[int, int]:
    """
    Одна порция: COPY в временную staging-таблицу, проверка качества, перенос в
    боевую таблицу через INSERT ... ON CONFLICT (PK), удаление staging.

    Staging создаётся как "SELECT нужных столбцов ... WITH NO DATA": ограничений
    NOT NULL в ней нет, поэтому пустые значения попадают в проверку качества и
    дают понятное сообщение, а столбцы, которых нет в CSV (identity, значения по
    умолчанию), не мешают. ON CONFLICT делает загрузку идемпотентной: повторный
    запуск не плодит дубли (если PK нет в CSV, как у installments_payments без
    payment_id, повтор вставит строки заново).
    """
    stg = sql.Identifier(f"stg_{table}")
    cols_sql = sql.SQL(", ").join(map(sql.Identifier, header))
    cur.execute(sql.SQL("CREATE TEMP TABLE {} ON COMMIT DROP AS SELECT {} FROM {} WITH NO DATA")
                .format(stg, cols_sql, _table_ident(table)))
    with cur.copy(sql.SQL("COPY {} ({}) FROM STDIN").format(stg, cols_sql)) as cp:
        for r in rows:
            cp.write_row(r)
    if problems := _quality_gate(cur, table, header, stg, meta):
        raise DbError(f"[{table}] порция отклонена проверкой качества:\n  - " + "\n  - ".join(problems))

    ov = sql.SQL(" OVERRIDING SYSTEM VALUE") if any(c in meta.identity for c in header) else sql.SQL("")
    conflict = sql.SQL("")
    if meta.pk and set(meta.pk) <= set(header):
        pk_sql = sql.SQL(", ").join(map(sql.Identifier, meta.pk))
        non_pk = [c for c in header if c not in meta.pk]
        if mode == "upsert" and non_pk:
            sets = sql.SQL(", ").join(sql.SQL("{0}=EXCLUDED.{0}").format(sql.Identifier(c)) for c in non_pk)
            conflict = sql.SQL(" ON CONFLICT ({}) DO UPDATE SET {}").format(pk_sql, sets)
        else:
            conflict = sql.SQL(" ON CONFLICT ({}) DO NOTHING").format(pk_sql)
    cur.execute(sql.SQL("INSERT INTO {t} ({c}){ov} SELECT {c} FROM {s}{cf}").format(
        t=_table_ident(table), c=cols_sql, ov=ov, s=stg, cf=conflict))
    inserted = cur.rowcount
    cur.execute(sql.SQL("DROP TABLE {}").format(stg))      # нужно, если порций несколько в одной транзакции
    return inserted, (len(rows) - inserted if mode == "insert" else 0)


def _sync_identity(cur: psycopg.Cursor, table: str, meta: TableMeta, header: list[str]) -> None:
    """
    После загрузки с явными id сдвигает счётчик identity на максимум, иначе
    следующая вставка без id получит уже занятое значение. Нужны права на
    последовательность; если их нет, это предупреждение, а не отказ загрузки.
    """
    for c in meta.identity:
        if c in header:
            try:
                with cur.connection.transaction():
                    cur.execute(sql.SQL("SELECT setval(pg_get_serial_sequence(%s,%s), m, true) "
                                        "FROM (SELECT max({c}) AS m FROM {t}) s WHERE m IS NOT NULL").format(
                                        c=sql.Identifier(c), t=_table_ident(table)), (table, c))
            except psycopg.errors.InsufficientPrivilege:
                log.warning("[%s] нет права обновить счётчик %s (setval): следующие вставки без id "
                            "могут получить занятые значения", table, c)


def _iter_csv_batches(path: Path, batch_size: int) -> tuple[list[str], Iterator[list[list]]]:
    with open(path, newline="", encoding="utf-8-sig") as f:
        header = [h.strip() for h in next(csv.reader(f))]

    def _gen():
        with open(path, newline="", encoding="utf-8-sig") as f:
            reader = csv.reader(f)
            next(reader, None)
            batch = []
            for row in reader:
                if len(row) != len(header):
                    raise DbError(f"{path.name}, строка {reader.line_num}: {len(row)} полей вместо {len(header)}")
                batch.append([v if v != "" else None for v in row])
                if len(batch) >= batch_size:
                    yield batch
                    batch = []
            if batch:
                yield batch
    return header, _gen()


# =====================================================================
# 6.5 и 6.7. Паттерн "Backfill батчами + Retry with Backoff"
# Источник: паттерны_переливка_и_версионирование.md, п. 1.2 и 1.6.
#
# Грузить миллионы строк одной транзакцией плохо: блокировки держатся всё время
# загрузки, откат занимает столько же, сколько загрузка, а любой временный сбой
# убивает всю работу. Стратегия batched делает так:
#   * файл читается порциями batch_size строк (не весь в память);
#   * каждая порция это отдельная транзакция: staging, проверка, перенос, COMMIT;
#   * между порциями пауза pause (в методичке pg_sleep(0.1));
#   * на каждую транзакцию ставится lock_timeout: порция не ждёт блокировку
#     вечно, а падает с 55P03 и повторяется через with_retry;
#   * перенос идёт через ON CONFLICT (PK), поэтому повторный запуск после сбоя
#     продолжает с места остановки и не плодит дубли (идея Inbox, п. 1.5).
# Цена: атомарность между порциями теряется. Если упала порция k, порции 1..k-1
# уже сохранены. Поэтому у batched нет пробного прогона, нужен явный --commit.
# Для загрузки "всё или ничего" служит стратегия staging (одна транзакция).
# =====================================================================
def batch_load(directory: Path = LOAD_DIR, tables: list[str] | None = None,
               strategy: str = "staging", mode: str = "insert", commit: bool = False,
               batch_size: int = 10_000, pause: float = 0.1,
               lock_timeout_ms: int = 2000, max_attempts: int = 5) -> list[TableLoadResult]:
    """
    Загружает CSV <таблица>.csv из папки в порядке LOAD_ORDER (внешние ключи).

    strategy: "staging" (одна транзакция на весь пакет, commit=False даёт
              пробный прогон с откатом) или "batched" (паттерн 6.7).
    mode:     "insert" (существующие PK пропускаются) или "upsert" (обновляются).
    Права: полную загрузку выполняет владелец схемы (см. шапку, допущение 4).
    """
    directory = Path(directory)
    if strategy not in ("staging", "batched"):
        raise ValueError("strategy должна быть 'staging' или 'batched'")
    if mode not in ("insert", "upsert"):
        raise ValueError("mode должен быть 'insert' или 'upsert'")
    if strategy == "batched" and not commit:
        raise ValueError("Стратегия batched фиксирует каждую порцию сразу, пробного прогона "
                         "у неё нет. Добавьте --commit или проверьте файлы стратегией staging.")
    if batch_size < 1:
        raise ValueError("batch_size должен быть не меньше 1")
    wanted = set(tables) if tables else set(LOAD_ORDER)
    plan = [(t, directory / f"{t}.csv") for t in LOAD_ORDER if t in wanted and (directory / f"{t}.csv").exists()]
    if not plan:
        raise DbError(f"В {directory} не найдено CSV-файлов из плана загрузки.")
    log.info("Загрузка: стратегия=%s, режим=%s, таблиц %d (%s), %s", strategy, mode, len(plan),
             ", ".join(t for t, _ in plan), "COMMIT" if commit else "пробный прогон (ROLLBACK)")

    def _run_staging() -> list[TableLoadResult]:
        results = []
        with write_connection() as conn, conn.transaction(force_rollback=not commit), conn.cursor() as cur:
            for table, path in plan:
                t0, meta = time.perf_counter(), _table_meta(cur, table)
                header, batches = _iter_csv_batches(path, batch_size)
                _check_header(table, header, meta)
                res = TableLoadResult(table, 0, 0, 0, 0.0, batches=0)
                for rows in batches:
                    aff, skip = _stage_and_pour(cur, table, header, rows, meta, mode)
                    res.file_rows, res.affected, res.skipped, res.batches = (
                        res.file_rows + len(rows), res.affected + aff, res.skipped + skip, res.batches + 1)
                _sync_identity(cur, table, meta, header)
                res.seconds = time.perf_counter() - t0
                results.append(res)
                log.info("[%s] %d строк, затронуто %d, пропущено %d, %.2f с",
                         table, res.file_rows, res.affected, res.skipped, res.seconds)
        return results

    def _run_batched() -> list[TableLoadResult]:
        results = []
        for table, path in plan:
            t0 = time.perf_counter()
            res = TableLoadResult(table, 0, 0, 0, 0.0, batches=0)
            with write_connection() as conn:
                conn.autocommit = True          # границы транзакций задаём сами, по одной на порцию
                with conn.cursor() as cur:
                    meta = _table_meta(cur, table)
                    header, batches = _iter_csv_batches(path, batch_size)
                    _check_header(table, header, meta)
                    for bno, rows in enumerate(batches, 1):
                        def _work(rows=rows):
                            with conn.transaction():
                                cur.execute("SELECT set_config('lock_timeout', %s, true)", (f"{lock_timeout_ms}ms",))
                                return _stage_and_pour(cur, table, header, rows, meta, mode)

                        aff, skip = with_retry(_work, max_attempts=max_attempts, label=f"[{table}] порция {bno}",
                                               on_retry=lambda: setattr(res, "retries", res.retries + 1))
                        res.file_rows, res.affected, res.skipped, res.batches = (
                            res.file_rows + len(rows), res.affected + aff, res.skipped + skip, bno)
                        if pause:
                            time.sleep(pause)
                    _sync_identity(cur, table, meta, header)
            res.seconds = time.perf_counter() - t0
            results.append(res)
            log.info("[%s] итого %d строк, затронуто %d, пропущено %d, порций %d, повторов %d, %.2f с",
                     table, res.file_rows, res.affected, res.skipped, res.batches, res.retries, res.seconds)
        return results

    try:
        if strategy == "batched":
            return _run_batched()
        return with_retry(_run_staging, max_attempts=max_attempts, label="пакет")
    except psycopg.Error as e:
        raise DbError(_explain_db_error(e)) from e


def pattern_demo(rows: int = 30, hold_seconds: float = 3.0) -> list[TableLoadResult]:
    """
    Демонстрация 6.7 на настоящей блокировке: фоновый поток берёт на client
    блокировку ACCESS EXCLUSIVE, загрузчик упирается в lock_timeout (0,5 с),
    получает 55P03 и повторяет порцию с нарастающей задержкой; после снятия
    блокировки повтор проходит. В логе видны предупреждения о повторах.

    ВНИМАНИЕ: демо сохраняет rows синтетических клиентов (у batched нет
    пробного прогона) и требует права LOCK TABLE client (владелец схемы).
    """
    with tempfile.TemporaryDirectory() as tmp:
        generate_demo_batch(Path(tmp), rows=rows, seed=secrets.randbelow(10**6))
        locked, failure = threading.Event(), []

        def _blocker():
            try:
                with write_connection() as c, c.transaction():
                    c.execute("LOCK TABLE client IN ACCESS EXCLUSIVE MODE")
                    log.info("[блокировщик] таблица client заблокирована на %.0f с", hold_seconds)
                    locked.set()
                    time.sleep(hold_seconds)
                log.info("[блокировщик] блокировка снята")
            except Exception as e:      # noqa: BLE001: сообщим в основном потоке
                failure.append(e)
                locked.set()

        t = threading.Thread(target=_blocker, daemon=True)
        t.start()
        locked.wait(timeout=10)
        if failure:
            raise DbError(f"Не удалось взять блокировку для демо (нужны права владельца схемы): {failure[0]}")
        try:
            return batch_load(Path(tmp), ["client", "client_personal", "client_financials"],
                              strategy="batched", batch_size=10, pause=0.0,
                              lock_timeout_ms=500, max_attempts=6, commit=True)
        finally:
            t.join()


# =====================================================================
# 6.6. Проверка качества данных (строки, пропуски, дубли, бизнес-правила)
#   rows   число строк в таблицах и итог (задание: не меньше 1 млн строк);
#   nulls  пропуски в столбцах, допускающих NULL (WARN, если больше 50 %);
#   dups   дубли по ключам: PK (ограничение БД, ожидается 0) и "логические"
#          ключи без ограничения в БД (LOGICAL_KEYS);
#   refs   значение справочника относится к нужной категории (FK этого не
#          проверяет, tables_overview.md п. 2.13);
#   rules  правила между таблицами, в том числе главное правило проекта
#          "кредит не больше 50 % выручки за прошлый год" (триггер 4.2).
# Статусы: OK, WARN, FAIL (данные нарушают правило), ERROR (проверка не
# выполнилась), NO_ACCESS (у роли нет прав на таблицу: по матрице доступа это
# нормально, не ошибка), SKIP (объекта, например витрины, ещё нет).
# Проверки только читают, в отчёт попадают счётчики без значений, ПДн в нём нет.
# =====================================================================
LOGICAL_KEYS = [
    ("installments_payments", ("contract_id", "instalment_number"), "error",
     "номер платежа уникален внутри текущего договора"),
    ("installments_payments", ("prev_application_id", "instalment_version", "instalment_number"), "warn",
     "платежи по прошлым кредитам: в исходном датасете бывают повторы"),
    ("application", ("client_id", "application_date", "contract_type_ref_id", "amt_credit"), "warn",
     "возможная повторная заявка клиента"),
    ("previous_application", ("client_id", "contract_type_ref_id", "decision_date", "amt_application"), "warn",
     "возможная повторная прошлая заявка"),
    ("bureau", ("client_id", "credit_type_ref_id", "date_open", "amt_credit_sum"), "warn",
     "возможная повторная запись бюро"),
]
QUALITY_RULES = [
    ("contract_eq_application", "error",
     "SELECT count(*) FROM loan_contract lc JOIN application a USING (application_id) WHERE lc.loan_amount <> a.amt_credit"),
    ("loan_within_half_revenue", "error",
     "SELECT count(*) FROM loan_contract lc JOIN application a USING (application_id) "
     "JOIN client_financials f ON f.client_id = a.client_id AND f.fiscal_year = EXTRACT(YEAR FROM lc.issue_date)::int - 1 "
     "WHERE lc.loan_amount > 0.5 * f.revenue"),
    ("client_has_personal", "warn",
     "SELECT count(*) FROM client c LEFT JOIN client_personal p USING (client_id) WHERE p.client_id IS NULL"),
    ("client_has_financials", "warn",
     "SELECT count(*) FROM client c WHERE NOT EXISTS (SELECT 1 FROM client_financials f WHERE f.client_id = c.client_id)"),
    ("application_has_contract", "warn",
     "SELECT count(*) FROM application a WHERE NOT EXISTS (SELECT 1 FROM loan_contract lc WHERE lc.application_id = a.application_id)"),
    # витрина и серверная функция риска должны давать один уровень (пороги общие, Q7 и 4.1)
    ("mart_matches_risk_function", "warn",
     f"SELECT count(*) FROM (SELECT client_id, risk_level FROM {MART_NAME} ORDER BY client_id LIMIT 1000) m "
     "WHERE m.risk_level <> fn_credit_risk_level(m.client_id)"),
]


def _quality_status(e: psycopg.Error) -> str:
    if isinstance(e, psycopg.errors.InsufficientPrivilege):
        return "NO_ACCESS"
    if isinstance(e, (psycopg.errors.UndefinedFunction, psycopg.errors.UndefinedTable)):
        return "SKIP"
    return "ERROR"


def quality_report(tables: list[str] | None = None, out_path: Path | None = None) -> tuple[pd.DataFrame, bool]:
    """Проверяет качество данных, печатает отчёт и сохраняет CSV. Возвращает (отчёт, нет ли FAIL и ERROR)."""
    targets = list(tables) if tables else list(EXPECTED_TABLES)
    records, total_rows = [], 0

    def add(section, table, item, value, status):
        records.append(dict(section=section, table=table, item=item, value=value, status=status))

    def run(cur, conn, query) -> int:
        with conn.transaction():            # точка сохранения: ошибка не ломает остальные проверки
            cur.execute(query)
            return cur.fetchone()[0]

    with read_connection() as conn, conn.cursor() as cur:
        for table in targets:
            tbl = _table_ident(table)
            try:
                with conn.transaction():
                    cur.execute("SELECT attname FROM pg_attribute WHERE attrelid = to_regclass(%s) "
                                "AND attnum > 0 AND NOT attisdropped AND NOT attnotnull", (table,))
                    nullable = [r[0] for r in cur.fetchall()]
                    exprs = [sql.SQL("count(*)")] + [sql.SQL("count({})").format(sql.Identifier(c)) for c in nullable]
                    cur.execute(sql.SQL("SELECT {} FROM {}").format(sql.SQL(", ").join(exprs), tbl))
                    vals = cur.fetchone()
            except psycopg.Error as e:
                add("rows", table, "число строк", None, _quality_status(e))
                continue

            n = vals[0]
            total_rows += n
            add("rows", table, "число строк", n, "WARN" if n == 0 else "OK")
            for col, non_null in zip(nullable, vals[1:]):
                if (nulls := n - non_null) > 0:
                    pct = round(100 * nulls / n, 1)
                    add("nulls", table, f"{col} ({pct}%)", nulls, "WARN" if pct > 50 else "OK")
            pk_cols = _table_meta(cur, table).pk
            if pk_cols:
                pk_sql = sql.SQL(", ").join(map(sql.Identifier, pk_cols))
                dups = run(cur, conn, sql.SQL("SELECT count(*) FROM (SELECT 1 FROM {} GROUP BY {} "
                                              "HAVING count(*) > 1) d").format(tbl, pk_sql))
                add("dups", table, f"PK({','.join(pk_cols)})", dups, "OK" if dups == 0 else "FAIL")

        for table, cols, sev, note in LOGICAL_KEYS:
            if table not in targets:
                continue
            key_sql = sql.SQL(", ").join(map(sql.Identifier, cols))
            # GROUP BY склеивает все NULL в одну группу: у платежей по прошлым кредитам
            # contract_id = NULL, у платежей по договорам prev_application_id = NULL.
            # Строки с NULL в любом столбце ключа в проверке дублей не участвуют.
            not_null = sql.SQL(" AND ").join(sql.SQL("{} IS NOT NULL").format(sql.Identifier(c)) for c in cols)
            item = f"({','.join(cols)}) {note}"
            try:
                dups = run(cur, conn, sql.SQL("SELECT count(*) FROM (SELECT 1 FROM {} WHERE {} GROUP BY {} "
                                              "HAVING count(*) > 1) d").format(_table_ident(table), not_null, key_sql))
                add("dups", table, item, dups, "OK" if dups == 0 else ("FAIL" if sev == "error" else "WARN"))
            except psycopg.Error as e:
                add("dups", table, item, None, _quality_status(e))

        for table, pairs in REF_COLUMNS.items():
            if table not in targets:
                continue
            for col, category in pairs:
                item = f"{col} (категория {category})"
                try:
                    bad = run(cur, conn, sql.SQL("SELECT count(*) FROM {} x JOIN ref_dictionary r "
                                                 "ON r.ref_id = x.{} WHERE r.category <> {}").format(
                                                 _table_ident(table), sql.Identifier(col), sql.Literal(category)))
                    add("refs", table, item, bad, "OK" if bad == 0 else "FAIL")
                except psycopg.Error as e:
                    add("refs", table, item, None, _quality_status(e))

        for name, sev, query in QUALITY_RULES:
            if MART_NAME in query and tables:
                continue                    # правила по витрине только в полной проверке
            try:
                bad = run(cur, conn, query)
                add("rules", "rules", name, bad, "OK" if bad == 0 else ("FAIL" if sev == "error" else "WARN"))
            except psycopg.Error as e:
                add("rules", "rules", name, None, _quality_status(e))

    if not tables:
        add("rows", "ИТОГО", f"минимум {MIN_TOTAL_ROWS}", total_rows, "OK" if total_rows >= MIN_TOTAL_ROWS else "WARN")

    df = pd.DataFrame(records)
    refs_ok = ((df["section"] == "refs") & (df["status"] == "OK")).sum()
    print(df[~((df["section"] == "refs") & (df["status"] == "OK"))].to_string(index=False))
    print(f"\nСправочные ссылки без замечаний: {refs_ok} из {(df['section'] == 'refs').sum()}")
    print("Итог: " + ", ".join(f"{k}: {v}" for k, v in df["status"].value_counts().items()))
    out = Path(out_path) if out_path else EXPORT_DIR / f"quality_report_{datetime.now():%Y%m%d_%H%M%S}.csv"
    out.parent.mkdir(parents=True, exist_ok=True)
    df.to_csv(out, index=False, encoding="utf-8-sig")
    log.info("Отчёт качества сохранён: %s", out)
    return df, not df["status"].isin(["FAIL", "ERROR"]).any()


# =====================================================================
# Точка входа CLI
# =====================================================================
def main() -> int:
    parser = argparse.ArgumentParser(description="Доступ к БД Home Credit (этап 6)")
    sub = parser.add_subparsers(dest="cmd")
    sub.add_parser("check", help="проверка подключения (6.1, по умолчанию)")
    p_b = sub.add_parser("borrower", help="карточка заёмщика (6.2)")
    p_b.add_argument("client_id", type=int)
    p_b.add_argument("--anon", action="store_true", help="обезличенная строка из витрины (роль data_analyst)")
    sub.add_parser("injection-demo", help="демо защиты от SQL-инъекции (6.2)")
    p_t = sub.add_parser("tx-demo", help="демо транзакций и откатов (6.3)")
    p_t.add_argument("--commit", action="store_true", help="сохранить демо-клиента (по умолчанию откат)")
    p_e = sub.add_parser("export-mart", help="выгрузка витрины в pandas и CSV (6.4)")
    p_e.add_argument("--refresh", action="store_true", help="сначала обновить витрину")
    p_e.add_argument("--out", type=Path)
    p_d = sub.add_parser("batch-demo", help="генерация демо-CSV (6.5)")
    p_d.add_argument("--rows", type=int, default=100)
    p_d.add_argument("--seed", type=int, default=42)
    p_d.add_argument("--dir", type=Path, default=LOAD_DIR)
    p_l = sub.add_parser("batch-load", help="batch загрузка CSV (6.5, 6.7)")
    p_l.add_argument("--dir", type=Path, default=LOAD_DIR)
    p_l.add_argument("--tables", help="через запятую; по умолчанию все найденные файлы")
    p_l.add_argument("--strategy", choices=("staging", "batched"), default="staging")
    p_l.add_argument("--mode", choices=("insert", "upsert"), default="insert")
    p_l.add_argument("--batch-size", type=int, default=10_000)
    p_l.add_argument("--pause", type=float, default=0.1, help="пауза между порциями, с (batched)")
    p_l.add_argument("--lock-timeout", type=int, default=2000, help="lock_timeout порции, мс (batched)")
    p_l.add_argument("--max-attempts", type=int, default=5, help="попыток на порцию (batched)")
    p_l.add_argument("--commit", action="store_true", help="сохранить (по умолчанию пробный прогон)")
    p_q = sub.add_parser("quality", help="проверка качества данных (6.6)")
    p_q.add_argument("--tables", help="через запятую; по умолчанию все 13 таблиц")
    p_q.add_argument("--out", type=Path)
    p_p = sub.add_parser("pattern-demo", help="демо паттерна 6.7: ретраи на реальной блокировке")
    p_p.add_argument("--rows", type=int, default=30)
    p_p.add_argument("--hold", type=float, default=3.0, help="сколько секунд держать блокировку")

    args = parser.parse_args()
    try:
        if args.cmd == "borrower":
            print_borrower(get_borrower(args.client_id, anon=args.anon))
        elif args.cmd == "injection-demo":
            injection_demo()
        elif args.cmd == "tx-demo":
            transaction_demo(commit=args.commit)
        elif args.cmd == "export-mart":
            export_mart(args.out, refresh=args.refresh)
        elif args.cmd == "batch-demo":
            generate_demo_batch(args.dir, rows=args.rows, seed=args.seed)
        elif args.cmd == "batch-load":
            tbls = [t.strip() for t in args.tables.split(",")] if args.tables else None
            res = batch_load(args.dir, tbls, args.strategy, args.mode, args.commit, args.batch_size,
                             args.pause, args.lock_timeout, args.max_attempts)
            df = pd.DataFrame([r.__dict__ for r in res])
            df["seconds"] = df["seconds"].round(2)
            print(df.to_string(index=False))
            if not args.commit:
                print("Это пробный прогон: ничего не сохранено. Для сохранения добавьте --commit.")
        elif args.cmd == "quality":
            tbls = [t.strip() for t in args.tables.split(",")] if args.tables else None
            _, ok = quality_report(tbls, args.out)
            return 0 if ok else 1
        elif args.cmd == "pattern-demo":
            res = pattern_demo(rows=args.rows, hold_seconds=args.hold)
            df = pd.DataFrame([r.__dict__ for r in res])
            df["seconds"] = df["seconds"].round(2)
            print(df.to_string(index=False))
            print(f"Повторов после временных ошибок: {df['retries'].sum()}")
        else:
            return 0 if check_connection() else 1
        return 0
    except psycopg.errors.InsufficientPrivilege as e:
        log.error("Нет прав под текущей ролью: %s", str(e).splitlines()[0])
        log.error("Подсказка: data_analyst не читает client напрямую, используйте borrower N --anon "
                  "или export-mart (данные из витрины без ПДн).")
        return 1
    except (DbError, ValueError, psycopg.Error) as e:
        log.error("%s", e)
        return 1


if __name__ == "__main__":
    sys.exit(main())
