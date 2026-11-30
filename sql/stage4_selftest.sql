-- =====================================================================
-- stage4_selftest.sql: самопроверка этапа 4 (функции, триггеры, аудит)
-- Для DBeaver / pgAdmin: без метакоманд psql, запускается ЦЕЛИКОМ одним
-- скриптом, в конце выводит таблицу «тест / ожидалось / получилось / OK».
--
-- Запускать под суперпользователем (postgres) после: schema.sql, seed.sql,
-- triggers_functions.sql, roles.sql, queries.sql (нужна витрина mv_borrower_risk).
--
-- Как работает: роли переключаются командой SET ROLE (суперпользователь может
-- стать любой ролью), поэтому проверяются права и триггеры ролей
-- credit_manager, underwriter, collector, job_service.
-- Важно: при SET ROLE значение session_user остаётся «postgres»,
-- поэтому в audit_log.db_user здесь будет postgres, а не manager_user.
-- Проверка, что db_user = ЛИЧНАЯ учётная запись, делается только входом
-- под manager_user в отдельном подключении (см. RUN_STAGE4.md, шаг 6).
--
-- Побочные эффекты: создаёт демо-клиента/заявку/договор LC-DEMO-000001 и
-- в конце удаляет их. В audit_log остаются записи об этих операциях.
-- fn_refresh_target здесь НЕ вызывается: она меняет target у всех заявок
-- с просрочкой (при желании раскомментируйте тест T13).
-- =====================================================================

SET search_path = credit;
RESET ROLE;

DROP TABLE IF EXISTS pg_temp.t4_result;
DROP TABLE IF EXISTS pg_temp.t4_ids;
CREATE TEMP TABLE t4_result (n serial, test text, expected text, actual text, ok boolean);
CREATE TEMP TABLE t4_ids (client_id int, application_id int, contract_id int);

-- ---------------------------------------------------------------------
-- Подготовка: уборка прошлого запуска и демо-данные (от суперпользователя)
-- ---------------------------------------------------------------------
-- договор прошлого запуска (если он прервался) убираем по номеру
DELETE FROM loan_contract WHERE contract_number = 'LC-DEMO-000001';

-- Демо-клиент, выручка и заявка создаются от имени менеджера: заодно
-- проверяются его права INSERT. Идентификаторы сохраняются в t4_ids.
DO $$
DECLARE
    v_client INT; v_app INT;
BEGIN
    SET LOCAL ROLE credit_manager;
    INSERT INTO client (client_type_ref_id, gender, birth_year, education_ref_id,
                        family_status_ref_id, income_type_ref_id, cnt_children, own_car, own_realty)
    VALUES ((SELECT min(ref_id) FROM ref_dictionary WHERE category = 'client_type'), 'M', 1990,
            (SELECT min(ref_id) FROM ref_dictionary WHERE category = 'education'),
            (SELECT min(ref_id) FROM ref_dictionary WHERE category = 'family_status'),
            (SELECT min(ref_id) FROM ref_dictionary WHERE category = 'income_type'),
            0, false, false)
    RETURNING client_id INTO v_client;

    INSERT INTO client_financials (client_id, fiscal_year, revenue, net_profit)
    VALUES (v_client, 2025, 1000000, 200000);

    INSERT INTO application (client_id, contract_type_ref_id, application_date,
                             amt_income_total, amt_credit, amt_annuity, region_rating)
    VALUES (v_client, (SELECT min(ref_id) FROM ref_dictionary WHERE category = 'contract_type'),
            DATE '2026-03-14', 1000000, 400000, 20000, 2)
    RETURNING application_id INTO v_app;

    RESET ROLE;
    INSERT INTO t4_ids (client_id, application_id) VALUES (v_client, v_app);
    INSERT INTO t4_result (test, expected, actual, ok)
    VALUES ('T0 менеджер создаёт клиента, выручку и заявку', 'без ошибок', 'без ошибок', true);
EXCEPTION WHEN OTHERS THEN
    RESET ROLE;
    INSERT INTO t4_result (test, expected, actual, ok)
    VALUES ('T0 менеджер создаёт клиента, выручку и заявку', 'без ошибок', SQLSTATE || ' ' || SQLERRM, false);
END $$;

-- ---------------------------------------------------------------------
-- T1. Сумма больше 50 % выручки: ошибка check_violation (23514)
-- ---------------------------------------------------------------------
DO $$
DECLARE v_app INT := (SELECT application_id FROM t4_ids); v_state TEXT; v_msg TEXT := 'ошибки не было';
BEGIN
    BEGIN
        SET LOCAL ROLE credit_manager;
        INSERT INTO loan_contract (application_id, contract_number, issue_date, loan_amount,
                                   interest_rate, term_months, outstanding_amount, status_ref_id)
        VALUES (v_app, 'LC-DEMO-000001', DATE '2026-03-20', 800000, 14.5, 24, 800000,
                (SELECT ref_id FROM ref_dictionary WHERE category = 'loan_status' AND code = 'действует'));
        v_state := 'OK';
    EXCEPTION WHEN OTHERS THEN v_state := SQLSTATE; v_msg := left(SQLERRM, 90);
    END;
    RESET ROLE;
    INSERT INTO t4_result (test, expected, actual, ok)
    VALUES ('T1 800 000 > 50 % выручки 1 000 000', '23514', v_state || ' ' || v_msg, v_state = '23514');
END $$;

-- ---------------------------------------------------------------------
-- T2. Допустимая сумма + передан статус «действует»: триггер ставит «ожидает утверждения»
-- ---------------------------------------------------------------------
DO $$
DECLARE v_app INT := (SELECT application_id FROM t4_ids); v_status TEXT; v_cid INT;
BEGIN
    SET LOCAL ROLE credit_manager;
    INSERT INTO loan_contract (application_id, contract_number, issue_date, loan_amount,
                               interest_rate, term_months, outstanding_amount, status_ref_id)
    VALUES (v_app, 'LC-DEMO-000001', DATE '2026-03-20', 400000, 14.5, 24, 400000,
            (SELECT ref_id FROM ref_dictionary WHERE category = 'loan_status' AND code = 'действует'))
    RETURNING contract_id INTO v_cid;
    SELECT r.code INTO v_status FROM loan_contract lc JOIN ref_dictionary r ON r.ref_id = lc.status_ref_id
     WHERE lc.contract_id = v_cid;
    RESET ROLE;
    UPDATE t4_ids SET contract_id = v_cid;
    INSERT INTO t4_result (test, expected, actual, ok)
    VALUES ('T2 новый договор получает статус принудительно', 'ожидает утверждения', v_status, v_status = 'ожидает утверждения');
EXCEPTION WHEN OTHERS THEN
    RESET ROLE;
    INSERT INTO t4_result (test, expected, actual, ok)
    VALUES ('T2 новый договор получает статус принудительно', 'ожидает утверждения', SQLSTATE || ' ' || left(SQLERRM, 90), false);
END $$;

-- ---------------------------------------------------------------------
-- Вспомогательная функция для переходов статуса (создаётся в pg_temp)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pg_temp.t4_move(p_role text, p_status text, p_expected text, p_name text)
RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v_state TEXT := 'OK'; v_msg TEXT := '';
BEGIN
    BEGIN
        EXECUTE format('SET LOCAL ROLE %I', p_role);
        UPDATE credit.loan_contract
           SET status_ref_id = (SELECT ref_id FROM credit.ref_dictionary WHERE category = 'loan_status' AND code = p_status)
         WHERE contract_number = 'LC-DEMO-000001';
    EXCEPTION WHEN OTHERS THEN v_state := SQLSTATE; v_msg := left(SQLERRM, 80);
    END;
    RESET ROLE;
    INSERT INTO pg_temp.t4_result (test, expected, actual, ok)
    VALUES (p_name, p_expected, v_state || ' ' || v_msg, v_state = p_expected);
END $f$;

SELECT pg_temp.t4_move('collector',   'действует', '42501', 'T3 взыскание: «ожидает» -> «действует» запрещено');
SELECT pg_temp.t4_move('underwriter', 'действует', 'OK',    'T4 андеррайтер: «ожидает» -> «действует» разрешено');

-- T5. Уровень риска: долг 400 000 / выручка 1 000 000 = 0.40 -> HIGH
DO $$
DECLARE v_res TEXT; v_client INT := (SELECT client_id FROM t4_ids);
BEGIN
    SET LOCAL ROLE underwriter;
    v_res := fn_credit_risk_level(v_client);
    RESET ROLE;
    INSERT INTO t4_result (test, expected, actual, ok) VALUES ('T5 fn_credit_risk_level (0.40)', 'HIGH', v_res, v_res = 'HIGH');
EXCEPTION WHEN OTHERS THEN
    RESET ROLE;
    INSERT INTO t4_result (test, expected, actual, ok) VALUES ('T5 fn_credit_risk_level (0.40)', 'HIGH', SQLSTATE || ' ' || left(SQLERRM, 80), false);
END $$;

SELECT pg_temp.t4_move('collector', 'просрочен', 'OK',    'T6 взыскание: «действует» -> «просрочен» разрешено');
SELECT pg_temp.t4_move('collector', 'закрыт',    '23514', 'T7 закрыть договор пользователь не может');

-- ---------------------------------------------------------------------
-- T8. Приём платежа job_service: остаток 400 000 - 20 000 = 380 000
-- ---------------------------------------------------------------------
DO $$
DECLARE v_cid INT := (SELECT contract_id FROM t4_ids); v_pay BIGINT; v_left NUMERIC;
BEGIN
    SET LOCAL ROLE job_service;
    v_pay := fn_register_payment(v_cid, 1::smallint, DATE '2026-04-20', DATE '2026-04-20', 20000, 20000);
    RESET ROLE;
    SELECT outstanding_amount INTO v_left FROM loan_contract WHERE contract_id = v_cid;
    INSERT INTO t4_result (test, expected, actual, ok) VALUES ('T8 fn_register_payment уменьшает остаток', '380000.00', v_left::text, v_left = 380000);
EXCEPTION WHEN OTHERS THEN
    RESET ROLE;
    INSERT INTO t4_result (test, expected, actual, ok) VALUES ('T8 fn_register_payment уменьшает остаток', '380000.00', SQLSTATE || ' ' || left(SQLERRM, 80), false);
END $$;

-- ---------------------------------------------------------------------
-- T9-T12. Закрытые двери: менеджер не вызывает служебные функции,
-- не пишет в audit_log и не правит остаток напрямую
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pg_temp.t4_denied(p_role text, p_sql text, p_name text)
RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v_state TEXT := 'OK';
BEGIN
    BEGIN
        EXECUTE format('SET LOCAL ROLE %I', p_role);
        EXECUTE p_sql;
    EXCEPTION WHEN OTHERS THEN v_state := SQLSTATE;
    END;
    RESET ROLE;
    INSERT INTO pg_temp.t4_result (test, expected, actual, ok)
    VALUES (p_name, '42501 (нет прав)', v_state, v_state = '42501');
END $f$;

SELECT pg_temp.t4_denied('credit_manager', 'SELECT credit.fn_register_payment(1, 1::smallint, current_date, current_date, 1, 1)', 'T9 менеджер не может вызвать fn_register_payment');
SELECT pg_temp.t4_denied('credit_manager', $q$INSERT INTO credit.audit_log(table_name, operation, old_data) VALUES ('x', 'DELETE', '{}')$q$, 'T10 менеджер не может писать в audit_log');
SELECT pg_temp.t4_denied('credit_manager', 'UPDATE credit.loan_contract SET outstanding_amount = 0 WHERE contract_number = ''LC-DEMO-000001''', 'T11 менеджер не может править остаток напрямую');
SELECT pg_temp.t4_denied('collector',      'SELECT credit.fn_purge_expired_data()', 'T12 взыскание не может запускать очистку');

-- ---------------------------------------------------------------------
-- T13. Аудит: по договору есть записи INSERT и UPDATE; db_user = session_user
-- ---------------------------------------------------------------------
INSERT INTO t4_result (test, expected, actual, ok)
SELECT 'T13 аудит договора: INSERT и 3 UPDATE (статус, статус, остаток)',
       '>= 4 записей, db_user = session_user',
       count(*) || ' записей, db_user: ' || string_agg(DISTINCT db_user, ','),
       count(*) >= 4 AND bool_and(db_user = session_user)
FROM audit_log
WHERE table_name = 'loan_contract' AND record_pk = (SELECT contract_id::text FROM t4_ids);

-- T14. Обход аудита: менеджер ставит app.purge = on, запись в журнале всё равно появляется
DO $$
DECLARE v_client INT := (SELECT client_id FROM t4_ids); v_before BIGINT; v_after BIGINT;
BEGIN
    SELECT count(*) INTO v_before FROM audit_log WHERE table_name = 'client_financials';
    SET LOCAL ROLE credit_manager;
    PERFORM set_config('app.purge', 'on', true);
    INSERT INTO client_financials (client_id, fiscal_year, revenue, net_profit) VALUES (v_client, 2024, 900000, 100000);
    RESET ROLE;
    SELECT count(*) INTO v_after FROM audit_log WHERE table_name = 'client_financials';
    INSERT INTO t4_result (test, expected, actual, ok)
    VALUES ('T14 app.purge=on у менеджера не отключает аудит', '+1 запись', '+' || (v_after - v_before) || ' запись', v_after = v_before + 1);
EXCEPTION WHEN OTHERS THEN
    RESET ROLE;
    INSERT INTO t4_result (test, expected, actual, ok) VALUES ('T14 app.purge=on у менеджера не отключает аудит', '+1 запись', SQLSTATE || ' ' || left(SQLERRM, 80), false);
END $$;

-- ---------------------------------------------------------------------
-- T15. Обновление витрины job_service (нужен queries.sql, Q7)
-- ---------------------------------------------------------------------
DO $$
BEGIN
    SET LOCAL ROLE job_service;
    PERFORM fn_refresh_borrower_risk();
    RESET ROLE;
    INSERT INTO t4_result (test, expected, actual, ok) VALUES ('T15 fn_refresh_borrower_risk', 'без ошибок', 'без ошибок', true);
EXCEPTION
    WHEN undefined_table THEN
        RESET ROLE;
        INSERT INTO t4_result (test, expected, actual, ok) VALUES ('T15 fn_refresh_borrower_risk', 'без ошибок', 'ПРОПУСК: витрина не создана, запустите queries.sql', NULL);
    WHEN OTHERS THEN
        RESET ROLE;
        INSERT INTO t4_result (test, expected, actual, ok) VALUES ('T15 fn_refresh_borrower_risk', 'без ошибок', SQLSTATE || ' ' || left(SQLERRM, 80), false);
END $$;

-- Необязательно (меняет target у всех просроченных заявок), раскомментируйте при желании:
-- SET ROLE job_service; SELECT fn_refresh_target(); RESET ROLE;

-- ---------------------------------------------------------------------
-- Уборка демо-данных (суперпользователь; записи об удалении попадут в аудит)
-- ---------------------------------------------------------------------
RESET ROLE;
DELETE FROM loan_contract WHERE contract_id    = (SELECT contract_id    FROM t4_ids);
DELETE FROM application   WHERE application_id = (SELECT application_id FROM t4_ids);
DELETE FROM client        WHERE client_id      = (SELECT client_id      FROM t4_ids);

-- =====================================================================
-- ИТОГ: смотрите две таблицы ниже (в DBeaver это две вкладки результатов)
-- =====================================================================
SELECT n, test AS "тест", expected AS "ожидалось", actual AS "получилось",
       CASE ok WHEN true THEN 'OK' WHEN false THEN 'ОШИБКА' ELSE 'ПРОПУСК' END AS "итог"
FROM t4_result ORDER BY n;

SELECT count(*) FILTER (WHERE ok)            AS passed,
       count(*) FILTER (WHERE ok IS FALSE)   AS failed,
       count(*) FILTER (WHERE ok IS NULL)    AS skipped
FROM t4_result;
