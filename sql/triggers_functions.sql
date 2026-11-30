-- =====================================================================
-- triggers_functions.sql: серверный код (этап 4)
-- СУБД: PostgreSQL 16+
--
-- Содержимое:
--   4.1  fn_credit_risk_level(client_id)  уровень кредитного риска   [готово]
--   4.5  fn_refresh_borrower_risk()       обновление витрины          [готово]
--   4.2  триггер BEFORE INSERT OR UPDATE на loan_contract            [далее]
--   4.3  триггер аудита и функция fn_audit_log                       [далее]
--   4.4  запросы статистики (pg_stat_statements и др.)               [далее]
--
-- Порядок запуска: schema.sql, seed.sql, triggers_functions.sql, roles.sql,
-- queries.sql. Владельцем функций становится schema_owner, права EXECUTE
-- выдаются в roles.sql (db_roles.md).
-- Перед запуском: SET search_path = credit;
-- =====================================================================


-- =====================================================================
-- 4.1. fn_credit_risk_level: уровень кредитного риска заёмщика
--
-- Вход:   client_id заёмщика.
-- Выход:  'HIGH' | 'MEDIUM' | 'LOW' | 'NO_DATA'.
--
-- Логика (основной показатель: долг / выручка, как в задании):
--   долг    = непогашенный остаток по договорам клиента в банке
--             (loan_contract.outstanding_amount > 0)
--             + долг по активным кредитам из бюро (bureau.amt_credit_sum_debt);
--   выручка = client_financials.revenue за последний год в данных;
--   HIGH    : выручка = 0, либо долг / выручка > 0.5,
--             либо просрочка по кредиту в бюро более 30 дней;
--   MEDIUM  : долг / выручка > 0.2, либо любая просрочка в бюро;
--   LOW     : остальные случаи;
--   NO_DATA : у клиента нет финансовых показателей за последний год
--             (уровень риска по выручке рассчитать нельзя).
--
-- Согласование с другими файлами:
--   * пороги 0.5 и 0.2 и порог просрочки 30 дней те же, что в витрине
--     mv_borrower_risk (queries.sql, Q7); порог 0.5 совпадает с правилом
--     триггера 4.2 («кредит не больше 50 % выручки»);
--   * «последний год» = max(fiscal_year) по всей таблице, как в Q1 и Q7,
--     поэтому результат функции совпадает с колонкой risk_level витрины
--     (если витрина обновлена после последних изменений данных).
--
-- Права: SECURITY INVOKER. Функция работает с правами вызывающего и читает
-- client, client_financials, loan_contract, application, bureau и
-- ref_dictionary, поэтому не открывает ничего сверх его собственных прав.
-- EXECUTE выдаётся в roles.sql только роли underwriter: у неё есть SELECT
-- на все эти таблицы. У аналитика нет доступа к client, функция у него
-- завершилась бы ошибкой permission denied; у PUBLIC EXECUTE отозван
-- (db_roles.md).
-- Волатильность STABLE: в пределах одного запроса при тех же данных
-- функция возвращает один и тот же результат, данные она не меняет.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_credit_risk_level(p_client_id INT)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY INVOKER
STABLE
AS $$
DECLARE
    -- Пороги вынесены в константы, чтобы менять их в одном месте
    c_ratio_high      CONSTANT NUMERIC := 0.5;
    c_ratio_medium    CONSTANT NUMERIC := 0.2;
    c_overdue_high    CONSTANT INT     := 30;   -- дней просрочки в бюро

    v_year            SMALLINT;
    v_revenue         NUMERIC(14,2);
    v_own_debt        NUMERIC(14,2);
    v_bureau_debt     NUMERIC(14,2);
    v_max_overdue     INT;
    v_total_debt      NUMERIC(14,2);
    v_ratio           NUMERIC;
BEGIN
    IF p_client_id IS NULL THEN
        RAISE EXCEPTION 'Не указан идентификатор заёмщика (client_id = NULL)'
            USING ERRCODE = 'null_value_not_allowed';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM client WHERE client_id = p_client_id) THEN
        RAISE EXCEPTION 'Заёмщик с client_id = % не найден', p_client_id
            USING ERRCODE = 'no_data_found';
    END IF;

    -- Выручка за последний год в данных
    SELECT max(fiscal_year) INTO v_year FROM client_financials;

    SELECT f.revenue
      INTO v_revenue
      FROM client_financials f
     WHERE f.client_id   = p_client_id
       AND f.fiscal_year = v_year;

    IF NOT FOUND THEN
        RETURN 'NO_DATA';
    END IF;

    -- Непогашенный долг по договорам в банке
    SELECT COALESCE(SUM(lc.outstanding_amount), 0)
      INTO v_own_debt
      FROM loan_contract lc
      JOIN application a ON a.application_id = lc.application_id
     WHERE a.client_id = p_client_id
       AND lc.outstanding_amount > 0;

    -- Долг и просрочка по активным кредитам в бюро
    SELECT COALESCE(SUM(b.amt_credit_sum_debt), 0),
           COALESCE(MAX(b.credit_day_overdue), 0)
      INTO v_bureau_debt, v_max_overdue
      FROM bureau b
      JOIN ref_dictionary ra ON ra.ref_id   = b.credit_active_ref_id
                            AND ra.category = 'credit_active'
                            AND ra.code     = 'Active'
     WHERE b.client_id = p_client_id;

    v_total_debt := v_own_debt + v_bureau_debt;

    -- Нулевая выручка: делить нельзя, риск считается высоким
    IF v_revenue = 0 THEN
        RETURN 'HIGH';
    END IF;

    v_ratio := v_total_debt / v_revenue;

    IF v_ratio > c_ratio_high OR v_max_overdue > c_overdue_high THEN
        RETURN 'HIGH';
    ELSIF v_ratio > c_ratio_medium OR v_max_overdue > 0 THEN
        RETURN 'MEDIUM';
    END IF;

    RETURN 'LOW';
END;
$$;

COMMENT ON FUNCTION fn_credit_risk_level(INT) IS
    'Уровень кредитного риска заёмщика: HIGH / MEDIUM / LOW по отношению долга к выручке за последний год и просрочке в бюро; NO_DATA, если нет выручки. Пороги совпадают с витриной mv_borrower_risk';


-- ---------------------------------------------------------------------
-- Проверка функции (для отчёта и защиты)
-- ---------------------------------------------------------------------

-- 1) Один заёмщик
-- SELECT fn_credit_risk_level(1);

-- 2) Распределение по уровням риска для всех клиентов с выручкой
-- SELECT fn_credit_risk_level(client_id) AS risk_level, COUNT(*)
-- FROM client_financials
-- WHERE fiscal_year = (SELECT max(fiscal_year) FROM client_financials)
-- GROUP BY 1
-- ORDER BY 1;

-- 3) Сверка с витриной: должно вернуть 0 строк
--    (витрину предварительно обновить: REFRESH MATERIALIZED VIEW mv_borrower_risk;
--    выполнять под schema_owner или суперпользователем: у андеррайтера нет
--    доступа к витрине)
-- SELECT m.client_id, m.risk_level, fn_credit_risk_level(m.client_id) AS fn_level
-- FROM mv_borrower_risk m
-- WHERE m.risk_level <> fn_credit_risk_level(m.client_id);

-- 4) Ошибка для несуществующего заёмщика:
--    ERROR: Заёмщик с client_id = -1 не найден
-- SELECT fn_credit_risk_level(-1);


-- =====================================================================
-- 4.5. fn_refresh_borrower_risk: обновление витрины mv_borrower_risk
--
-- Зачем: REFRESH MATERIALIZED VIEW может выполнить только владелец витрины
-- (schema_owner). Чтобы не давать это право людям и не открывать служебной
-- роли таблицы, обновление вынесено в функцию SECURITY DEFINER: она
-- выполняется с правами владельца и делает только одно действие.
-- Вызывает её служебная роль job_service по расписанию (EXECUTE выдаётся
-- в roles.sql), больше ни у кого права на обновление нет.
--
-- CONCURRENTLY: читатели (аналитик) не блокируются на время пересчёта;
-- нужен уникальный индекс uq_mv_borrower_risk_client (создан в queries.sql,
-- Q7) и уже наполненная витрина.
--
-- SET search_path = credit, pg_temp: у каждой функции SECURITY DEFINER
-- путь поиска фиксируется, чтобы вызывающий не мог подменить объекты.
-- Владелец функции (schema_owner) и EXECUTE для job_service назначаются
-- в roles.sql.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_refresh_borrower_risk()
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = credit, pg_temp
AS $$
BEGIN
    REFRESH MATERIALIZED VIEW CONCURRENTLY mv_borrower_risk;
END;
$$;

COMMENT ON FUNCTION fn_refresh_borrower_risk() IS
    'Обновляет витрину mv_borrower_risk без блокировки читателей; SECURITY DEFINER, вызывает только job_service';

-- Проверка (под job_service): SELECT fn_refresh_borrower_risk();
-- Под другой ролью: ERROR: permission denied for function fn_refresh_borrower_risk


-- =====================================================================
-- 4.2. Триггер BEFORE INSERT OR UPDATE на loan_contract   (следующий шаг)
-- 4.3. Триггер аудита и fn_audit_log                      (следующий шаг)
-- 4.4. Статистика использования таблиц и запросов          (следующий шаг)
-- =====================================================================
