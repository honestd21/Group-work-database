-- =====================================================================
-- triggers_functions.sql: серверный код (этап 4)
-- СУБД: PostgreSQL 16+, схема credit
--
-- Содержимое (9 функций, 13 триггеров: 3 на loan_contract и 10 аудита):
--   Функции
--     fn_credit_risk_level(client_id)          уровень риска HIGH/MEDIUM/LOW/NO_DATA
--     fn_check_loan_vs_revenue()               триггерная: кредит <= 50 % выручки
--     fn_set_contract_pending_status()         триггерная: статус нового договора
--     fn_check_contract_status_transition()    триггерная: допустимые переходы статуса
--     fn_audit_log()                           триггерная: журнал аудита
--     fn_register_payment(...)                 SECURITY DEFINER: приём платежа
--     fn_refresh_target()                      SECURITY DEFINER: target 0 -> 1
--     fn_purge_expired_data()                  SECURITY DEFINER: удаление по сроку хранения
--     fn_refresh_borrower_risk()               SECURITY DEFINER: REFRESH витрины
--   Триггеры на loan_contract (3):
--     trg_loan_contract_check_revenue          BEFORE INSERT OR UPDATE OF loan_amount, application_id
--     trg_loan_contract_pending_status         BEFORE INSERT
--     trg_loan_contract_status_transition      BEFORE UPDATE OF status_ref_id
--   Триггеры аудита (10): trg_audit_<таблица> AFTER INSERT OR UPDATE OR DELETE
--     client_personal, guarantor, client, client_financials, application,
--     loan_contract, collateral, previous_application, bureau,
--     installments_payments (data_protection.md, п. 2.1)
--
-- Источники: tables_overview.md, access_matrix.md, data_protection.md,
--            db_roles.md, queries.sql (Q7).
--
-- Порядок запуска проекта: schema.sql, seed.sql, triggers_functions.sql,
-- roles.sql, queries.sql. Файл запускается суперпользователем после
-- загрузки данных, поэтому seed.sql на триггеры не влияет
-- (data_protection.md, п. 2.4). Владельца функций назначает roles.sql
-- (ALTER FUNCTION ... OWNER TO schema_owner), права EXECUTE выдаёт он же.
--
-- Допущения (коды справочника ref_dictionary, категория loan_status):
-- «ожидает утверждения», «действует», «закрыт», «просрочен»
-- (db_roles.md, допущение 7). Непогашенным считается долг по договорам
-- в статусах «действует» и «просрочен» (как в queries.sql).
-- =====================================================================

BEGIN;

SET search_path = credit;

-- =====================================================================
-- 1. fn_credit_risk_level: уровень кредитного риска заёмщика
-- Принимает client_id, возвращает HIGH / MEDIUM / LOW / NO_DATA по
-- отношению непогашенного долга к выручке за последний год.
-- Пороги те же, что в витрине mv_borrower_risk (queries.sql, Q7):
--   долг / выручка >= 0.40 -> HIGH; >= 0.20 -> MEDIUM; иначе LOW;
--   нет выручки за последний год или она равна 0 -> NO_DATA.
-- SECURITY INVOKER: функция читает таблицы с данными заёмщика и выдана
-- только андеррайтеру, у которого есть все нужные права SELECT.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_credit_risk_level(p_client_id INT)
RETURNS TEXT
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    v_revenue NUMERIC;
    v_debt    NUMERIC;
    v_ratio   NUMERIC;
BEGIN
    SELECT f.revenue
      INTO v_revenue
      FROM client_financials f
     WHERE f.client_id   = p_client_id
       AND f.fiscal_year = (SELECT max(fiscal_year) FROM client_financials);

    IF v_revenue IS NULL OR v_revenue = 0 THEN
        RETURN 'NO_DATA';
    END IF;

    SELECT COALESCE(sum(lc.outstanding_amount), 0)
      INTO v_debt
      FROM application    a
      JOIN loan_contract  lc ON lc.application_id = a.application_id
      JOIN ref_dictionary s  ON s.ref_id          = lc.status_ref_id
                            AND s.category        = 'loan_status'
     WHERE a.client_id = p_client_id
       AND s.code IN ('действует', 'просрочен');

    v_ratio := v_debt / v_revenue;

    RETURN CASE WHEN v_ratio >= 0.40 THEN 'HIGH'
                WHEN v_ratio >= 0.20 THEN 'MEDIUM'
                ELSE 'LOW' END;
END;
$$;

COMMENT ON FUNCTION fn_credit_risk_level(INT) IS
    'Уровень кредитного риска заёмщика (HIGH/MEDIUM/LOW/NO_DATA) по отношению долга к выручке; SECURITY INVOKER, EXECUTE только у underwriter';

-- =====================================================================
-- 2. fn_check_loan_vs_revenue: сумма кредита не больше 50 % выручки
--    за прошлый год (триггер на loan_contract)
-- «Прошлый год» = год issue_date минус 1 (для договоров 2026 года это 2025,
-- tables_overview.md, п. 2.3). Триггер объявлен как
-- BEFORE INSERT OR UPDATE OF loan_amount, application_id: при смене только
-- статуса, ставки, срока или остатка долга он не срабатывает, поэтому
-- службе взыскания не нужен доступ к выручке (db_roles.md, допущение 6).
-- При нарушении выбрасывается исключение с кодом check_violation (23514).
-- SECURITY INVOKER: выполняется с правами менеджера, у которого есть SELECT
-- на application и client_financials.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_check_loan_vs_revenue()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_client_id INT;
    v_year      INT;
    v_revenue   NUMERIC;
    v_limit     NUMERIC;
BEGIN
    -- при UPDATE без смены суммы и заявки проверка не нужна
    IF TG_OP = 'UPDATE'
       AND NEW.loan_amount   = OLD.loan_amount
       AND NEW.application_id = OLD.application_id THEN
        RETURN NEW;
    END IF;

    SELECT a.client_id
      INTO v_client_id
      FROM application a
     WHERE a.application_id = NEW.application_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Заявка % не найдена: договор нельзя создать без заявки', NEW.application_id
            USING ERRCODE = 'foreign_key_violation';
    END IF;

    v_year := EXTRACT(YEAR FROM NEW.issue_date)::INT - 1;

    SELECT f.revenue
      INTO v_revenue
      FROM client_financials f
     WHERE f.client_id   = v_client_id
       AND f.fiscal_year = v_year;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Нет данных о выручке клиента % за % год: проверить лимит 50 %% выручки невозможно',
                        v_client_id, v_year
            USING ERRCODE = 'check_violation',
                  HINT    = 'Внесите выручку за этот год в client_financials и повторите оформление договора';
    END IF;

    v_limit := round(v_revenue * 0.5, 2);

    IF NEW.loan_amount > v_limit THEN
        RAISE EXCEPTION 'Сумма кредита % превышает 50 %% выручки за % год (выручка %, допустимо не более %)',
                        NEW.loan_amount, v_year, v_revenue, v_limit
            USING ERRCODE = 'check_violation',
                  HINT    = 'Уменьшите сумму кредита или проверьте выручку клиента';
    END IF;

    RETURN NEW;
END;
$$;

COMMENT ON FUNCTION fn_check_loan_vs_revenue() IS
    'Триггер BEFORE INSERT OR UPDATE OF loan_amount, application_id на loan_contract: сумма кредита не больше 50 % выручки за прошлый год';

-- =====================================================================
-- 3. fn_set_contract_pending_status: статус нового договора
-- При INSERT принудительно ставит статус «ожидает утверждения», что бы ни
-- передал менеджер: договор нельзя создать сразу действующим, обойти
-- утверждение андеррайтером невозможно (БП-3).
-- SECURITY INVOKER: у менеджера есть SELECT на ref_dictionary.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_set_contract_pending_status()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_pending INT;
BEGIN
    SELECT r.ref_id
      INTO v_pending
      FROM ref_dictionary r
     WHERE r.category = 'loan_status'
       AND r.code     = 'ожидает утверждения';

    IF v_pending IS NULL THEN
        RAISE EXCEPTION 'В справочнике ref_dictionary (loan_status) нет статуса «ожидает утверждения»';
    END IF;

    NEW.status_ref_id := v_pending;
    RETURN NEW;
END;
$$;

COMMENT ON FUNCTION fn_set_contract_pending_status() IS
    'Триггер BEFORE INSERT на loan_contract: принудительно задаёт статус «ожидает утверждения»';

-- =====================================================================
-- 4. fn_check_contract_status_transition: допустимые переходы статуса
-- Разрешено:
--   «ожидает утверждения» -> «действует»  только андеррайтеру;
--   «действует» <-> «просрочен»            только службе взыскания.
-- Всё остальное запрещено, в том числе возврат в «ожидает утверждения»
-- и закрытие договора пользователем. schema_owner и суперпользователь
-- не ограничиваются: от имени schema_owner работают служебные функции
-- (например, fn_register_payment закрывает договор при полном погашении).
-- Роль определяется по правам текущего пользователя (pg_has_role ... USAGE),
-- поэтому членство без наследования (db_admin) права роли не даёт.
-- Колоночное право UPDATE (status_ref_id) значения само не ограничивает,
-- ограничение задаёт этот триггер.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_check_contract_status_transition()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_pending INT;
    v_active  INT;
    v_overdue INT;
BEGIN
    IF NEW.status_ref_id IS NOT DISTINCT FROM OLD.status_ref_id THEN
        RETURN NEW;
    END IF;

    -- владелец схемы (служебные функции) и суперпользователь не ограничиваются
    IF current_user = 'schema_owner'
       OR EXISTS (SELECT 1 FROM pg_roles WHERE rolname = current_user AND rolsuper) THEN
        RETURN NEW;
    END IF;

    SELECT max(r.ref_id) FILTER (WHERE r.code = 'ожидает утверждения'),
           max(r.ref_id) FILTER (WHERE r.code = 'действует'),
           max(r.ref_id) FILTER (WHERE r.code = 'просрочен')
      INTO v_pending, v_active, v_overdue
      FROM ref_dictionary r
     WHERE r.category = 'loan_status';

    IF v_pending IS NULL OR v_active IS NULL OR v_overdue IS NULL THEN
        RAISE EXCEPTION 'Справочник ref_dictionary (loan_status) заполнен не полностью';
    END IF;

    -- «ожидает утверждения» -> «действует»: только андеррайтер
    IF OLD.status_ref_id = v_pending AND NEW.status_ref_id = v_active THEN
        IF pg_has_role(current_user, 'underwriter', 'USAGE') THEN
            RETURN NEW;
        END IF;
        RAISE EXCEPTION 'Перевести договор в статус «действует» может только андеррайтер'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    -- «действует» <-> «просрочен»: только служба взыскания
    IF (OLD.status_ref_id = v_active  AND NEW.status_ref_id = v_overdue)
    OR (OLD.status_ref_id = v_overdue AND NEW.status_ref_id = v_active) THEN
        IF pg_has_role(current_user, 'collector', 'USAGE') THEN
            RETURN NEW;
        END IF;
        RAISE EXCEPTION 'Менять статус между «действует» и «просрочен» может только служба взыскания'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    RAISE EXCEPTION 'Переход статуса договора % -> % запрещён', OLD.status_ref_id, NEW.status_ref_id
        USING ERRCODE = 'check_violation',
              HINT    = 'Допустимы: «ожидает утверждения» -> «действует» (андеррайтер), «действует» <-> «просрочен» (служба взыскания)';
END;
$$;

COMMENT ON FUNCTION fn_check_contract_status_transition() IS
    'Триггер BEFORE UPDATE OF status_ref_id на loan_contract: контроль переходов статуса по ролям';

-- =====================================================================
-- 5. fn_audit_log: журнал аудита (триггер на 10 таблиц)
-- Записывает: таблицу, операцию, ключ записи, пользователя, время,
-- состояние строки до и после изменения в JSONB.
--   db_user = session_user (по умолчанию в audit_log): внутри
--   SECURITY DEFINER-функции current_user равен владельцу схемы, а нужен
--   тот, кто вошёл в систему;
--   changed_at = now() (по умолчанию).
-- Имена столбцов первичного ключа передаются аргументом триггера через
-- запятую ('client_id' или 'client_id,fiscal_year'): так одна функция
-- обслуживает все таблицы, а record_pk хранит значение ключа.
-- Триггер AFTER: в журнал попадают только успешно применённые изменения.
-- При удалении по сроку хранения запись не делается: параметр
-- app.purge = 'on' и session_user = 'job_service' (fn_purge_expired_data);
-- обычный пользователь выключить аудит этим параметром не может
-- (data_protection.md, п. 4.2).
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_audit_log()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = credit, pg_temp
AS $$
DECLARE
    v_old jsonb;
    v_new jsonb;
    v_row jsonb;
    v_pk  TEXT;
BEGIN
    IF current_setting('app.purge', true) = 'on' AND session_user = 'job_service' THEN
        RETURN NULL;
    END IF;

    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        v_old := to_jsonb(OLD);
    END IF;
    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        v_new := to_jsonb(NEW);
    END IF;
    v_row := COALESCE(v_new, v_old);

    SELECT string_agg(v_row ->> btrim(t.col), ',' ORDER BY t.ord)
      INTO v_pk
      FROM unnest(string_to_array(TG_ARGV[0], ',')) WITH ORDINALITY AS t(col, ord);

    INSERT INTO audit_log (table_name, operation, record_pk, old_data, new_data)
    VALUES (TG_TABLE_NAME, TG_OP, v_pk, v_old, v_new);

    RETURN NULL;
END;
$$;

COMMENT ON FUNCTION fn_audit_log() IS
    'Триггер аудита AFTER INSERT/UPDATE/DELETE: пишет в audit_log; SECURITY DEFINER, db_user = session_user; при удалении по сроку хранения (app.purge = on, job_service) не пишет';

-- =====================================================================
-- 6. fn_register_payment: приём платежа по договору (SECURITY DEFINER)
-- Единственный путь добавить платёж и пересчитать
-- loan_contract.outstanding_amount: прямых INSERT/UPDATE на эти таблицы
-- нет ни у одной роли, право EXECUTE только у job_service (БП-3, БП-5).
-- Если в графике есть невнесённый платёж с таким номером, он закрывается
-- фактом оплаты; иначе добавляется новая строка (нужны срок и сумма взноса).
-- Остаток уменьшается на внесённую сумму, но не ниже 0; при полном
-- погашении договор переводится в «закрыт» (переход выполняется
-- от имени владельца схемы, триггер статусов его пропускает).
-- Возвращает payment_id.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_register_payment(
    p_contract_id        INT,
    p_instalment_number  SMALLINT,
    p_due_date           DATE,
    p_payment_date       DATE,
    p_amt_instalment     NUMERIC,
    p_amt_payment        NUMERIC
)
RETURNS BIGINT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = credit, pg_temp
AS $$
DECLARE
    v_outstanding NUMERIC;
    v_status      INT;
    v_active      INT;
    v_overdue     INT;
    v_closed      INT;
    v_payment_id  BIGINT;
    v_new_balance NUMERIC;
BEGIN
    IF p_amt_payment IS NULL OR p_amt_payment <= 0 THEN
        RAISE EXCEPTION 'Сумма платежа должна быть больше нуля' USING ERRCODE = 'check_violation';
    END IF;

    SELECT lc.outstanding_amount, lc.status_ref_id
      INTO v_outstanding, v_status
      FROM loan_contract lc
     WHERE lc.contract_id = p_contract_id
       FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Договор % не найден', p_contract_id;
    END IF;

    SELECT max(r.ref_id) FILTER (WHERE r.code = 'действует'),
           max(r.ref_id) FILTER (WHERE r.code = 'просрочен'),
           max(r.ref_id) FILTER (WHERE r.code = 'закрыт')
      INTO v_active, v_overdue, v_closed
      FROM ref_dictionary r
     WHERE r.category = 'loan_status';

    IF v_status NOT IN (v_active, v_overdue) THEN
        RAISE EXCEPTION 'Платёж принимается только по договорам в статусах «действует» и «просрочен» (договор %)', p_contract_id;
    END IF;

    -- плановый невнесённый платёж из графика
    SELECT p.payment_id
      INTO v_payment_id
      FROM installments_payments p
     WHERE p.contract_id        = p_contract_id
       AND p.instalment_number  = p_instalment_number
       AND p.payment_date IS NULL
     ORDER BY p.payment_id
     LIMIT 1
       FOR UPDATE;

    IF FOUND THEN
        UPDATE installments_payments
           SET payment_date = COALESCE(p_payment_date, current_date),
               amt_payment  = p_amt_payment
         WHERE payment_id = v_payment_id;
    ELSE
        IF p_due_date IS NULL OR p_amt_instalment IS NULL THEN
            RAISE EXCEPTION 'Для платежа вне графика укажите срок платежа и сумму взноса';
        END IF;
        INSERT INTO installments_payments
               (contract_id, instalment_version, instalment_number,
                due_date, payment_date, amt_instalment, amt_payment)
        VALUES (p_contract_id, 1, p_instalment_number,
                p_due_date, COALESCE(p_payment_date, current_date),
                p_amt_instalment, p_amt_payment)
        RETURNING payment_id INTO v_payment_id;
    END IF;

    v_new_balance := GREATEST(v_outstanding - p_amt_payment, 0);

    IF v_new_balance = 0 THEN
        UPDATE loan_contract
           SET outstanding_amount = 0,
               status_ref_id      = v_closed
         WHERE contract_id = p_contract_id;
    ELSE
        UPDATE loan_contract
           SET outstanding_amount = v_new_balance
         WHERE contract_id = p_contract_id;
    END IF;

    RETURN v_payment_id;
END;
$$;

COMMENT ON FUNCTION fn_register_payment(INT, SMALLINT, DATE, DATE, NUMERIC, NUMERIC) IS
    'SECURITY DEFINER: единственный путь добавить платёж и пересчитать loan_contract.outstanding_amount; EXECUTE только у job_service';

-- =====================================================================
-- 7. fn_refresh_target: перевод application.target 0 -> 1 (SECURITY DEFINER)
-- Ставит target = 1 по заявкам, у договора которых есть платёж с просрочкой
-- более 90 дней: (COALESCE(payment_date, CURRENT_DATE) - due_date) > 90.
-- Строго в одну сторону (0 -> 1): обратно target не возвращается.
-- Запрос идёт по частичному индексу idx_installments_contract.
-- Возвращает число изменённых заявок.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_refresh_target()
RETURNS INT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = credit, pg_temp
AS $$
DECLARE
    v_updated INT;
BEGIN
    UPDATE application a
       SET target = 1
     WHERE a.target = 0
       AND EXISTS (SELECT 1
                     FROM loan_contract lc
                     JOIN installments_payments p ON p.contract_id = lc.contract_id
                    WHERE lc.application_id = a.application_id
                      AND p.contract_id IS NOT NULL
                      AND COALESCE(p.payment_date, current_date) - p.due_date > 90);

    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RAISE LOG 'fn_refresh_target: заявок переведено в target = 1: %', v_updated;
    RETURN v_updated;
END;
$$;

COMMENT ON FUNCTION fn_refresh_target() IS
    'SECURITY DEFINER: application.target 0 -> 1 при просрочке по платежам договора более 90 дней; EXECUTE только у job_service';

-- =====================================================================
-- 8. fn_purge_expired_data: удаление по сроку хранения (SECURITY DEFINER)
-- Срок хранения 5 лет (data_protection.md, п. 4.2). Единственный путь
-- удалить данные: DELETE пользователям не выдаётся (БП-5).
-- Даты окончания:
--   договор: статус «закрыт» и дата последнего платежа (если платежей нет,
--   issue_date + term_months) старше 5 лет; отдельной даты закрытия
--   в схеме нет;
--   клиент: нет договоров не в статусе «закрыт» и вся его активность
--   (регистрация, заявки, решения по прошлым заявкам, закрытые договоры)
--   старше 5 лет.
-- Порядок удаления задаётся внешними ключами: платежи по прошлым кредитам,
-- договоры (каскадом платежи по договору, залог, поручители), заявки
-- (каскадом жильё), previous_application и bureau, затем client (каскадом
-- client_personal и client_financials); отдельно audit_log старше 5 лет.
-- На время транзакции выставляется app.purge = 'on': fn_audit_log в этот
-- момент не пишет копии удаляемых ПДн в журнал. Запуск (число строк по
-- таблицам) пишется в серверный журнал RAISE LOG, а не в audit_log.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_purge_expired_data()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = credit, pg_temp
AS $$
DECLARE
    v_cutoff   DATE := (current_date - interval '5 years')::date;
    v_closed   INT;
    n_pay_prev BIGINT;
    n_contract BIGINT;
    n_app      BIGINT;
    n_prev     BIGINT;
    n_bureau   BIGINT;
    n_client   BIGINT;
    n_audit    BIGINT;
BEGIN
    PERFORM set_config('app.purge', 'on', true);

    SELECT r.ref_id
      INTO v_closed
      FROM ref_dictionary r
     WHERE r.category = 'loan_status'
       AND r.code     = 'закрыт';

    IF v_closed IS NULL THEN
        RAISE EXCEPTION 'В справочнике ref_dictionary (loan_status) нет статуса «закрыт»';
    END IF;

    DROP TABLE IF EXISTS pg_temp.tmp_closed_contracts;
    DROP TABLE IF EXISTS pg_temp.tmp_expired_clients;

    -- закрытые договоры и дата окончания
    CREATE TEMP TABLE tmp_closed_contracts ON COMMIT DROP AS
    SELECT lc.contract_id,
           a.client_id,
           COALESCE((SELECT max(p.payment_date)
                       FROM installments_payments p
                      WHERE p.contract_id = lc.contract_id),
                    (lc.issue_date + make_interval(months => lc.term_months))::date) AS end_date
      FROM loan_contract lc
      JOIN application   a ON a.application_id = lc.application_id
     WHERE lc.status_ref_id = v_closed;

    -- клиенты, отношения с которыми закончились более 5 лет назад
    CREATE TEMP TABLE tmp_expired_clients ON COMMIT DROP AS
    SELECT c.client_id
      FROM client c
     WHERE NOT EXISTS (SELECT 1
                         FROM application   a
                         JOIN loan_contract lc ON lc.application_id = a.application_id
                        WHERE a.client_id = c.client_id
                          AND lc.status_ref_id <> v_closed)
       AND GREATEST(
               c.created_at,
               (SELECT max(a.application_date) FROM application a WHERE a.client_id = c.client_id),
               (SELECT max(pa.decision_date) FROM previous_application pa WHERE pa.client_id = c.client_id),
               (SELECT max(t.end_date) FROM tmp_closed_contracts t WHERE t.client_id = c.client_id)
           ) < v_cutoff;

    -- 1. платежи по прошлым кредитам клиентов с истёкшим сроком
    DELETE FROM installments_payments p
     USING previous_application pa
     WHERE p.prev_application_id = pa.prev_application_id
       AND pa.client_id IN (SELECT client_id FROM tmp_expired_clients);
    GET DIAGNOSTICS n_pay_prev = ROW_COUNT;

    -- 2. закрытые договоры старше 5 лет (каскадом платежи, залог, поручители)
    DELETE FROM loan_contract lc
     USING tmp_closed_contracts t
     WHERE lc.contract_id = t.contract_id
       AND t.end_date < v_cutoff;
    GET DIAGNOSTICS n_contract = ROW_COUNT;

    -- 3. заявки клиентов с истёкшим сроком (каскадом жильё)
    DELETE FROM application
     WHERE client_id IN (SELECT client_id FROM tmp_expired_clients);
    GET DIAGNOSTICS n_app = ROW_COUNT;

    -- 4. прошлые заявки и записи бюро
    DELETE FROM previous_application
     WHERE client_id IN (SELECT client_id FROM tmp_expired_clients);
    GET DIAGNOSTICS n_prev = ROW_COUNT;

    DELETE FROM bureau
     WHERE client_id IN (SELECT client_id FROM tmp_expired_clients);
    GET DIAGNOSTICS n_bureau = ROW_COUNT;

    -- 5. клиент удаляется последним (каскадом client_personal, client_financials)
    DELETE FROM client
     WHERE client_id IN (SELECT client_id FROM tmp_expired_clients);
    GET DIAGNOSTICS n_client = ROW_COUNT;

    -- 6. журнал аудита старше 5 лет
    DELETE FROM audit_log
     WHERE changed_at < now() - interval '5 years';
    GET DIAGNOSTICS n_audit = ROW_COUNT;

    RAISE LOG 'fn_purge_expired_data: платежи по прошлым кредитам %, договоры %, заявки %, прошлые заявки %, бюро %, клиенты %, audit_log %',
              n_pay_prev, n_contract, n_app, n_prev, n_bureau, n_client, n_audit;

    PERFORM set_config('app.purge', 'off', true);
END;
$$;

COMMENT ON FUNCTION fn_purge_expired_data() IS
    'SECURITY DEFINER: удаление данных по сроку хранения 5 лет; на время транзакции app.purge = on (аудит удаления отключён); EXECUTE только у job_service';

-- =====================================================================
-- 9. fn_refresh_borrower_risk: обновление витрины (SECURITY DEFINER)
-- Единственный путь обновить mv_borrower_risk: права на REFRESH нет ни у
-- одной бизнес-роли. Функция принадлежит schema_owner, владельцу витрины.
-- Витрина создаётся в queries.sql (Q7); до этого функция создаётся
-- без ошибки, а при вызове сообщит об отсутствии витрины.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_refresh_borrower_risk()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = credit, pg_temp
AS $$
BEGIN
    REFRESH MATERIALIZED VIEW CONCURRENTLY mv_borrower_risk;
END;
$$;

COMMENT ON FUNCTION fn_refresh_borrower_risk() IS
    'SECURITY DEFINER: REFRESH MATERIALIZED VIEW mv_borrower_risk; EXECUTE только у job_service';

-- =====================================================================
-- 10. ТРИГГЕРЫ
-- =====================================================================

-- 10.1. Триггеры на loan_contract
DROP TRIGGER IF EXISTS trg_loan_contract_check_revenue ON loan_contract;
CREATE TRIGGER trg_loan_contract_check_revenue
    BEFORE INSERT OR UPDATE OF loan_amount, application_id ON loan_contract
    FOR EACH ROW EXECUTE FUNCTION fn_check_loan_vs_revenue();

DROP TRIGGER IF EXISTS trg_loan_contract_pending_status ON loan_contract;
CREATE TRIGGER trg_loan_contract_pending_status
    BEFORE INSERT ON loan_contract
    FOR EACH ROW EXECUTE FUNCTION fn_set_contract_pending_status();

DROP TRIGGER IF EXISTS trg_loan_contract_status_transition ON loan_contract;
CREATE TRIGGER trg_loan_contract_status_transition
    BEFORE UPDATE OF status_ref_id ON loan_contract
    FOR EACH ROW EXECUTE FUNCTION fn_check_contract_status_transition();

-- 10.2. Триггеры аудита на 10 таблиц с ПДн и коммерческой тайной.
-- Аргумент: столбцы первичного ключа для audit_log.record_pk.
-- Не журналируются: ref_dictionary, application_housing, audit_log.
DROP TRIGGER IF EXISTS trg_audit_client_personal ON client_personal;
CREATE TRIGGER trg_audit_client_personal
    AFTER INSERT OR UPDATE OR DELETE ON client_personal
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log('client_id');

DROP TRIGGER IF EXISTS trg_audit_guarantor ON guarantor;
CREATE TRIGGER trg_audit_guarantor
    AFTER INSERT OR UPDATE OR DELETE ON guarantor
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log('guarantor_id');

DROP TRIGGER IF EXISTS trg_audit_client ON client;
CREATE TRIGGER trg_audit_client
    AFTER INSERT OR UPDATE OR DELETE ON client
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log('client_id');

DROP TRIGGER IF EXISTS trg_audit_client_financials ON client_financials;
CREATE TRIGGER trg_audit_client_financials
    AFTER INSERT OR UPDATE OR DELETE ON client_financials
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log('client_id,fiscal_year');

DROP TRIGGER IF EXISTS trg_audit_application ON application;
CREATE TRIGGER trg_audit_application
    AFTER INSERT OR UPDATE OR DELETE ON application
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log('application_id');

DROP TRIGGER IF EXISTS trg_audit_loan_contract ON loan_contract;
CREATE TRIGGER trg_audit_loan_contract
    AFTER INSERT OR UPDATE OR DELETE ON loan_contract
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log('contract_id');

DROP TRIGGER IF EXISTS trg_audit_collateral ON collateral;
CREATE TRIGGER trg_audit_collateral
    AFTER INSERT OR UPDATE OR DELETE ON collateral
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log('collateral_id');

DROP TRIGGER IF EXISTS trg_audit_previous_application ON previous_application;
CREATE TRIGGER trg_audit_previous_application
    AFTER INSERT OR UPDATE OR DELETE ON previous_application
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log('prev_application_id');

DROP TRIGGER IF EXISTS trg_audit_bureau ON bureau;
CREATE TRIGGER trg_audit_bureau
    AFTER INSERT OR UPDATE OR DELETE ON bureau
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log('bureau_id');

DROP TRIGGER IF EXISTS trg_audit_installments_payments ON installments_payments;
CREATE TRIGGER trg_audit_installments_payments
    AFTER INSERT OR UPDATE OR DELETE ON installments_payments
    FOR EACH ROW EXECUTE FUNCTION fn_audit_log('payment_id');

COMMIT;
