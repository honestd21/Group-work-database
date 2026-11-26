-- =====================================================================
-- queries.sql: аналитические запросы и витрина данных (этап 3)
-- СУБД: PostgreSQL 16+ (синтаксис проверен по документации, запуск на
-- тестовой базе нужно выполнить после загрузки seed.sql).
--
-- Таблицы и столбцы совпадают с sql/schema.sql (13 таблиц).
-- Запросы пишутся без префикса схемы: перед запуском выполнить
--     SET search_path = credit;
--
-- Порядок запуска всех файлов: schema.sql, seed.sql, triggers_functions.sql,
-- roles.sql, queries.sql. Q3 использует представление v_client_anon из
-- roles.sql, а Q7 выполняется под ролью schema_owner (см. Q7).
--
-- Состав файла:
--   Q1  CTE + JOIN        ТОП-5 заёмщиков по чистой прибыли и их долг   (обязательный)
--   Q2  подзапрос         договоры с залогом меньше 80 % кредита         (обязательный)
--   Q3  JOIN + GROUP BY   доля проблемных заявок по продукту и образованию (на выбор)
--   Q4  оконные функции   динамика просрочек платежей по месяцам
--   Q5  CTE + JOIN        прошлые отказы и доля проблемных заявок
--   Q6  CTE + окно        портфель договоров по годам выдачи и статусам
--   Q7  MATERIALIZED VIEW витрина «заёмщик: финансы, нагрузка, риск»     (обязательный)
--   Q8  запрос к витрине  распределение заёмщиков по уровням риска
--
-- Допущения (проверить после генерации данных, см. docs/synthetic_data.md):
--   1. «Последний год» = максимальный fiscal_year в client_financials,
--      а не календарный год запуска: данные синтетические.
--   2. «Непогашенный» кредит = договор с outstanding_amount > 0
--      (коды статусов в ref_dictionary для этого не нужны).
--   3. Значения ref_dictionary берутся по паре (category, code), потому что
--      внешний ключ не проверяет принадлежность ref_id к категории.
--      Код 'Active' в категории credit_active взят из значений датасета
--      (CREDIT_ACTIVE): сверить с seed.sql.
--   4. Пороги уровня риска в Q7 (0.5 и 0.2) должны совпасть с порогами
--      функции расчёта риска из triggers_functions.sql (этап 4).
-- =====================================================================


-- =====================================================================
-- Q1. ТОП-5 заёмщиков по чистой прибыли за последний год
--     и общая сумма их непогашенных кредитов
-- Цель: показать самых прибыльных заёмщиков и долговую нагрузку на них.
-- Приём: CTE, JOIN, агрегат считается до соединения, чтобы строки
-- client_financials не размножались по числу договоров клиента.
-- Таблицы: client_financials, application, loan_contract.
-- Индекс: idx_client_fin_year_profit (fiscal_year, net_profit DESC)
--         подходит под отбор года и сортировку по прибыли с LIMIT.
-- Категория данных: коммерческая тайна; выполняют роли с доступом
--         к client_financials и loan_contract (андеррайтер, аналитик).
-- =====================================================================
WITH top_profit AS (
    SELECT f.client_id,
           f.fiscal_year,
           f.net_profit
    FROM client_financials f
    WHERE f.fiscal_year = (SELECT max(fiscal_year) FROM client_financials)
    ORDER BY f.net_profit DESC
    LIMIT 5
),
debt AS (
    SELECT a.client_id,
           COUNT(*)                   AS open_contracts,
           SUM(lc.outstanding_amount) AS total_outstanding
    FROM loan_contract lc
    JOIN application a ON a.application_id = lc.application_id
    WHERE lc.outstanding_amount > 0
      AND a.client_id IN (SELECT client_id FROM top_profit)
    GROUP BY a.client_id
)
SELECT t.client_id,
       t.fiscal_year,
       t.net_profit,
       COALESCE(d.open_contracts, 0)    AS open_contracts,
       COALESCE(d.total_outstanding, 0) AS total_outstanding
FROM top_profit t
LEFT JOIN debt d ON d.client_id = t.client_id
ORDER BY t.net_profit DESC;


-- =====================================================================
-- Q2. Договоры, у которых стоимость обеспечения меньше 80 % суммы кредита
-- Цель: найти недообеспеченные кредиты для контроля залога.
-- Приём: подзапрос с агрегатом по collateral (у договора может быть
-- несколько объектов залога, их оценки суммируются); LEFT JOIN нужен,
-- чтобы договоры вообще без залога тоже попали в результат
-- (обеспечение = 0, то есть меньше 80 %).
-- Таблицы: loan_contract, collateral.
-- Индекс: idx_collateral_contract_id (при небольшой выборке планировщик
--         может предпочесть полное чтение, это видно в EXPLAIN, этап 7).
-- Категория: коммерческая тайна (условия договора и оценка залога).
-- =====================================================================
SELECT lc.contract_id,
       lc.contract_number,
       lc.loan_amount,
       COALESCE(c.collateral_sum, 0)                                  AS collateral_sum,
       ROUND(100.0 * COALESCE(c.collateral_sum, 0) / lc.loan_amount, 1) AS coverage_pct
FROM loan_contract lc
LEFT JOIN (
    SELECT contract_id,
           SUM(appraised_value) AS collateral_sum
    FROM collateral
    GROUP BY contract_id
) c ON c.contract_id = lc.contract_id
WHERE COALESCE(c.collateral_sum, 0) < 0.8 * lc.loan_amount
ORDER BY coverage_pct, lc.loan_amount DESC;


-- =====================================================================
-- Q3. Доля проблемных заявок и средняя сумма кредита
--     по типу продукта и уровню образования
-- Цель: понять, в каких сегментах клиентов выше риск (target = 1).
-- Приём: JOIN с двумя разными категориями справочника, GROUP BY, HAVING.
-- HAVING отсекает малые группы (меньше 100 заявок): это и статистически
-- надёжнее, и соответствует требованию обезличивания (k >= 5, этап 2.3).
-- Таблицы: application, v_client_anon, ref_dictionary (дважды).
-- Категория: образование клиента — косвенный идентификатор, target и суммы —
-- коммерческая тайна. Аналитик читает client только через v_client_anon
-- (в нём есть client_id и education_ref_id), поэтому запрос написан к
-- представлению: результат тот же, и запрос выполняется под основным
-- потребителем, аналитиком. Андеррайтеру v_client_anon не выдаётся: ему
-- достаточно заменить представление на client (прямой SELECT у него есть).
-- =====================================================================
SELECT ct.code                                        AS contract_type,
       ed.code                                        AS education,
       COUNT(*)                                       AS applications,
       ROUND(AVG(a.amt_credit), 0)                    AS avg_credit,
       ROUND(100.0 * SUM(a.target) / COUNT(*), 2)     AS problem_rate_pct
FROM application a
JOIN v_client_anon c   ON c.client_id = a.client_id
JOIN ref_dictionary ct ON ct.ref_id = a.contract_type_ref_id
                      AND ct.category = 'contract_type'
JOIN ref_dictionary ed ON ed.ref_id = c.education_ref_id
                      AND ed.category = 'education'
GROUP BY ct.code, ed.code
HAVING COUNT(*) >= 100
ORDER BY problem_rate_pct DESC, applications DESC;


-- =====================================================================
-- Q4. Динамика просрочек по платежам текущих договоров по месяцам
-- Цель: видеть, растёт ли доля платежей, внесённых после срока, и
-- накопленное число просрочек (контроль службы взыскания).
-- Приём: GROUP BY по месяцу в CTE, затем оконные функции: накопительная
-- сумма и скользящее среднее за 3 месяца.
-- Условие contract_id IS NOT NULL совпадает с условием частичного индекса
-- idx_installments_contract: платежи по прошлым кредитам (датасет)
-- в выборку не входят.
-- Таблица: installments_payments.
-- Категория: коммерческая тайна (графики и факт платежей).
-- =====================================================================
WITH monthly AS (
    SELECT date_trunc('month', due_date)::date                    AS month,
           COUNT(*)                                               AS payments,
           COUNT(*) FILTER (WHERE payment_date > due_date)        AS late_payments
    FROM installments_payments
    WHERE contract_id IS NOT NULL
    GROUP BY 1
)
SELECT month,
       payments,
       late_payments,
       ROUND(100.0 * late_payments / payments, 2)                 AS late_pct,
       SUM(late_payments) OVER (ORDER BY month)                   AS late_cumulative,
       ROUND(AVG(100.0 * late_payments / payments)
             OVER (ORDER BY month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 2)
                                                                  AS late_pct_3m_avg
FROM monthly
ORDER BY month;


-- =====================================================================
-- Q5. Связь прошлых отказов банка с долей проблемных заявок
-- Цель: проверить, является ли число прошлых отказов признаком риска
-- (идея признака для скоринговой модели).
-- Приём: CTE с агрегатом по previous_application, LEFT JOIN к application
-- (клиенты без прошлых заявок остаются в группе «0»), CASE-группировка.
-- Отказ определяется по reject_reason_ref_id IS NOT NULL: по schema.sql
-- причина заполняется только для отказов, поэтому коды статусов не нужны.
-- Таблицы: application, previous_application.
-- Индекс: idx_prev_application_client_id (соединение по client_id).
-- Категория: коммерческая тайна (решения банка, target).
-- =====================================================================
WITH prev AS (
    SELECT client_id,
           COUNT(*) FILTER (WHERE reject_reason_ref_id IS NOT NULL) AS rejections
    FROM previous_application
    GROUP BY client_id
)
SELECT CASE
           WHEN COALESCE(p.rejections, 0) = 0 THEN '0 отказов'
           WHEN p.rejections <= 2             THEN '1-2 отказа'
           ELSE '3 и более'
       END                                  AS rejections_group,
       COUNT(*)                             AS applications,
       ROUND(100.0 * AVG(a.target), 2)      AS problem_rate_pct
FROM application a
LEFT JOIN prev p ON p.client_id = a.client_id
GROUP BY 1
ORDER BY MIN(COALESCE(p.rejections, 0));


-- =====================================================================
-- Q6. Портфель договоров по годам выдачи и статусам
-- Цель: показать, как распределены выданные суммы и остаток долга
-- по статусам договоров в каждом году.
-- Приём: GROUP BY в CTE, затем оконные функции: доля статуса в сумме
-- года (SUM ... OVER PARTITION BY) и место по остатку долга (RANK).
-- Таблицы: loan_contract, ref_dictionary (категория loan_status).
-- Индекс: idx_loan_contract_status (status_ref_id, issue_date).
-- Категория: коммерческая тайна.
-- =====================================================================
WITH portfolio AS (
    SELECT EXTRACT(YEAR FROM lc.issue_date)::int AS issue_year,
           st.code                               AS status,
           COUNT(*)                              AS contracts,
           SUM(lc.loan_amount)                   AS loan_sum,
           SUM(lc.outstanding_amount)            AS outstanding_sum
    FROM loan_contract lc
    JOIN ref_dictionary st ON st.ref_id = lc.status_ref_id
                          AND st.category = 'loan_status'
    GROUP BY 1, 2
)
SELECT issue_year,
       status,
       contracts,
       loan_sum,
       outstanding_sum,
       ROUND(100.0 * outstanding_sum / loan_sum, 1)                         AS outstanding_pct,
       ROUND(100.0 * loan_sum / SUM(loan_sum) OVER (PARTITION BY issue_year), 1)
                                                                            AS share_in_year_pct,
       RANK() OVER (PARTITION BY issue_year ORDER BY outstanding_sum DESC)  AS rank_by_debt
FROM portfolio
ORDER BY issue_year, status;


-- =====================================================================
-- Q7. МАТЕРИАЛИЗОВАННОЕ ПРЕДСТАВЛЕНИЕ: витрина заёмщиков
-- Цель: одна готовая таблица для аналитиков и выгрузки в pandas (этап 6):
-- заёмщик, финансы за последний год, кредитная нагрузка, уровень риска.
-- Почему MATERIALIZED VIEW: расчёт тяжёлый (соединения четырёх крупных
-- таблиц и агрегаты по ним), а данные меняются не каждую секунду, поэтому
-- результат считается один раз и обновляется по расписанию.
--
-- Защита данных: витрина не содержит ПДн (нет ФИО, паспорта, контактов и
-- адреса) и не содержит birth_year: вместо него возрастная группа, как в
-- v_client_anon. Поэтому аналитику можно выдать SELECT на витрину, не
-- открывая ему client_personal. Границы возрастных групп должны совпадать
-- с v_client_anon (roles.sql, см. data_protection.md п. 1.3): 18-24, 25-34,
-- 35-44, 45-54, 55-64, 65+.
-- Права: витрину создаёт и владеет ею schema_owner (скрипт ниже выполняется
-- после SET ROLE schema_owner). SELECT выдаётся data_analyst командой GRANT
-- сразу после создания. REFRESH может выполнять только владелец витрины,
-- поэтому по расписанию её обновляет job_service через функцию
-- fn_refresh_borrower_risk (SECURITY DEFINER, triggers_functions.sql),
-- см. db_roles.md. Ручной REFRESH ниже выполняет владелец.
--
-- Уровень риска (на тех же порогах считает функция из этапа 4):
--   HIGH   : долг / выручка > 0.5, либо просрочка в бюро более 30 дней
--   MEDIUM : долг / выручка > 0.2, либо любая просрочка в бюро
--   LOW    : остальные
-- Долг = непогашенный остаток по своим договорам + долг по активным
-- кредитам из бюро.
-- =====================================================================
SET ROLE schema_owner;

DROP MATERIALIZED VIEW IF EXISTS mv_borrower_risk;

CREATE MATERIALIZED VIEW mv_borrower_risk AS
WITH last_fin AS (
    SELECT f.client_id, f.fiscal_year, f.revenue, f.net_profit
    FROM client_financials f
    WHERE f.fiscal_year = (SELECT max(fiscal_year) FROM client_financials)
),
own_debt AS (
    SELECT a.client_id,
           COUNT(*)                   AS open_contracts,
           SUM(lc.outstanding_amount) AS own_outstanding
    FROM loan_contract lc
    JOIN application a ON a.application_id = lc.application_id
    WHERE lc.outstanding_amount > 0
    GROUP BY a.client_id
),
bureau_debt AS (
    SELECT b.client_id,
           SUM(b.amt_credit_sum_debt)  AS bureau_debt,
           MAX(b.credit_day_overdue)   AS max_overdue_days
    FROM bureau b
    JOIN ref_dictionary ra ON ra.ref_id = b.credit_active_ref_id
                          AND ra.category = 'credit_active'
                          AND ra.code = 'Active'
    GROUP BY b.client_id
),
app_stats AS (
    SELECT client_id,
           COUNT(*)    AS applications,
           SUM(target) AS problem_applications
    FROM application
    GROUP BY client_id
),
base AS (
    SELECT c.client_id,
           CASE
               WHEN EXTRACT(YEAR FROM CURRENT_DATE)::int - c.birth_year < 25 THEN '18-24'
               WHEN EXTRACT(YEAR FROM CURRENT_DATE)::int - c.birth_year < 35 THEN '25-34'
               WHEN EXTRACT(YEAR FROM CURRENT_DATE)::int - c.birth_year < 45 THEN '35-44'
               WHEN EXTRACT(YEAR FROM CURRENT_DATE)::int - c.birth_year < 55 THEN '45-54'
               WHEN EXTRACT(YEAR FROM CURRENT_DATE)::int - c.birth_year < 65 THEN '55-64'
               ELSE '65+'
           END                                              AS age_group,
           f.fiscal_year,
           f.revenue,
           f.net_profit,
           COALESCE(od.open_contracts, 0)                   AS open_contracts,
           COALESCE(od.own_outstanding, 0)                  AS own_outstanding,
           COALESCE(bd.bureau_debt, 0)                      AS bureau_debt,
           COALESCE(od.own_outstanding, 0)
             + COALESCE(bd.bureau_debt, 0)                  AS total_debt,
           COALESCE(bd.max_overdue_days, 0)                 AS max_overdue_days,
           COALESCE(s.applications, 0)                      AS applications,
           COALESCE(s.problem_applications, 0)              AS problem_applications
    FROM client c
    JOIN last_fin f         ON f.client_id = c.client_id
    LEFT JOIN own_debt od   ON od.client_id = c.client_id
    LEFT JOIN bureau_debt bd ON bd.client_id = c.client_id
    LEFT JOIN app_stats s   ON s.client_id = c.client_id
)
SELECT b.client_id,
       b.age_group,
       b.fiscal_year,
       b.revenue,
       b.net_profit,
       b.open_contracts,
       b.own_outstanding,
       b.bureau_debt,
       b.total_debt,
       ROUND(b.total_debt / NULLIF(b.revenue, 0), 4)        AS debt_to_revenue,
       b.max_overdue_days,
       b.applications,
       b.problem_applications,
       CASE
           WHEN b.revenue = 0
             OR b.total_debt / NULLIF(b.revenue, 0) > 0.5
             OR b.max_overdue_days > 30   THEN 'HIGH'
           WHEN b.total_debt / NULLIF(b.revenue, 0) > 0.2
             OR b.max_overdue_days > 0    THEN 'MEDIUM'
           ELSE 'LOW'
       END                                                  AS risk_level
FROM base b;

-- Уникальный индекс обязателен для REFRESH ... CONCURRENTLY; индекс по
-- уровню риска ускоряет выборки вида «все заёмщики HIGH».
CREATE UNIQUE INDEX uq_mv_borrower_risk_client ON mv_borrower_risk (client_id);
CREATE INDEX idx_mv_borrower_risk_level ON mv_borrower_risk (risk_level);

-- Обновление витрины после загрузки или изменения данных.
-- Обычный вариант блокирует чтение на время пересчёта:
REFRESH MATERIALIZED VIEW mv_borrower_risk;

-- Права на витрину и возврат к своей роли.
GRANT SELECT ON mv_borrower_risk TO data_analyst;
RESET ROLE;

-- Вариант без блокировки читателей (витрина уже наполнена, есть
-- уникальный индекс); именно его ставят в расписание:
-- REFRESH MATERIALIZED VIEW CONCURRENTLY mv_borrower_risk;


-- =====================================================================
-- Q8. Распределение заёмщиков по уровням риска и возрастным группам
-- Цель: показать, как работает витрина: аналитик читает готовую таблицу
-- без обращения к четырём исходным таблицам.
-- Приём: GROUP BY по витрине и оконная функция для доли группы внутри
-- уровня риска. Малые группы (меньше 5) скрываются (k-анонимность,
-- этап 2.3).
-- Выгрузка для Python (этап 6): SELECT * FROM mv_borrower_risk;
-- =====================================================================
SELECT risk_level,
       age_group,
       COUNT(*)                                                         AS borrowers,
       ROUND(AVG(debt_to_revenue), 3)                                   AS avg_debt_to_revenue,
       ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (PARTITION BY risk_level), 1)
                                                                        AS share_in_level_pct
FROM mv_borrower_risk
GROUP BY risk_level, age_group
HAVING COUNT(*) >= 5
ORDER BY CASE risk_level WHEN 'HIGH' THEN 1 WHEN 'MEDIUM' THEN 2 ELSE 3 END,
         age_group;
