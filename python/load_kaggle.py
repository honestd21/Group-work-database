"""
load_kaggle.py: быстрая загрузка >= 1 млн строк из сырых CSV Home Credit в схему credit.
Использует потоковый COPY (psycopg 3) и настройки подключения из python/.env.

Запуск из корня репозитория:
    python python/load_kaggle.py --raw-dir "ПУТЬ_К_ПАПКЕ_С_CSV" --clients 50000 --max-payments 800000
"""

import argparse
import csv
import os
import random
import time
from datetime import date, timedelta
from pathlib import Path

import psycopg
from dotenv import load_dotenv

REF_DATE = date(2026, 1, 1)


def get_conn() -> psycopg.Connection:
    load_dotenv(Path(__file__).resolve().parent / ".env", override=False)
    schema = os.getenv("DB_SCHEMA", "credit")
    return psycopg.connect(
        host=os.getenv("DB_HOST", "localhost"),
        port=int(os.getenv("DB_PORT", "5432")),
        dbname=os.environ["DB_NAME"],
        user=os.environ["DB_USER"],
        password=os.environ["DB_PASSWORD"],
        options=f"-c search_path={schema}",
    )


def f_num(val: str, min_val: float | None = None, max_val: float | None = None) -> float | None:
    if not val or val == "NA":
        return None
    x = float(val)
    if min_val is not None and x < min_val:
        return None
    if max_val is not None and x > max_val:
        return None
    return x


def f_int(val: str, min_val: int | None = None) -> int | None:
    x = f_num(val)
    if x is None:
        return None
    i = int(round(x))
    return None if (min_val is not None and i < min_val) else i


def days_to_date(val: str) -> date | None:
    x = f_num(val)
    if x is None:
        return None
    # В Kaggle попадаются аномальные 365243 (означает NULL/нет даты)
    if abs(x) > 30000:
        return None
    return REF_DATE + timedelta(days=int(round(x)))


class RefCache:
    """Кэш и авто-добавление значений в ref_dictionary."""
    def __init__(self, cur: psycopg.Cursor):
        self.cur = cur
        self.cache: dict[tuple[str, str], int] = {}
        cur.execute("SELECT category, code, ref_id FROM ref_dictionary")
        for cat, code, rid in cur.fetchall():
            self.cache[(cat, code)] = rid

    def get(self, category: str, code: str | None) -> int | None:
        if not code or code in ("XNA", "XAP", "NA"):
            return None
        code = code.strip()[:80]
        key = (category, code)
        if key not in self.cache:
            self.cur.execute(
                "INSERT INTO ref_dictionary (category, code) VALUES (%s, %s) "
                "ON CONFLICT (category, code) DO UPDATE SET code = EXCLUDED.code RETURNING ref_id",
                (category, code),
            )
            self.cache[key] = self.cur.fetchone()[0]
        return self.cache[key]


def copy_rows(cur: psycopg.Cursor, table: str, cols: list[str], rows) -> int:
    col_sql = ", ".join(cols)
    cnt = 0
    with cur.copy(f"COPY {table} ({col_sql}) FROM STDIN") as cp:
        for r in rows:
            cp.write_row(r)
            cnt += 1
    return cnt


def load_all(raw_dir: Path, max_clients: int, max_payments: int, seed: int) -> None:
    t0 = time.perf_counter()
    rng = random.Random(seed)

    app_csv = raw_dir / "application_train.csv"
    prev_csv = raw_dir / "previous_application.csv"
    bureau_csv = raw_dir / "bureau.csv"
    inst_csv = raw_dir / "installments_payments.csv"
    for p in (app_csv, prev_csv, bureau_csv, inst_csv):
        if not p.exists():
            raise FileNotFoundError(f"Не найден файл: {p}")

    with get_conn() as conn, conn.cursor() as cur:
        # Очистка перед повторной загрузкой
        cur.execute(
            "TRUNCATE installments_payments, bureau, previous_application, guarantor, "
            "collateral, loan_contract, application_housing, application, "
            "client_financials, client_personal, client, ref_dictionary RESTART IDENTITY CASCADE"
        )
        refs = RefCache(cur)

        # Базовые справочные коды
        ct_phys = refs.get("client_type", "физлицо")
        ct_ip = refs.get("client_type", "ИП")
        st_active = refs.get("loan_status", "действует")
        st_closed = refs.get("loan_status", "закрыт")
        st_overdue = refs.get("loan_status", "просрочен")
        st_pending = refs.get("loan_status", "ожидает утверждения")
        col_types = [refs.get("collateral_type", c) for c in ("недвижимость", "автомобиль", "депозит")]
        rel_types = [refs.get("guarantor_relation", r) for r in ("родственник", "друг", "коллега")]

        # 1. Читаем application_train.csv и готовим client + application + contract + синтетику
        clients, personals, financials = [], [], []
        apps, housings, contracts, collaterals, guarantors, cur_payments = [], [], [], [], [], []
        sk_to_client: dict[int, int] = {}

        with open(app_csv, newline="", encoding="utf-8") as f:
            reader = csv.DictReader(f)
            cid = 0
            for row in reader:
                if cid >= max_clients:
                    break
                gender = row["CODE_GENDER"]
                if gender not in ("M", "F"):
                    continue
                inc = f_num(row["AMT_INCOME_TOTAL"], min_val=0.01)
                cred = f_num(row["AMT_CREDIT"], min_val=0.01)
                if inc is None or cred is None:
                    continue

                cid += 1
                sk_id = int(row["SK_ID_CURR"])
                sk_to_client[sk_id] = cid

                bdate = days_to_date(row["DAYS_BIRTH"])
                byear = min(2008, max(1920, bdate.year if bdate else 1985))
                ctype = ct_ip if row["NAME_INCOME_TYPE"] == "Businessman" else ct_phys
                edu = refs.get("education", row["NAME_EDUCATION_TYPE"]) or refs.get("education", "Secondary")
                fam = refs.get("family_status", row["NAME_FAMILY_STATUS"]) or refs.get("family_status", "Single")
                inc_t = refs.get("income_type", row["NAME_INCOME_TYPE"]) or refs.get("income_type", "Working")
                occ = refs.get("occupation", row["OCCUPATION_TYPE"])
                cnt_ch = f_int(row["CNT_CHILDREN"], min_val=0) or 0
                own_car = row["FLAG_OWN_CAR"] == "Y"
                own_realty = row["FLAG_OWN_REALTY"] == "Y"

                clients.append((cid, ctype, gender, byear, edu, fam, inc_t, occ, cnt_ch, own_car, own_realty, date(2025, 1, 15)))
                personals.append((
                    cid, f"Иванов{cid}", "Алексей", "Сергеевич",
                    f"{4500000000 + cid:010d}", f"+79{cid:09d}",
                    f"client{cid}@example.com", f"г. Москва, ул. Примерная, д. {cid % 200 + 1}",
                ))

                # Выручка >= 2 * loan_amount (чтобы не нарушать правило 50%)
                revenue = round(max(inc * 2.5, cred * rng.uniform(2.05, 4.5)), 2)
                net_profit = round(revenue * rng.uniform(-0.05, 0.35), 2)
                financials.append((cid, 2025, revenue, net_profit))

                ct_ref = refs.get("contract_type", row["NAME_CONTRACT_TYPE"]) or refs.get("contract_type", "Cash loans")
                app_date = date(2026, 1, 1) + timedelta(days=rng.randint(0, 150))
                annuity = f_num(row["AMT_ANNUITY"], min_val=0.01)
                goods = f_num(row["AMT_GOODS_PRICE"], min_val=0.01)
                fam_m = f_int(row["CNT_FAM_MEMBERS"], min_val=1)
                reg_rat = f_int(row["REGION_RATING_CLIENT"])
                reg_rat = reg_rat if reg_rat in (1, 2, 3) else 2
                target = 1 if row["TARGET"] == "1" else 0

                apps.append((
                    sk_id, cid, ct_ref, app_date, round(inc, 2), round(cred, 2),
                    round(annuity, 2) if annuity else None, round(goods, 2) if goods else None,
                    fam_m, reg_rat, f_num(row["REGION_POPULATION_RELATIVE"], 0, 1),
                    f_num(row["EXT_SOURCE_1"], 0, 1), f_num(row["EXT_SOURCE_2"], 0, 1),
                    f_num(row["EXT_SOURCE_3"], 0, 1), f_int(row["AMT_REQ_CREDIT_BUREAU_YEAR"], 0), target,
                ))

                emerg = True if row["EMERGENCYSTATE_MODE"] == "Yes" else (False if row["EMERGENCYSTATE_MODE"] == "No" else None)
                housings.append((
                    sk_id, refs.get("housing_type", row["NAME_HOUSING_TYPE"]),
                    refs.get("walls_material", row["WALLSMATERIAL_MODE"]),
                    refs.get("house_type", row["HOUSETYPE_MODE"]),
                    f_num(row["APARTMENTS_AVG"], 0, 1), f_num(row["LIVINGAREA_AVG"], 0, 1),
                    f_num(row["TOTALAREA_MODE"], 0, 1), f_num(row["FLOORSMAX_AVG"], 0, 1),
                    f_num(row["ELEVATORS_AVG"], 0, 1), f_num(row["YEARS_BUILD_AVG"], 0, 1), emerg,
                ))

                # Договор (1:1 с заявкой)
                issue_date = app_date + timedelta(days=rng.randint(1, 10))
                term = max(6, min(120, int(round(cred / annuity)))) if annuity else rng.choice((12, 24, 36, 60))
                rate = round(rng.uniform(11.5, 24.9), 2)
                if target == 1:
                    st = st_overdue
                    out_amt = round(cred * rng.uniform(0.3, 0.95), 2)
                else:
                    r = rng.random()
                    if r < 0.25:
                        st, out_amt = st_closed, 0.0
                    elif r < 0.95:
                        st, out_amt = st_active, round(cred * rng.uniform(0.1, 0.9), 2)
                    else:
                        st, out_amt = st_pending, round(cred, 2)
                contracts.append((cid, sk_id, f"LC-2026-{cid:06d}", issue_date, round(cred, 2), rate, term, out_amt, st))

                # Залог (~70% договоров, часть недообеспечена < 80% для Q2)
                if rng.random() < 0.70:
                    val = round((goods or cred) * rng.uniform(0.45, 1.35), 2)
                    collaterals.append((cid, rng.choice(col_types), max(1.0, val), issue_date))

                # Поручитель (~30% договоров)
                if rng.random() < 0.30:
                    guarantors.append((
                        cid, f"Петров{cid}", "Дмитрий", "Игоревич",
                        f"{5500000000 + cid:010d}", f"+79{cid + 100000000:09d}"[:12], rng.choice(rel_types),
                    ))

                # Текущие платежи (4 платежа на договор для Q4)
                pay_amt = round(annuity or (cred / term), 2)
                for num in range(1, 5):
                    due = issue_date + timedelta(days=30 * num)
                    if due > date.today():
                        continue
                    if st == st_overdue and num >= 3:
                        pdate = due + timedelta(days=rng.randint(10, 120)) if rng.random() < 0.5 else None
                        pamt = pay_amt if pdate else None
                    else:
                        pdate = due + timedelta(days=rng.randint(-3, 5))
                        pamt = pay_amt
                    cur_payments.append((None, cid, 1, num, due, pdate, pay_amt, pamt))

        print(f"client: {copy_rows(cur, 'client', ['client_id','client_type_ref_id','gender','birth_year','education_ref_id','family_status_ref_id','income_type_ref_id','occupation_ref_id','cnt_children','own_car','own_realty','created_at'], clients)}")
        print(f"client_personal: {copy_rows(cur, 'client_personal', ['client_id','last_name','first_name','middle_name','passport_no','phone','email','registration_address'], personals)}")
        print(f"client_financials: {copy_rows(cur, 'client_financials', ['client_id','fiscal_year','revenue','net_profit'], financials)}")
        print(f"application: {copy_rows(cur, 'application', ['application_id','client_id','contract_type_ref_id','application_date','amt_income_total','amt_credit','amt_annuity','amt_goods_price','cnt_fam_members','region_rating','region_population_relative','ext_source_1','ext_source_2','ext_source_3','bureau_enquiries_cnt','target'], apps)}")
        print(f"application_housing: {copy_rows(cur, 'application_housing', ['application_id','housing_type_ref_id','walls_material_ref_id','house_type_ref_id','apartments_avg','living_area_avg','total_area_mode','floors_max_avg','elevators_avg','years_build_avg','emergency_state'], housings)}")
        print(f"loan_contract: {copy_rows(cur, 'loan_contract', ['contract_id','application_id','contract_number','issue_date','loan_amount','interest_rate','term_months','outstanding_amount','status_ref_id'], contracts)}")
        print(f"collateral: {copy_rows(cur, 'collateral', ['contract_id','collateral_type_ref_id','appraised_value','appraisal_date'], collaterals)}")
        print(f"guarantor: {copy_rows(cur, 'guarantor', ['contract_id','last_name','first_name','middle_name','passport_no','phone','relation_ref_id'], guarantors)}")

        # 2. previous_application.csv
        prev_ids: set[int] = set()
        prev_rows = []
        with open(prev_csv, newline="", encoding="utf-8") as f:
            for row in csv.DictReader(f):
                sk_curr = int(row["SK_ID_CURR"])
                cid = sk_to_client.get(sk_curr)
                if not cid:
                    continue
                pid = int(row["SK_ID_PREV"])
                if pid in prev_ids:
                    continue
                ddate = days_to_date(row["DAYS_DECISION"])
                if not ddate:
                    continue
                prev_ids.add(pid)
                prev_rows.append((
                    pid, cid,
                    refs.get("contract_type", row["NAME_CONTRACT_TYPE"]) or refs.get("contract_type", "Consumer loans"),
                    refs.get("prev_contract_status", row["NAME_CONTRACT_STATUS"]) or refs.get("prev_contract_status", "Approved"),
                    refs.get("reject_reason", row["CODE_REJECT_REASON"]),
                    refs.get("goods_category", row["NAME_GOODS_CATEGORY"]),
                    ddate, f_num(row["AMT_APPLICATION"], 0), f_num(row["AMT_CREDIT"], 0),
                    f_num(row["AMT_ANNUITY"], 0), f_int(row["CNT_PAYMENT"], 1),
                ))
        print(f"previous_application: {copy_rows(cur, 'previous_application', ['prev_application_id','client_id','contract_type_ref_id','status_ref_id','reject_reason_ref_id','goods_category_ref_id','decision_date','amt_application','amt_credit','amt_annuity','cnt_payment'], prev_rows)}")
        del prev_rows

        # 3. bureau.csv
        bureau_rows = []
        seen_bureau: set[int] = set()
        with open(bureau_csv, newline="", encoding="utf-8") as f:
            for row in csv.DictReader(f):
                cid = sk_to_client.get(int(row["SK_ID_CURR"]))
                if not cid:
                    continue
                bid = int(row["SK_ID_BUREAU"])
                if bid in seen_bureau:
                    continue
                dopen = days_to_date(row["DAYS_CREDIT"])
                if not dopen:
                    continue
                seen_bureau.add(bid)
                bureau_rows.append((
                    bid, cid,
                    refs.get("credit_active", row["CREDIT_ACTIVE"]) or refs.get("credit_active", "Closed"),
                    refs.get("credit_type", row["CREDIT_TYPE"]) or refs.get("credit_type", "Consumer credit"),
                    dopen, days_to_date(row["DAYS_CREDIT_ENDDATE"]),
                    f_num(row["AMT_CREDIT_SUM"], 0), f_num(row["AMT_CREDIT_SUM_DEBT"], 0),
                    f_num(row["AMT_CREDIT_SUM_OVERDUE"], 0),
                    f_int(row["CREDIT_DAY_OVERDUE"], 0) or 0,
                    f_int(row["CNT_CREDIT_PROLONG"], 0) or 0,
                ))
        print(f"bureau: {copy_rows(cur, 'bureau', ['bureau_id','client_id','credit_active_ref_id','credit_type_ref_id','date_open','date_end_planned','amt_credit_sum','amt_credit_sum_debt','amt_credit_sum_overdue','credit_day_overdue','cnt_credit_prolong'], bureau_rows)}")
        del bureau_rows

        # 4. installments_payments.csv + текущие платежи
        def iter_payments():
            yield from cur_payments
            loaded = 0
            with open(inst_csv, newline="", encoding="utf-8") as f:
                for row in csv.DictReader(f):
                    if loaded >= max_payments:
                        break
                    pid = int(row["SK_ID_PREV"])
                    if pid not in prev_ids:
                        continue
                    inum = f_int(row["NUM_INSTALMENT_NUMBER"], 1)
                    due = days_to_date(row["DAYS_INSTALMENT"])
                    amt_i = f_num(row["AMT_INSTALMENT"], 0)
                    if inum is None or due is None or amt_i is None:
                        continue
                    iver = f_int(row["NUM_INSTALMENT_VERSION"], 0) or 0
                    pdate = days_to_date(row["DAYS_ENTRY_PAYMENT"])
                    amt_p = f_num(row["AMT_PAYMENT"], 0) if pdate else None
                    yield (pid, None, iver, inum, due, pdate, round(amt_i, 2), round(amt_p, 2) if amt_p is not None else None)
                    loaded += 1

        n_pay = copy_rows(cur, "installments_payments",
                          ["prev_application_id", "contract_id", "instalment_version", "instalment_number",
                           "due_date", "payment_date", "amt_instalment", "amt_payment"],
                          iter_payments())
        print(f"installments_payments: {n_pay} (из них текущих: {len(cur_payments)})")

        # Синхронизация IDENTITY-счётчиков
        for tbl, col in (("client", "client_id"), ("application", "application_id"), ("loan_contract", "contract_id")):
            cur.execute(f"SELECT setval(pg_get_serial_sequence('{tbl}', '{col}'), COALESCE(max({col}), 1), true) FROM {tbl}")

        conn.commit()
    print(f"Готово за {time.perf_counter() - t0:.1f} с")


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--raw-dir", type=Path, required=True, help="Папка с сырыми CSV Kaggle")
    p.add_argument("--clients", type=int, default=50000, help="Сколько клиентов загрузить (по умолчанию 50000)")
    p.add_argument("--max-payments", type=int, default=800000, help="Максимум прошлых платежей из CSV")
    p.add_argument("--seed", type=int, default=42)
    args = p.parse_args()
    load_all(args.raw_dir, args.clients, args.max_payments, args.seed)
