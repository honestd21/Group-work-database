SET search_path = credit;

WITH checks(test_id, role_name, check_desc, actual, expected) AS (
    VALUES
    -- Запреты для data_analyst
    ('R01', 'data_analyst', 'НЕТ SELECT на client_personal',
        has_table_privilege('data_analyst', 'credit.client_personal', 'SELECT'), false),
    ('R02', 'data_analyst', 'НЕТ SELECT на client напрямую',
        has_table_privilege('data_analyst', 'credit.client', 'SELECT'), false),
    ('R03', 'data_analyst', 'ЕСТЬ SELECT на v_client_anon',
        has_table_privilege('data_analyst', 'credit.v_client_anon', 'SELECT'), true),
    ('R04', 'data_analyst', 'НЕТ EXECUTE на fn_credit_risk_level',
        has_function_privilege('data_analyst', 'credit.fn_credit_risk_level(int)', 'EXECUTE'), false),

    -- Запреты и права для collector
    ('R05', 'collector', 'НЕТ SELECT на passport_no в client_personal',
        has_column_privilege('collector', 'credit.client_personal', 'passport_no', 'SELECT'), false),
    ('R06', 'collector', 'ЕСТЬ SELECT на phone в client_personal',
        has_column_privilege('collector', 'credit.client_personal', 'phone', 'SELECT'), true),
    ('R07', 'collector', 'НЕТ SELECT на interest_rate в loan_contract',
        has_column_privilege('collector', 'credit.loan_contract', 'interest_rate', 'SELECT'), false),
    ('R08', 'collector', 'ЕСТЬ UPDATE на status_ref_id в loan_contract',
        has_column_privilege('collector', 'credit.loan_contract', 'status_ref_id', 'UPDATE'), true),
    ('R09', 'collector', 'ЕСТЬ SELECT на v_payments_current (и нет на installments_payments)',
        has_table_privilege('collector', 'credit.v_payments_current', 'SELECT')
        AND NOT has_table_privilege('collector', 'credit.installments_payments', 'SELECT'), true),

    -- Запреты и права для credit_manager
    ('R10', 'credit_manager', 'НЕТ DELETE на application',
        has_table_privilege('credit_manager', 'credit.application', 'DELETE'), false),
    ('R11', 'credit_manager', 'НЕТ UPDATE на target в application',
        has_column_privilege('credit_manager', 'credit.application', 'target', 'UPDATE'), false),
    ('R12', 'credit_manager', 'НЕТ UPDATE на loan_contract',
        has_table_privilege('credit_manager', 'credit.loan_contract', 'UPDATE'), false),
    ('R13', 'credit_manager', 'ЕСТЬ TEMPORARY на credit_db (для batch-load)',
        has_database_privilege('credit_manager', 'credit_db', 'TEMP'), true),

    -- Запреты и права для underwriter
    ('R14', 'underwriter', 'НЕТ UPDATE на target в application',
        has_column_privilege('underwriter', 'credit.application', 'target', 'UPDATE'), false),
    ('R15', 'underwriter', 'ЕСТЬ UPDATE на ext_source_1 в application',
        has_column_privilege('underwriter', 'credit.application', 'ext_source_1', 'UPDATE'), true),
    ('R16', 'underwriter', 'НЕТ INSERT на installments_payments',
        has_table_privilege('underwriter', 'credit.installments_payments', 'INSERT'), false),
    ('R17', 'underwriter', 'ЕСТЬ EXECUTE на fn_credit_risk_level',
        has_function_privilege('underwriter', 'credit.fn_credit_risk_level(int)', 'EXECUTE'), true),

    -- СБ, администратор, служебные роли
    ('R18', 'security_officer', 'ЕСТЬ SELECT на audit_log и НЕТ на client',
        has_table_privilege('security_officer', 'credit.audit_log', 'SELECT')
        AND NOT has_table_privilege('security_officer', 'credit.client', 'SELECT'), true),
    ('R19', 'db_admin', 'НЕТ SELECT на loan_contract и audit_log',
        NOT has_table_privilege('db_admin', 'credit.loan_contract', 'SELECT')
        AND NOT has_table_privilege('db_admin', 'credit.audit_log', 'SELECT'), true),
    ('R20', 'job_service', 'ЕСТЬ EXECUTE на 4 служебные функции',
        has_function_privilege('job_service', 'credit.fn_register_payment(int,smallint,date,date,numeric,numeric)', 'EXECUTE')
        AND has_function_privilege('job_service', 'credit.fn_refresh_target()', 'EXECUTE')
        AND has_function_privilege('job_service', 'credit.fn_purge_expired_data()', 'EXECUTE')
        AND has_function_privilege('job_service', 'credit.fn_refresh_borrower_risk()', 'EXECUTE'), true)
)
SELECT test_id, role_name, check_desc,
       CASE WHEN actual = expected THEN 'PASS' ELSE 'FAIL' END AS status
FROM checks
ORDER BY test_id;