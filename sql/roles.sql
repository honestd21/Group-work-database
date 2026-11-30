-- =====================================================================
-- Этап 5 (реализация этапа 2.4): роли, представления и права доступа
-- СУБД: PostgreSQL 16+ | Схема: credit | База: credit_db
-- =====================================================================

-- 1. Создание ролей (идемпотентно)
DO $$
BEGIN
    -- Групповые и служебная роли без входа
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'schema_owner')     THEN CREATE ROLE schema_owner     NOLOGIN; END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'credit_manager')   THEN CREATE ROLE credit_manager   NOLOGIN; END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'underwriter')      THEN CREATE ROLE underwriter      NOLOGIN; END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'collector')        THEN CREATE ROLE collector        NOLOGIN; END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'data_analyst')     THEN CREATE ROLE data_analyst     NOLOGIN; END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'db_admin')         THEN CREATE ROLE db_admin         NOLOGIN; END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'security_officer') THEN CREATE ROLE security_officer NOLOGIN; END IF;

    -- Служебные роли со входом (учебные пароли; в проде задаются через переменные)
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'backup_service')   THEN CREATE ROLE backup_service   LOGIN REPLICATION PASSWORD 'backup_pwd'; END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'job_service')      THEN CREATE ROLE job_service      LOGIN PASSWORD 'job_pwd'; END IF;

    -- Личные учётные записи сотрудников
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'manager_user')     THEN CREATE ROLE manager_user     LOGIN PASSWORD 'manager_pwd'; END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'underwriter_user') THEN CREATE ROLE underwriter_user LOGIN PASSWORD 'underwriter_pwd'; END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'collector_user')   THEN CREATE ROLE collector_user   LOGIN PASSWORD 'collector_pwd'; END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'analyst_user')     THEN CREATE ROLE analyst_user     LOGIN PASSWORD 'analyst_pwd'; END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'security_user')    THEN CREATE ROLE security_user    LOGIN PASSWORD 'security_pwd'; END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'admin_user')       THEN CREATE ROLE admin_user       LOGIN PASSWORD 'admin'; END IF;
END $$;

-- Включение сотрудников в группы
GRANT credit_manager   TO manager_user;
GRANT underwriter      TO underwriter_user;
GRANT collector        TO collector_user;
GRANT data_analyst     TO analyst_user;
GRANT security_officer TO security_user;

-- Ограничения для аналитика (не наследуются через группу)
ALTER ROLE analyst_user SET statement_timeout = '10min';
ALTER ROLE analyst_user SET default_transaction_read_only = on;

-- 2. База данных, схема и владелец schema_owner
ALTER DATABASE credit_db SET search_path = credit;
SET search_path = credit;

REVOKE ALL ON DATABASE credit_db FROM PUBLIC;
GRANT CONNECT ON DATABASE credit_db
    TO credit_manager, underwriter, collector, data_analyst, db_admin,
       security_officer, backup_service, job_service;

-- Правка для этапа 6 (db_access.py): временные таблицы при batch-load
GRANT TEMPORARY ON DATABASE credit_db TO credit_manager, schema_owner;

ALTER SCHEMA credit OWNER TO schema_owner;

-- Передача владения таблицами и функциями схеме schema_owner
DO $$
DECLARE r record;
BEGIN
    FOR r IN SELECT tablename FROM pg_tables WHERE schemaname = 'credit' LOOP
        EXECUTE format('ALTER TABLE credit.%I OWNER TO schema_owner', r.tablename);
    END LOOP;
    FOR r IN SELECT p.oid::regprocedure AS fn
             FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
             WHERE n.nspname = 'credit' LOOP
        EXECUTE format('ALTER FUNCTION %s OWNER TO schema_owner', r.fn);
    END LOOP;
END $$;

REVOKE ALL ON SCHEMA credit FROM PUBLIC;
GRANT USAGE ON SCHEMA credit
    TO credit_manager, underwriter, collector, data_analyst, db_admin,
       security_officer, backup_service, job_service;

ALTER DEFAULT PRIVILEGES FOR ROLE schema_owner IN SCHEMA credit
    REVOKE ALL ON TABLES FROM PUBLIC;
ALTER DEFAULT PRIVILEGES FOR ROLE schema_owner
    REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA credit FROM PUBLIC;

-- 3. Представления (создаются от имени schema_owner)
CREATE OR REPLACE VIEW credit.v_client_anon WITH (security_barrier = true) AS
SELECT c.client_id,
       c.gender,
       CASE WHEN a.age < 25 THEN '18-24'
            WHEN a.age < 35 THEN '25-34'
            WHEN a.age < 45 THEN '35-44'
            WHEN a.age < 55 THEN '45-54'
            WHEN a.age < 65 THEN '55-64'
            ELSE '65+' END                          AS age_group,
       c.education_ref_id,
       c.family_status_ref_id,
       c.income_type_ref_id,
       CASE WHEN o.code IS NULL THEN 'Не указано'
            WHEN o.code IN ('Managers','High skill tech staff','IT staff',
                            'Accountants','HR staff')
                 THEN 'Руководители и специалисты'
            WHEN o.code IN ('Core staff','Secretaries','Realty agents')
                 THEN 'Офисный и основной персонал'
            WHEN o.code IN ('Laborers','Low-skill Laborers','Drivers')
                 THEN 'Рабочие и водители'
            ELSE 'Сфера услуг и торговли' END       AS occupation_group,
       CASE WHEN c.cnt_children >= 3 THEN '3+'
            ELSE c.cnt_children::text END           AS children_group,
       c.own_car,
       c.own_realty
FROM credit.client c
CROSS JOIN LATERAL (SELECT extract(year FROM current_date)::int - c.birth_year AS age) a
LEFT JOIN credit.ref_dictionary o ON o.ref_id = c.occupation_ref_id;

ALTER VIEW credit.v_client_anon OWNER TO schema_owner;

CREATE OR REPLACE VIEW credit.v_payments_current WITH (security_barrier = true) AS
SELECT payment_id, contract_id, instalment_version, instalment_number,
       due_date, payment_date, amt_instalment, amt_payment
FROM credit.installments_payments
WHERE contract_id IS NOT NULL;

ALTER VIEW credit.v_payments_current OWNER TO schema_owner;

REVOKE ALL ON ALL TABLES IN SCHEMA credit
    FROM credit_manager, underwriter, collector, data_analyst, db_admin, security_officer, job_service;

-- 4. Права: Кредитный менеджер (credit_manager)
GRANT SELECT ON credit.ref_dictionary TO credit_manager;
GRANT SELECT, INSERT, UPDATE ON credit.client, credit.client_personal, credit.client_financials,
      credit.application_housing, credit.collateral, credit.guarantor TO credit_manager;
GRANT SELECT, INSERT ON credit.loan_contract TO credit_manager;
GRANT SELECT ON credit.application TO credit_manager;
GRANT INSERT (client_id, contract_type_ref_id, application_date,
              amt_income_total, amt_credit, amt_annuity, amt_goods_price,
              cnt_fam_members, region_rating, region_population_relative)
      ON credit.application TO credit_manager;
GRANT UPDATE (client_id, contract_type_ref_id, application_date,
              amt_income_total, amt_credit, amt_annuity, amt_goods_price,
              cnt_fam_members, region_rating, region_population_relative)
      ON credit.application TO credit_manager;

-- Правка для этапа 6 (db_access.py): setval() после batch-load
GRANT USAGE, UPDATE ON ALL SEQUENCES IN SCHEMA credit TO credit_manager;

-- 5. Права: Андеррайтер (underwriter)
GRANT SELECT ON credit.ref_dictionary, credit.client, credit.client_financials, credit.application,
      credit.application_housing, credit.loan_contract, credit.collateral, credit.previous_application,
      credit.bureau, credit.installments_payments TO underwriter;
GRANT UPDATE (ext_source_1, ext_source_2, ext_source_3, bureau_enquiries_cnt)
      ON credit.application TO underwriter;
GRANT UPDATE (status_ref_id, interest_rate, term_months)
      ON credit.loan_contract TO underwriter;
GRANT EXECUTE ON FUNCTION credit.fn_credit_risk_level(INT) TO underwriter;

-- 6. Права: Служба взыскания (collector)
GRANT SELECT ON credit.ref_dictionary, credit.v_payments_current TO collector;
GRANT SELECT (client_id, last_name, first_name, middle_name, phone)
      ON credit.client_personal TO collector;
GRANT SELECT (application_id, client_id) ON credit.application TO collector;
GRANT SELECT (contract_id, application_id, contract_number, issue_date,
              loan_amount, term_months, outstanding_amount, status_ref_id)
      ON credit.loan_contract TO collector;
GRANT UPDATE (status_ref_id) ON credit.loan_contract TO collector;

-- 7. Права: Аналитик данных (data_analyst)
GRANT SELECT ON credit.ref_dictionary, credit.v_client_anon, credit.client_financials, credit.application,
      credit.application_housing, credit.loan_contract, credit.collateral, credit.previous_application,
      credit.bureau, credit.installments_payments TO data_analyst;

-- Если витрина mv_borrower_risk уже создана, сразу выдаём SELECT аналитику
DO $$
BEGIN
    IF to_regclass('credit.mv_borrower_risk') IS NOT NULL THEN
        EXECUTE 'GRANT SELECT ON credit.mv_borrower_risk TO data_analyst';
    END IF;
END $$;

-- 8. Права: Служба безопасности (security_officer)
GRANT SELECT ON credit.audit_log TO security_officer;

-- 9. Права: Администратор БД (db_admin + admin_user)
GRANT SELECT, INSERT, UPDATE, DELETE ON credit.ref_dictionary TO db_admin;
GRANT pg_monitor TO db_admin;
GRANT db_admin TO admin_user;
ALTER ROLE admin_user CREATEROLE;
GRANT credit_manager, underwriter, collector, data_analyst, security_officer
      TO admin_user WITH ADMIN OPTION, INHERIT FALSE, SET FALSE;
GRANT schema_owner TO admin_user WITH INHERIT FALSE, SET TRUE;

-- 10. Права: Служебные роли (backup_service, job_service)
GRANT pg_read_all_data TO backup_service;
GRANT EXECUTE ON FUNCTION credit.fn_register_payment(INT, SMALLINT, DATE, DATE, NUMERIC, NUMERIC),
                          credit.fn_refresh_target(),
                          credit.fn_purge_expired_data(),
                          credit.fn_refresh_borrower_risk() TO job_service;