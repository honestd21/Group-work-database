-- =====================================================================
-- queries.sql: аналитические запросы и витрина данных (этап 3)
-- СУБД: PostgreSQL 16+, схема credit
--
-- 8 пунктов: Q1-Q6 аналитические запросы, Q7 материализованное
-- представление mv_borrower_risk, Q8 обновление и чтение витрины.
--
-- Соответствие заданию:
--   Q1  CTE + JOIN: ТОП-5 заёмщиков по чистой прибыли за последний год
--       с суммой непогашенных кредитов                       (обязательный 1)
--   Q2  CTE + оконная функция: договоры с обеспечением < 80 %
--       суммы кредита                                        (обязательный 2)
--   Q3  JOIN + GROUP BY: статистика по статусам договоров    (на выбор, 3)
--   Q4  оконные функции: доля просрочек по платежам текущих договоров
--   Q5  JOIN + GROUP BY + HAVING: доля target = 1 по обобщённым группам клиентов
--   Q6  CTE + JOIN + окно: факторы риска (прошлые отказы, просрочки в бюро)
--   Q7  CREATE MATERIALIZED VIEW mv_borrower_risk            (обязательный 5)
--   Q8  REFRESH MATERIALIZED VIEW и чтение витрины
--
-- Источники: docs/analysis/tables_overview.md, data_map.md,
--            data_classification.md, access_matrix.md, db_roles.md,
--            data_protection.md.
--
-- Порядок запуска проекта: schema.sql, seed.sql, triggers_functions.sql,
-- roles.sql, queries.sql. Файл запускается суперпользователем: для Q7 нужен
-- SET ROLE schema_owner, а представление v_client_anon, на котором стоит
-- витрина, создаётся в roles.sql.
--
-- Q1-Q6 и чтение витрины в Q8 написаны так, чтобы работать под ролью
-- data_analyst (access_matrix.md): таблица client и ПДн не используются,
-- клиент берётся только через v_client_anon, отчёты по группам идут
-- с условием HAVING count(*) >= 5 (data_protection.md, п. 1.4). Проверка:
--   SET ROLE data_analyst;  -- выполнить Q1-Q6, затем RESET ROLE;
--
-- Допущения (коды справочника ref_dictionary):
--   loan_status          : «ожидает утверждения», «действует», «закрыт», «просрочен»
--                          (db_roles.md, допущение 7);
--   prev_contract_status : 'Refused' (отказ), значение из NAME_CONTRACT_STATUS;
--   credit_active        : 'Active' (действующий кредит в бюро), значение из CREDIT_ACTIVE.
-- Непогашенным считается долг по договорам в статусах «действует» и «просрочен»:
-- «ожидает утверждения» ещё не выдан, «закрыт» уже погашен.
-- «Последний год» = максимальный fiscal_year в client_financials (в проекте
-- хранится один год, 2025: tables_overview.md, п. 2.3).
-- =====================================================================

SET search_path = credit;

-- =====================================================================
-- Q1. ТОП-5 заёмщиков по чистой прибыли за последний год
--     и общая сумма их непогашенных кредитов (CTE + JOIN)
-- Цель: показать самых прибыльных заёмщиков и их текущую долговую нагрузку.
-- Заёмщик обозначен псевдонимом client_id (ФИО у аналитика нет доступа).
-- Договоры клиента находятся через application.client_id, поэтому у клиента
-- может быть несколько договоров. Заёмщик без непогашенных договоров
-- остаётся в выдаче с нулевым долгом (LEFT JOIN + COALESCE).
-- Индекс: idx_client_fin_year_profit (fiscal_year, net_profit DESC, client_id)
-- INCLUDE (revenue) даёт выборку верхних строк за год без полной сортировки.
-- =====================================================================
WITH last_year AS (
    SELECT max(fiscal_year) AS fy
    FROM client_financials
),
top5 AS (
    SELECT f.client_id,
           f.fiscal_year,
           f.revenue,
           f.net_profit
    FROM client_financials f
    JOIN last_year ly ON ly.fy = f.fiscal_year
    ORDER BY f.net_profit DESC, f.client_id
    LIMIT 5
),
debt AS (
    SELECT a.client_id,
           count(*)                   AS contracts_cnt,
           sum(lc.outstanding_amount) AS outstanding_total
    FROM top5 t
    JOIN application    a  ON a.client_id       = t.client_id
    JOIN loan_contract  lc ON lc.application_id = a.application_id
    JOIN ref_dictionary s  ON s.ref_id          = lc.status_ref_id
                          AND s.category        = 'loan_status'
    WHERE s.code IN ('действует', 'просрочен')
    GROUP BY a.client_id
)
SELECT t.client_id,
       t.fiscal_year,
       t.revenue,
       t.net_profit,
       COALESCE(d.contracts_cnt, 0)      AS active_contracts_cnt,
       COALESCE(d.outstanding_total, 0)  AS outstanding_total
FROM top5 t
LEFT JOIN debt d ON d.client_id = t.client_id
ORDER BY t.net_profit DESC, t.client_id;

-- =====================================================================
-- Q2. Договоры, где сумма обеспечения меньше 80 % суммы кредита
--     (CTE + оконная функция)
-- Цель: выявить недообеспеченные кредиты. Договоры без залога тоже попадают
-- в выборку (обеспечение = 0): норма «не меньше 80 %» описана в
-- tables_overview.md, п. 2.7; на уровне триггера это не блокируется.
-- CTE col_sum суммирует залог по договору (покрывающий индекс
-- idx_collateral_contract_id), оконная функция RANK ранжирует договоры
-- по размеру недостающего обеспечения.
-- =====================================================================
WITH col_sum AS (
    SELECT contract_id,
           sum(appraised_value) AS collateral_total
    FROM collateral
    GROUP BY contract_id
),
coverage AS (
    SELECT lc.contract_id,
           lc.application_id,
           lc.contract_number,
           lc.loan_amount,
           COALESCE(cs.collateral_total, 0) AS collateral_total
    FROM loan_contract lc
    LEFT JOIN col_sum cs ON cs.contract_id = lc.contract_id
)
SELECT cv.contract_id,
       cv.contract_number,
       cv.loan_amount,
       cv.collateral_total,
       round(100.0 * cv.collateral_total / cv.loan_amount, 1)  AS coverage_pct,
       round(0.8 * cv.loan_amount - cv.collateral_total, 2)    AS shortfall,
       rank() OVER (ORDER BY 0.8 * cv.loan_amount - cv.collateral_total DESC)
                                                               AS shortfall_rank
FROM coverage cv
WHERE cv.collateral_total < 0.8 * cv.loan_amount
ORDER BY shortfall_rank, cv.contract_id;

-- =====================================================================
-- Q3. Статистика по статусам и типам продукта (JOIN + GROUP BY)
-- Цель: сколько договоров в каждом статусе, на какую сумму выданы, сколько
-- долга осталось и какова средняя ставка. Отчёт из списка задач аналитика
-- (access_matrix.md, роль 4). Тип продукта (Cash / Revolving) берётся из
-- заявки; значения статуса и типа расшифровываются через ref_dictionary.
-- =====================================================================
SELECT st.code                                    AS contract_status,
       ct.code                                    AS product_type,
       count(*)                                   AS contracts_cnt,
       sum(lc.loan_amount)                        AS loan_total,
       sum(lc.outstanding_amount)                 AS outstanding_total,
       round(100.0 * sum(lc.outstanding_amount)
                   / sum(lc.loan_amount), 1)      AS outstanding_pct,
       round(avg(lc.interest_rate), 2)            AS avg_rate,
       round(avg(lc.term_months), 1)              AS avg_term_months
FROM loan_contract lc
JOIN application    a  ON a.application_id = lc.application_id
JOIN ref_dictionary st ON st.ref_id        = lc.status_ref_id
                      AND st.category      = 'loan_status'
JOIN ref_dictionary ct ON ct.ref_id        = a.contract_type_ref_id
                      AND ct.category      = 'contract_type'
GROUP BY st.code, ct.code
ORDER BY contracts_cnt DESC, st.code, ct.code;

-- =====================================================================
-- Q4. Доля просрочек по платежам текущих договоров по месяцам
--     (оконные функции)
-- Цель: динамика платёжной дисциплины. Платёж считается просроченным,
-- если внесён позже срока или не внесён к текущей дате; «тяжёлая»
-- просрочка (> 90 дней) использует то же правило, что fn_refresh_target
-- при переводе application.target в 1. Оконная функция AVG считает
-- скользящее среднее доли просрочек за три месяца.
-- Условие contract_id IS NOT NULL нужно и для частичного покрывающего индекса
-- idx_installments_contract_due: платежи по прошлым кредитам в него не входят.
-- =====================================================================
WITH monthly AS (
    SELECT date_trunc('month', p.due_date)::date                       AS due_month,
           count(*)                                                    AS payments_cnt,
           count(*) FILTER (WHERE COALESCE(p.payment_date, current_date) > p.due_date)
                                                                       AS late_cnt,
           count(*) FILTER (WHERE COALESCE(p.payment_date, current_date) - p.due_date > 90)
                                                                       AS severe_late_cnt
    FROM installments_payments p
    WHERE p.contract_id IS NOT NULL
      AND p.due_date <= current_date
    GROUP BY 1
)
SELECT m.due_month,
       m.payments_cnt,
       m.late_cnt,
       m.severe_late_cnt,
       round(100.0 * m.late_cnt / m.payments_cnt, 2)                   AS late_pct,
       round(avg(100.0 * m.late_cnt / m.payments_cnt)
             OVER (ORDER BY m.due_month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 2)
                                                                       AS late_pct_3m_avg
FROM monthly m
ORDER BY m.due_month;

-- =====================================================================
-- Q5. Доля заявок с проблемами по платежам (target = 1) по группам клиентов
--     (JOIN + GROUP BY + HAVING)
-- Цель: выявить обобщённые группы заёмщиков с повышенным риском. Клиент
-- берётся из v_client_anon (возрастная группа, укрупнённая профессия):
-- таблица client аналитику недоступна. Группы меньше 5 записей скрываются
-- (порог k = 5, data_protection.md, п. 1.4).
-- Срок наблюдения: только заявки со сроком не менее 6 месяцев (180 дней
-- с issue_date) либо по закрытым договорам, иначе свежие заявки
-- с DEFAULT 0 выглядели бы подтверждённо хорошими (tables_overview.md, п. 2.4).
-- =====================================================================
SELECT v.age_group,
       v.occupation_group,
       count(*)                                  AS applications_cnt,
       sum(a.target)                             AS problem_cnt,
       round(100.0 * avg(a.target), 2)           AS problem_pct
FROM application a
JOIN v_client_anon  v  ON v.client_id       = a.client_id
JOIN loan_contract  lc ON lc.application_id = a.application_id
JOIN ref_dictionary st ON st.ref_id         = lc.status_ref_id
                      AND st.category       = 'loan_status'
WHERE st.code <> 'ожидает утверждения'
  AND (st.code = 'закрыт' OR lc.issue_date <= current_date - 180)
GROUP BY v.age_group, v.occupation_group
HAVING count(*) >= 5
ORDER BY problem_pct DESC, v.age_group, v.occupation_group;

-- =====================================================================
-- Q6. Факторы риска: прошлые отказы и просрочки в бюро (CTE + JOIN + окно)
-- Цель: проверить, как история клиента (отказы в Home Credit, просрочка
-- по кредитам в других организациях) связана с долей target = 1. Это
-- признаки для скоринговой модели (domain_description.md, п. 4).
-- Оконная функция sum(...) OVER () считает общую долю по показанным
-- группам, чтобы сравнить с ней каждую группу. Она выполняется после
-- HAVING, поэтому группы меньше 5 записей в общую долю не входят
-- (на мини-данных это 36,36 %, а по всем допустимым заявкам 31,25 %).
-- Те же правила срока наблюдения и порога k = 5, что в Q5.
-- =====================================================================
WITH refusals AS (
    SELECT pa.client_id,
           count(*) AS refused_cnt
    FROM previous_application pa
    JOIN ref_dictionary ps ON ps.ref_id   = pa.status_ref_id
                          AND ps.category = 'prev_contract_status'
    WHERE ps.code = 'Refused'
    GROUP BY pa.client_id
),
bureau_overdue AS (
    SELECT b.client_id,
           max(b.credit_day_overdue) AS max_overdue_days
    FROM bureau b
    GROUP BY b.client_id
)
SELECT CASE WHEN COALESCE(r.refused_cnt, 0) = 0 THEN '0 отказов'
            WHEN r.refused_cnt = 1              THEN '1 отказ'
            ELSE '2+ отказов' END                          AS refusals_group,
       CASE WHEN COALESCE(bo.max_overdue_days, 0) > 0
            THEN 'есть просрочка в бюро'
            ELSE 'нет просрочки в бюро' END                AS bureau_group,
       count(*)                                            AS applications_cnt,
       sum(a.target)                                       AS problem_cnt,
       round(100.0 * avg(a.target), 2)                     AS problem_pct,
       round(100.0 * sum(sum(a.target)) OVER ()
                   / sum(count(*))      OVER (), 2)        AS overall_problem_pct
FROM application a
JOIN loan_contract  lc ON lc.application_id = a.application_id
JOIN ref_dictionary st ON st.ref_id         = lc.status_ref_id
                      AND st.category       = 'loan_status'
LEFT JOIN refusals       r  ON r.client_id  = a.client_id
LEFT JOIN bureau_overdue bo ON bo.client_id = a.client_id
WHERE st.code <> 'ожидает утверждения'
  AND (st.code = 'закрыт' OR lc.issue_date <= current_date - 180)
GROUP BY 1, 2
HAVING count(*) >= 5
ORDER BY 1, 2;

-- =====================================================================
-- Q7. Материализованное представление mv_borrower_risk (витрина данных)
-- Цель: одна строка на заёмщика с финансовыми показателями за последний год,
-- кредитной нагрузкой и уровнем риска. Объединяет заёмщиков, их финансы
-- и кредитную нагрузку, чтобы аналитик не собирал это каждый раз заново.
-- Признаки клиента обобщены так же, как в v_client_anon (возрастная группа,
-- укрупнённая профессия, число детей «3+»): витрина строится поверх этого
-- представления, поэтому ПДн и точные значения в неё не попадают.
-- Создаётся от имени schema_owner (access_matrix.md, примечание 7), читает
-- её data_analyst, обновляет только job_service через fn_refresh_borrower_risk.
-- Уровень риска по отношению непогашенного долга к выручке:
--   NO_DATA : нет финансовых данных за последний год или выручка = 0;
--   HIGH    : debt_to_revenue >= 0.40;
--   MEDIUM  : debt_to_revenue >= 0.20;
--   LOW     : ниже 0.20.
-- Пороги и расчёт долга (договоры «действует» и «просрочен», без долга по
-- бюро) должны совпадать с fn_credit_risk_level (triggers_functions.sql).
-- Кредитная нагрузка в бюро показана отдельным столбцом и в риск не входит.
-- =====================================================================
SET ROLE schema_owner;

DROP MATERIALIZED VIEW IF EXISTS mv_borrower_risk;

CREATE MATERIALIZED VIEW mv_borrower_risk AS
WITH last_year AS (
    SELECT max(fiscal_year) AS fy
    FROM client_financials
),
fin AS (
    SELECT f.client_id,
           f.fiscal_year,
           f.revenue,
           f.net_profit
    FROM client_financials f
    JOIN last_year ly ON ly.fy = f.fiscal_year
),
debt AS (
    SELECT a.client_id,
           count(*)                   AS active_contracts_cnt,
           count(*) FILTER (WHERE s.code = 'просрочен')
                                      AS overdue_contracts_cnt,
           sum(lc.outstanding_amount) AS outstanding_debt
    FROM application    a
    JOIN loan_contract  lc ON lc.application_id = a.application_id
    JOIN ref_dictionary s  ON s.ref_id          = lc.status_ref_id
                          AND s.category        = 'loan_status'
    WHERE s.code IN ('действует', 'просрочен')
    GROUP BY a.client_id
),
bureau_debt AS (
    SELECT b.client_id,
           sum(b.amt_credit_sum_debt) AS bureau_active_debt
    FROM bureau b
    JOIN ref_dictionary ca ON ca.ref_id   = b.credit_active_ref_id
                          AND ca.category = 'credit_active'
    WHERE ca.code = 'Active'
    GROUP BY b.client_id
)
SELECT v.client_id,
       v.gender,
       v.age_group,
       v.occupation_group,
       v.children_group,
       fin.fiscal_year,
       fin.revenue,
       fin.net_profit,
       COALESCE(d.active_contracts_cnt, 0)           AS active_contracts_cnt,
       COALESCE(d.overdue_contracts_cnt, 0)          AS overdue_contracts_cnt,
       COALESCE(d.outstanding_debt, 0)               AS outstanding_debt,
       COALESCE(bd.bureau_active_debt, 0)            AS bureau_active_debt,
       round(COALESCE(d.outstanding_debt, 0)
             / NULLIF(fin.revenue, 0), 4)            AS debt_to_revenue,
       CASE WHEN fin.revenue IS NULL OR fin.revenue = 0 THEN 'NO_DATA'
            WHEN COALESCE(d.outstanding_debt, 0) / fin.revenue >= 0.40 THEN 'HIGH'
            WHEN COALESCE(d.outstanding_debt, 0) / fin.revenue >= 0.20 THEN 'MEDIUM'
            ELSE 'LOW' END                           AS risk_level
FROM v_client_anon v
LEFT JOIN fin          ON fin.client_id = v.client_id
LEFT JOIN debt        d  ON d.client_id  = v.client_id
LEFT JOIN bureau_debt bd ON bd.client_id = v.client_id
WITH DATA;

COMMENT ON MATERIALIZED VIEW mv_borrower_risk IS
    'Витрина: заёмщики (обобщённые признаки), выручка и прибыль за последний год, кредитная нагрузка, уровень риска. Коммерческая тайна; читает data_analyst, обновляет job_service через fn_refresh_borrower_risk';

-- Право чтения выдаётся сразу после создания витрины (db_roles.md, раздел 6).
-- Права на REFRESH нет ни у одной бизнес-роли.
GRANT SELECT ON mv_borrower_risk TO data_analyst;

-- Уникальный индекс обязателен для REFRESH ... CONCURRENTLY, который выполняет
-- fn_refresh_borrower_risk (triggers_functions.sql): без него обновление
-- падает с ошибкой 55000. В витрине одна строка на клиента (v_client_anon).
CREATE UNIQUE INDEX IF NOT EXISTS uq_mv_borrower_risk_client
    ON mv_borrower_risk (client_id);

-- =====================================================================
-- Q8. Обновление и чтение витрины
-- Цель: показать команду обновления и пример запроса к витрине.
-- Обновление выполняет владелец (здесь продолжается SET ROLE schema_owner).
-- В эксплуатации витрину по расписанию обновляет job_service:
--   SELECT fn_refresh_borrower_risk();
-- Обычный REFRESH на время работы блокирует чтение витрины.
-- =====================================================================
REFRESH MATERIALIZED VIEW mv_borrower_risk;

RESET ROLE;

-- Чтение витрины аналитиком: распределение заёмщиков по уровням риска
-- и возрастным группам (группы меньше 5 записей скрыты, k = 5).
SELECT m.risk_level,
       m.age_group,
       count(*)                          AS borrowers_cnt,
       round(avg(m.debt_to_revenue), 4)  AS avg_debt_to_revenue,
       sum(m.outstanding_debt)           AS outstanding_total
FROM mv_borrower_risk m
GROUP BY m.risk_level, m.age_group
HAVING count(*) >= 5
ORDER BY m.risk_level, m.age_group;
