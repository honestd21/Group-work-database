-- =====================================================================
-- seed.sql: начальная загрузка данных (датасет Home Credit + синтетика)
-- СУБД: PostgreSQL 16+, схема credit; запуск через psql
--
-- Что делает:
--   1. читает CSV датасета Home Credit Default Risk во временную схему stg;
--   2. заполняет ref_dictionary, client, application, previous_application,
--      bureau и платежи по прошлым кредитам из реальных данных;
--   3. генерирует синтетику: клиентов, ПДн (из пула Faker), выручку,
--      договоры, платежи по договорам, залог и поручителей;
--   4. проверяет согласованность данных и удаляет временную схему.
-- Правила генерации, формулы и seed: docs/synthetic_data.md.
--
-- Порядок запуска проекта: schema.sql, seed.sql, triggers_functions.sql,
-- roles.sql, queries.sql. Скрипт выполняется ДО создания триггеров
-- (data_protection.md, п. 2.4) и проверяет это.
--
-- Входные файлы (пути относительно папки, из которой запущен psql; \copy
-- не подставляет переменные, поэтому пути заданы прямо в командах):
--   data/raw/application_train.csv
--   data/raw/previous_application.csv
--   data/raw/bureau.csv
--   data/raw/installments_payments.csv
--   data/synthetic/person_pool.csv    (python python/generate_person_pool.py)
--
-- Запуск из корня проекта:
--   psql -U <user> -d <db> -f sql/seed.sql
-- Ориентир по времени: десятки минут (загрузка 13,6 млн строк платежей и
-- вставка около 7 млн строк в таблицы с индексами); временной схеме stg
-- нужно примерно 3 ГБ на диске.
-- =====================================================================

\set ON_ERROR_STOP on
\timing on

SET search_path = credit;
SET work_mem = '256MB';
SET maintenance_work_mem = '512MB';
SET synchronous_commit = off;

-- ---------------------------------------------------------------------
-- 0. Проверки перед загрузкой
-- ---------------------------------------------------------------------
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM credit.client)
       OR EXISTS (SELECT 1 FROM credit.ref_dictionary) THEN
        RAISE EXCEPTION 'seed.sql: таблицы уже содержат данные. Пересоздайте схему (schema.sql) и запустите скрипт заново.';
    END IF;

    IF EXISTS (SELECT 1
                 FROM pg_trigger t
                 JOIN pg_class c     ON c.oid = t.tgrelid
                 JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE n.nspname = 'credit'
                  AND NOT t.tgisinternal) THEN
        RAISE EXCEPTION 'seed.sql: в схеме credit уже есть триггеры. Первичная загрузка идёт до triggers_functions.sql.';
    END IF;
END $$;

-- ---------------------------------------------------------------------
-- 1. Временная схема stg и вспомогательные функции
-- ---------------------------------------------------------------------
DROP SCHEMA IF EXISTS stg CASCADE;
CREATE SCHEMA stg;

-- Опорная дата проекта: момент «выгрузки» данных. От неё считаются даты
-- заявок (docs/synthetic_data.md, п. 2).
CREATE FUNCTION stg.ref_date() RETURNS date
LANGUAGE sql IMMUTABLE AS $$ SELECT DATE '2026-06-30' $$;

-- Детерминированное «случайное» число в [0, 1) по ключу и соли. Вместо
-- random() используется хеш md5: результат не зависит от плана запроса и
-- порядка строк, поэтому повторный запуск даёт те же данные.
CREATE FUNCTION stg.h(k bigint, salt int) RETURNS double precision
LANGUAGE sql IMMUTABLE AS $$
    SELECT ('x' || substr(md5(k::text || ':' || salt::text), 1, 8))::bit(32)::bigint
           / 4294967296.0
$$;

-- Таблица из n текстовых столбцов c1..cn под CSV без привязки к порядку
-- столбцов в файле.
CREATE FUNCTION stg.make_raw(p_table text, p_ncols int) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('CREATE UNLOGGED TABLE stg.%I (%s)', p_table,
                   (SELECT string_agg('c' || i || ' text', ', ' ORDER BY i)
                      FROM generate_series(1, p_ncols) AS i));
END $$;

-- Представление над «сырой» таблицей: столбцы выбираются по именам из строки
-- заголовка CSV (она загружена как обычная строка и находится по p_first).
-- Если файл с другим порядком столбцов, загрузка не ломается; если нужного
-- столбца нет, скрипт останавливается с понятным сообщением.
CREATE FUNCTION stg.map_view(p_raw text, p_view text, p_first text, p_want text[])
RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    v_hdr  jsonb;
    v_cols text := '';
    v_name text;
    v_pos  int;
    v_n    int;
BEGIN
    EXECUTE format('SELECT to_jsonb(r) FROM stg.%I r WHERE r.c1 = %L LIMIT 1', p_raw, p_first)
       INTO v_hdr;
    IF v_hdr IS NULL THEN
        RAISE EXCEPTION 'map_view: в % не найдена строка заголовка (первый столбец %)', p_raw, p_first;
    END IF;
    v_n := (SELECT count(*) FROM jsonb_object_keys(v_hdr));

    FOREACH v_name IN ARRAY p_want LOOP
        v_pos := NULL;
        FOR i IN 1..v_n LOOP
            IF v_hdr ->> ('c' || i) = v_name THEN
                v_pos := i;
                EXIT;
            END IF;
        END LOOP;
        IF v_pos IS NULL THEN
            RAISE EXCEPTION 'map_view: столбец % не найден в заголовке файла (%)', v_name, p_raw;
        END IF;
        v_cols := v_cols || format('%s c%s AS %I',
                                   CASE WHEN v_cols = '' THEN '' ELSE ',' END,
                                   v_pos, lower(v_name));
    END LOOP;

    EXECUTE format('CREATE VIEW stg.%I AS SELECT %s FROM stg.%I WHERE c1 <> %L',
                   p_view, v_cols, p_raw, p_first);
END $$;

-- ---------------------------------------------------------------------
-- 2. Загрузка CSV (\copy читает файлы на стороне клиента)
-- ---------------------------------------------------------------------
\echo '== Загрузка CSV во временную схему stg'

SELECT stg.make_raw('app_raw', 122),
       stg.make_raw('prev_raw', 37),
       stg.make_raw('bureau_raw', 17);

-- Три широких файла читаются без пропуска заголовка: строка заголовка нужна
-- stg.map_view, чтобы найти столбцы по именам.
\copy stg.app_raw FROM 'data/raw/application_train.csv' WITH (FORMAT csv)
\copy stg.prev_raw FROM 'data/raw/previous_application.csv' WITH (FORMAT csv)
\copy stg.bureau_raw FROM 'data/raw/bureau.csv' WITH (FORMAT csv)

-- Платежи: 8 столбцов, заголовок пропускается; типы заданы, поэтому при
-- другой структуре файла загрузка завершится ошибкой преобразования.
CREATE UNLOGGED TABLE stg.inst_raw (
    sk_id_prev              int,
    sk_id_curr              int,
    num_instalment_version  numeric,
    num_instalment_number   numeric,
    days_instalment         numeric,
    days_entry_payment      numeric,
    amt_instalment          numeric,
    amt_payment             numeric
);
\copy stg.inst_raw FROM 'data/raw/installments_payments.csv' WITH (FORMAT csv, HEADER true)

-- Пул персональных данных (Faker, ru_RU): строки раздаются клиентам и поручителям.
CREATE UNLOGGED TABLE stg.person_pool (
    pool_id              bigint GENERATED ALWAYS AS IDENTITY,
    gender               char(1),
    last_name            text,
    first_name           text,
    middle_name          text,
    passport_no          text,
    phone                text,
    email                text,
    registration_address text
);
\copy stg.person_pool (gender, last_name, first_name, middle_name, passport_no, phone, email, registration_address) FROM 'data/synthetic/person_pool.csv' WITH (FORMAT csv, HEADER true)

SELECT stg.map_view('app_raw', 'app', 'SK_ID_CURR', ARRAY[
    'SK_ID_CURR', 'TARGET', 'NAME_CONTRACT_TYPE', 'CODE_GENDER', 'FLAG_OWN_CAR',
    'FLAG_OWN_REALTY', 'CNT_CHILDREN', 'AMT_INCOME_TOTAL', 'AMT_CREDIT',
    'AMT_ANNUITY', 'AMT_GOODS_PRICE', 'NAME_INCOME_TYPE', 'NAME_EDUCATION_TYPE',
    'NAME_FAMILY_STATUS', 'NAME_HOUSING_TYPE', 'REGION_POPULATION_RELATIVE',
    'DAYS_BIRTH', 'OCCUPATION_TYPE', 'CNT_FAM_MEMBERS', 'REGION_RATING_CLIENT',
    'EXT_SOURCE_1', 'EXT_SOURCE_2', 'EXT_SOURCE_3', 'APARTMENTS_AVG',
    'LIVINGAREA_AVG', 'TOTALAREA_MODE', 'FLOORSMAX_AVG', 'ELEVATORS_AVG',
    'YEARS_BUILD_AVG', 'HOUSETYPE_MODE', 'WALLSMATERIAL_MODE',
    'EMERGENCYSTATE_MODE', 'AMT_REQ_CREDIT_BUREAU_YEAR']);

SELECT stg.map_view('prev_raw', 'prev', 'SK_ID_PREV', ARRAY[
    'SK_ID_PREV', 'SK_ID_CURR', 'NAME_CONTRACT_TYPE', 'AMT_ANNUITY',
    'AMT_APPLICATION', 'AMT_CREDIT', 'NAME_CONTRACT_STATUS', 'DAYS_DECISION',
    'CODE_REJECT_REASON', 'NAME_GOODS_CATEGORY', 'CNT_PAYMENT']);

SELECT stg.map_view('bureau_raw', 'bureau', 'SK_ID_CURR', ARRAY[
    'SK_ID_CURR', 'SK_ID_BUREAU', 'CREDIT_ACTIVE', 'CREDIT_TYPE', 'DAYS_CREDIT',
    'DAYS_CREDIT_ENDDATE', 'AMT_CREDIT_SUM', 'AMT_CREDIT_SUM_DEBT',
    'AMT_CREDIT_SUM_OVERDUE', 'CREDIT_DAY_OVERDUE', 'CNT_CREDIT_PROLONG']);

-- Быстрая проверка размеров исходных данных
SELECT (SELECT count(*) FROM stg.app)        AS application_rows,
       (SELECT count(*) FROM stg.prev)       AS previous_rows,
       (SELECT count(*) FROM stg.bureau)     AS bureau_rows,
       (SELECT count(*) FROM stg.inst_raw)   AS installments_rows,
       (SELECT count(*) FROM stg.person_pool) AS person_pool_rows;

-- =====================================================================
-- 3. Преобразование и загрузка в схему credit (одна транзакция)
-- =====================================================================
\echo '== Преобразование и загрузка в схему credit'
BEGIN;

-- ---------------------------------------------------------------------
-- 3.1. ref_dictionary
-- Идентификаторы заданы блоками, чтобы они не менялись от запуска к
-- запуску и не пересекались между категориями:
--   1-2 client_type; 3-9 education (ref_id = 3 это «Secondary / secondary
--   special», как в data_map.md); 10-19 family_status; 20-29 income_type;
--   30-49 occupation; 50-55 contract_type; 60-63 loan_status
--   (60 ожидает утверждения, 61 действует, 62 просрочен, 63 закрыт);
--   64-69 housing_type; 71-74 collateral_type; 81-83 guarantor_relation;
--   90-99 walls_material; 100-109 house_type; 110-119 credit_active;
--   120-139 credit_type; 140-149 prev_contract_status; 150-169
--   reject_reason; 170-209 goods_category.
-- Значения датасета внутри блока нумеруются по алфавиту (для education
-- первым идёт «Secondary / secondary special»). Заглушки XNA и XAP в
-- справочник не попадают (docs/synthetic_data.md, п. 7).
-- ---------------------------------------------------------------------
CREATE TABLE stg.ref_block (
    category    text PRIMARY KEY,
    base        int  NOT NULL,
    size        int  NOT NULL,
    first_code  text
);
INSERT INTO stg.ref_block (category, base, size, first_code) VALUES
    ('education',            3,  7, 'Secondary / secondary special'),
    ('family_status',       10, 10, NULL),
    ('income_type',         20, 10, NULL),
    ('occupation',          30, 20, NULL),
    ('contract_type',       50,  6, NULL),
    ('housing_type',        64,  6, NULL),
    ('walls_material',      90, 10, NULL),
    ('house_type',         100, 10, NULL),
    ('credit_active',      110, 10, NULL),
    ('credit_type',        120, 20, NULL),
    ('prev_contract_status',140, 10, NULL),
    ('reject_reason',      150, 20, NULL),
    ('goods_category',     170, 40, NULL);

CREATE TABLE stg.ref_src AS
SELECT 'education'::text AS category, name_education_type AS code FROM stg.app
UNION SELECT 'family_status',  name_family_status  FROM stg.app
UNION SELECT 'income_type',    name_income_type    FROM stg.app
UNION SELECT 'occupation',     occupation_type     FROM stg.app
UNION SELECT 'contract_type',  name_contract_type  FROM stg.app
UNION SELECT 'contract_type',  name_contract_type  FROM stg.prev WHERE name_contract_type <> 'XNA'
UNION SELECT 'housing_type',   name_housing_type   FROM stg.app
UNION SELECT 'walls_material', wallsmaterial_mode  FROM stg.app
UNION SELECT 'house_type',     housetype_mode      FROM stg.app
UNION SELECT 'credit_active',  credit_active       FROM stg.bureau
UNION SELECT 'credit_type',    credit_type         FROM stg.bureau
UNION SELECT 'prev_contract_status', name_contract_status FROM stg.prev
UNION SELECT 'reject_reason',  code_reject_reason  FROM stg.prev WHERE code_reject_reason NOT IN ('XAP', 'XNA')
UNION SELECT 'goods_category', name_goods_category FROM stg.prev WHERE name_goods_category <> 'XNA';

DELETE FROM stg.ref_src WHERE code IS NULL;

-- Контроль: каждая категория поместилась в свой блок идентификаторов
DO $$
DECLARE
    r record;
BEGIN
    FOR r IN SELECT s.category, count(*) AS n, b.size
               FROM stg.ref_src s JOIN stg.ref_block b USING (category)
              GROUP BY s.category, b.size
             HAVING count(*) > b.size
    LOOP
        RAISE EXCEPTION 'ref_dictionary: в категории % значений % (блок рассчитан на %); увеличьте size в stg.ref_block',
                        r.category, r.n, r.size;
    END LOOP;
END $$;

-- Синтетические категории: идентификаторы заданы явно (ref_id имеет тип
-- GENERATED ALWAYS, поэтому нужен OVERRIDING SYSTEM VALUE)
INSERT INTO ref_dictionary (ref_id, category, code, description) OVERRIDING SYSTEM VALUE VALUES
    (1,  'client_type',        'физлицо',             'Физическое лицо'),
    (2,  'client_type',        'ИП',                  'Индивидуальный предприниматель'),
    (60, 'loan_status',        'ожидает утверждения', 'Договор оформлен менеджером и ждёт утверждения андеррайтером'),
    (61, 'loan_status',        'действует',           'Договор утверждён, платежи вносятся по графику'),
    (62, 'loan_status',        'просрочен',           'По договору есть просроченные платежи'),
    (63, 'loan_status',        'закрыт',              'Кредит полностью погашен'),
    (71, 'collateral_type',    'недвижимость',        'Залог недвижимости'),
    (72, 'collateral_type',    'автомобиль',          'Залог автомобиля'),
    (73, 'collateral_type',    'депозит',             'Залог банковского депозита'),
    (74, 'collateral_type',    'оборудование',        'Залог оборудования'),
    (81, 'guarantor_relation', 'родственник',         'Поручитель приходится клиенту родственником'),
    (82, 'guarantor_relation', 'друг',                'Поручитель друг клиента'),
    (83, 'guarantor_relation', 'коллега',             'Поручитель коллега клиента по работе');

-- Категории датасета
INSERT INTO ref_dictionary (ref_id, category, code) OVERRIDING SYSTEM VALUE
SELECT b.base + row_number() OVER (PARTITION BY s.category
                                   ORDER BY COALESCE(s.code <> b.first_code, false),
                                            s.code COLLATE "C") - 1,
       s.category,
       s.code
FROM stg.ref_src s
JOIN stg.ref_block b USING (category)
ORDER BY 1;

-- Пояснения на русском для небольших категорий (остальные ведёт db_admin)
UPDATE ref_dictionary r
   SET description = d.descr
  FROM (VALUES
    ('education', 'Secondary / secondary special', 'Среднее специальное образование'),
    ('education', 'Higher education',              'Высшее образование'),
    ('education', 'Incomplete higher',             'Неоконченное высшее образование'),
    ('education', 'Lower secondary',               'Неполное среднее образование'),
    ('education', 'Academic degree',               'Учёная степень'),
    ('family_status', 'Married',                   'Женат / замужем'),
    ('family_status', 'Single / not married',      'Не состоит в браке'),
    ('family_status', 'Civil marriage',            'Гражданский брак'),
    ('family_status', 'Separated',                 'Живёт раздельно'),
    ('family_status', 'Widow',                     'Вдовец / вдова'),
    ('family_status', 'Unknown',                   'Не указано'),
    ('income_type', 'Working',                     'Работает по найму'),
    ('income_type', 'Commercial associate',        'Коммерческий партнёр'),
    ('income_type', 'Pensioner',                   'Пенсионер'),
    ('income_type', 'State servant',               'Госслужащий'),
    ('income_type', 'Unemployed',                  'Безработный'),
    ('income_type', 'Student',                     'Студент'),
    ('income_type', 'Businessman',                 'Предприниматель'),
    ('income_type', 'Maternity leave',             'В декретном отпуске'),
    ('contract_type', 'Cash loans',                'Кредит наличными'),
    ('contract_type', 'Consumer loans',            'Потребительский кредит (рассрочка на товар)'),
    ('contract_type', 'Revolving loans',           'Возобновляемый кредит (кредитная карта)'),
    ('housing_type', 'House / apartment',          'Дом или квартира'),
    ('housing_type', 'With parents',               'Живёт с родителями'),
    ('housing_type', 'Municipal apartment',        'Муниципальная квартира'),
    ('housing_type', 'Rented apartment',           'Съёмная квартира'),
    ('housing_type', 'Office apartment',           'Служебная квартира'),
    ('housing_type', 'Co-op apartment',            'Кооперативная квартира'),
    ('house_type', 'block of flats',               'Многоквартирный дом'),
    ('house_type', 'specific housing',             'Специализированное жильё'),
    ('house_type', 'terraced house',               'Таунхаус'),
    ('credit_active', 'Active',                    'Действующий кредит'),
    ('credit_active', 'Closed',                    'Закрытый кредит'),
    ('credit_active', 'Sold',                      'Кредит продан'),
    ('credit_active', 'Bad debt',                  'Безнадёжный долг'),
    ('prev_contract_status', 'Approved',           'Заявка одобрена'),
    ('prev_contract_status', 'Refused',            'Заявка отклонена'),
    ('prev_contract_status', 'Canceled',           'Заявка отменена'),
    ('prev_contract_status', 'Unused offer',       'Предложение не использовано')
  ) AS d(cat, code, descr)
 WHERE r.category = d.cat AND r.code = d.code;

-- ---------------------------------------------------------------------
-- 3.2. Заявки: очистка, даты, привязка к клиентам
-- application_date строится от опорной даты (docs/synthetic_data.md, п. 2):
-- 30-180 дней назад; для TARGET = 1 раньше (136-180 дней), чтобы просрочка
-- свыше 90 дней успела наступить к опорной дате.
-- ---------------------------------------------------------------------
CREATE TABLE stg.app_base AS
WITH s AS (
    SELECT a.sk_id_curr::numeric::int                       AS application_id,
           a.target::numeric::smallint                      AS target,
           a.name_contract_type,
           a.code_gender                                    AS gender,
           (a.flag_own_car = 'Y')                           AS own_car,
           (a.flag_own_realty = 'Y')                        AS own_realty,
           a.cnt_children::numeric::int                     AS cnt_children,
           a.amt_income_total::numeric(14,2)                AS amt_income_total,
           a.amt_credit::numeric(14,2)                      AS amt_credit,
           a.amt_annuity::numeric(12,2)                     AS amt_annuity,
           a.amt_goods_price::numeric(14,2)                 AS amt_goods_price,
           a.name_income_type,
           a.name_education_type,
           a.name_family_status,
           a.name_housing_type,
           a.occupation_type,
           a.region_population_relative::numeric(9,6)       AS region_population_relative,
           a.days_birth::numeric::int                       AS days_birth,
           a.cnt_fam_members::numeric::smallint             AS cnt_fam_members,
           a.region_rating_client::numeric::smallint        AS region_rating,
           a.ext_source_1::numeric(10,9)                    AS ext_source_1,
           a.ext_source_2::numeric(10,9)                    AS ext_source_2,
           a.ext_source_3::numeric(10,9)                    AS ext_source_3,
           a.amt_req_credit_bureau_year::numeric::smallint  AS bureau_enquiries_cnt,
           a.housetype_mode,
           a.wallsmaterial_mode,
           a.apartments_avg::numeric(6,4)                   AS apartments_avg,
           a.livingarea_avg::numeric(6,4)                   AS living_area_avg,
           a.totalarea_mode::numeric(6,4)                   AS total_area_mode,
           a.floorsmax_avg::numeric(6,4)                    AS floors_max_avg,
           a.elevators_avg::numeric(6,4)                    AS elevators_avg,
           a.years_build_avg::numeric(6,4)                  AS years_build_avg,
           CASE a.emergencystate_mode WHEN 'Yes' THEN true WHEN 'No' THEN false END AS emergency_state
      FROM stg.app a
     WHERE a.code_gender IN ('M', 'F')          -- строки с XNA отбрасываются
), d AS (
    SELECT s.*,
           (stg.ref_date() - CASE WHEN s.target = 1
                                  THEN 136 + floor(stg.h(s.application_id, 1) * 45)::int
                                  ELSE  30 + floor(stg.h(s.application_id, 1) * 151)::int
                             END)                                   AS application_date
      FROM s
)
SELECT d.*,
       EXTRACT(year FROM d.application_date + d.days_birth)::int    AS birth_year
  FROM d;

ALTER TABLE stg.app_base ADD PRIMARY KEY (application_id);
ANALYZE stg.app_base;

-- Прошлые заявки: только заявки наших клиентов, без заглушек
CREATE TABLE stg.prev_clean AS
SELECT p.sk_id_prev::numeric::int                                   AS prev_application_id,
       p.sk_id_curr::numeric::int                                   AS application_id,
       p.name_contract_type,
       p.name_contract_status,
       CASE WHEN p.name_contract_status = 'Refused'
             AND p.code_reject_reason NOT IN ('XAP', 'XNA')
            THEN p.code_reject_reason END                           AS reject_code,
       NULLIF(p.name_goods_category, 'XNA')                         AS goods_code,
       b.application_date + p.days_decision::numeric::int           AS decision_date,
       p.amt_application::numeric(14,2)                             AS amt_application,
       p.amt_credit::numeric(14,2)                                  AS amt_credit,
       p.amt_annuity::numeric(12,2)                                 AS amt_annuity,
       NULLIF(p.cnt_payment::numeric::int, 0)::smallint             AS cnt_payment
  FROM stg.prev p
  JOIN stg.app_base b ON b.application_id = p.sk_id_curr::numeric::int
 WHERE p.name_contract_type <> 'XNA';

ALTER TABLE stg.prev_clean ADD PRIMARY KEY (prev_application_id);
CREATE INDEX ON stg.prev_clean (application_id);
ANALYZE stg.prev_clean;

-- Правило распределения заявок по клиентам (docs/synthetic_data.md, п. 3):
-- заявки с одинаковым профилем (пол, год рождения, образование, семейное
-- положение, тип дохода, профессия, число детей, автомобиль, недвижимость)
-- делятся по порядку номеров на группы по 1, 2 или 3 заявки; одна группа
-- это один клиент. Размер группы задаётся хешем профиля.
CREATE TABLE stg.app_client AS
WITH k AS (
    SELECT b.application_id,
           concat_ws('|', b.gender, b.birth_year, b.name_education_type,
                     b.name_family_status, b.name_income_type,
                     COALESCE(b.occupation_type, '-'), b.cnt_children,
                     b.own_car, b.own_realty) AS pkey
      FROM stg.app_base b
), r AS (
    SELECT k.application_id, k.pkey,
           row_number() OVER (PARTITION BY k.pkey ORDER BY k.application_id) AS rn,
           CASE WHEN stg.h(hashtext(k.pkey), 2) < 0.60 THEN 1
                WHEN stg.h(hashtext(k.pkey), 2) < 0.90 THEN 2
                ELSE 3 END AS s
      FROM k
), g AS (
    SELECT r.application_id, r.pkey, (r.rn - 1) / r.s AS chunk
      FROM r
), f AS (
    SELECT g.pkey, g.chunk, min(g.application_id) AS first_app
      FROM g
     GROUP BY g.pkey, g.chunk
), n AS (
    SELECT f.pkey, f.chunk,
           row_number() OVER (ORDER BY f.first_app) AS client_id
      FROM f
)
SELECT g.application_id, n.client_id::int AS client_id
  FROM g JOIN n USING (pkey, chunk);

ALTER TABLE stg.app_client ADD PRIMARY KEY (application_id);
CREATE INDEX ON stg.app_client (client_id);
ANALYZE stg.app_client;

-- ---------------------------------------------------------------------
-- 3.3. Клиенты: профиль берётся из первой заявки группы
-- created_at: дата первого обращения клиента (первая заявка или решение по
-- прошлой заявке) минус 0-29 дней.
-- ---------------------------------------------------------------------
CREATE TABLE stg.client_calc AS
WITH rep AS (
    SELECT DISTINCT ON (ac.client_id)
           ac.client_id, b.gender, b.birth_year, b.name_education_type,
           b.name_family_status, b.name_income_type, b.occupation_type,
           b.cnt_children, b.own_car, b.own_realty
      FROM stg.app_client ac
      JOIN stg.app_base b ON b.application_id = ac.application_id
     ORDER BY ac.client_id, b.application_id
), agg AS (
    SELECT ac.client_id,
           min(b.application_date) AS first_app_date,
           max(b.amt_income_total) AS max_income,
           max(b.amt_credit)       AS max_loan
      FROM stg.app_client ac
      JOIN stg.app_base b ON b.application_id = ac.application_id
     GROUP BY ac.client_id
), prv AS (
    SELECT ac.client_id, min(pc.decision_date) AS first_decision
      FROM stg.prev_clean pc
      JOIN stg.app_client ac ON ac.application_id = pc.application_id
     GROUP BY ac.client_id
)
SELECT rep.*,
       agg.first_app_date, agg.max_income, agg.max_loan,
       LEAST(agg.first_app_date, COALESCE(prv.first_decision, agg.first_app_date))
         - floor(stg.h(rep.client_id, 15) * 30)::int AS created_at
  FROM rep
  JOIN agg USING (client_id)
  LEFT JOIN prv USING (client_id);

ALTER TABLE stg.client_calc ADD PRIMARY KEY (client_id);
ANALYZE stg.client_calc;

-- client_type: ИП для «Businessman» и для 30 % «Commercial associate»
INSERT INTO client (client_id, client_type_ref_id, gender, birth_year,
                    education_ref_id, family_status_ref_id, income_type_ref_id,
                    occupation_ref_id, cnt_children, own_car, own_realty, created_at)
OVERRIDING SYSTEM VALUE
SELECT c.client_id, ct.ref_id, c.gender, c.birth_year::smallint,
       ed.ref_id, fs.ref_id, inc.ref_id, oc.ref_id,
       c.cnt_children::smallint, c.own_car, c.own_realty, c.created_at
  FROM stg.client_calc c
  JOIN ref_dictionary ct  ON ct.category = 'client_type'
                         AND ct.code = CASE WHEN c.name_income_type = 'Businessman'
                                              OR (c.name_income_type = 'Commercial associate'
                                                  AND stg.h(c.client_id, 3) < 0.30)
                                            THEN 'ИП' ELSE 'физлицо' END
  JOIN ref_dictionary ed  ON ed.category  = 'education'     AND ed.code  = c.name_education_type
  JOIN ref_dictionary fs  ON fs.category  = 'family_status' AND fs.code  = c.name_family_status
  JOIN ref_dictionary inc ON inc.category = 'income_type'   AND inc.code = c.name_income_type
  LEFT JOIN ref_dictionary oc ON oc.category = 'occupation' AND oc.code  = c.occupation_type
 ORDER BY c.client_id;

-- ПДн клиентов: строки пула раздаются по полу, по порядку client_id
INSERT INTO client_personal (client_id, last_name, first_name, middle_name,
                             passport_no, phone, email, registration_address)
SELECT c.client_id, p.last_name, p.first_name, NULLIF(p.middle_name, ''),
       p.passport_no, p.phone, NULLIF(p.email, ''), p.registration_address
  FROM (SELECT cl.client_id, cl.gender,
               row_number() OVER (PARTITION BY cl.gender ORDER BY cl.client_id) AS rn
          FROM client cl) c
  JOIN (SELECT pp.*,
               row_number() OVER (PARTITION BY pp.gender ORDER BY pp.pool_id) AS rn
          FROM stg.person_pool pp) p
    ON p.gender = c.gender AND p.rn = c.rn
 ORDER BY c.client_id;

DO $$
DECLARE
    n_client   bigint;
    n_personal bigint;
BEGIN
    SELECT count(*) INTO n_client   FROM credit.client;
    SELECT count(*) INTO n_personal FROM credit.client_personal;
    IF n_personal <> n_client THEN
        RAISE EXCEPTION 'Пул ПДн мал: клиентов %, персональных записей %. Увеличьте --per-gender в generate_person_pool.py.',
                        n_client, n_personal;
    END IF;
END $$;

-- Выручка и прибыль за 2025 год. Выручка не меньше удвоенной суммы самого
-- крупного кредита клиента: так выполняется правило «кредит не больше 50 %
-- выручки» (fn_check_loan_vs_revenue) и для исторических договоров.
INSERT INTO client_financials (client_id, fiscal_year, revenue, net_profit)
SELECT x.client_id, 2025, x.revenue,
       ROUND(x.revenue * (-0.08 + 0.48 * stg.h(x.client_id, 19))::numeric, 2)
  FROM (SELECT c.client_id,
               GREATEST(
                   ROUND((GREATEST(c.max_income * (1.0 + 0.30 * stg.h(c.client_id, 17)),
                                   2.0 * c.max_loan * (1.0 + 0.20 * stg.h(c.client_id, 18))))::numeric, 2),
                   2 * c.max_loan) AS revenue
          FROM stg.client_calc c) x
 ORDER BY x.client_id;

-- ---------------------------------------------------------------------
-- 3.4. Заявки и жильё
-- ---------------------------------------------------------------------
INSERT INTO application (application_id, client_id, contract_type_ref_id,
                         application_date, amt_income_total, amt_credit,
                         amt_annuity, amt_goods_price, cnt_fam_members,
                         region_rating, region_population_relative,
                         ext_source_1, ext_source_2, ext_source_3,
                         bureau_enquiries_cnt, target)
SELECT b.application_id, ac.client_id, ct.ref_id, b.application_date,
       b.amt_income_total, b.amt_credit, b.amt_annuity, b.amt_goods_price,
       b.cnt_fam_members, b.region_rating, b.region_population_relative,
       b.ext_source_1, b.ext_source_2, b.ext_source_3,
       b.bureau_enquiries_cnt, b.target
  FROM stg.app_base b
  JOIN stg.app_client ac ON ac.application_id = b.application_id
  JOIN ref_dictionary ct ON ct.category = 'contract_type' AND ct.code = b.name_contract_type
 ORDER BY b.application_id;

INSERT INTO application_housing (application_id, housing_type_ref_id,
                                 walls_material_ref_id, house_type_ref_id,
                                 apartments_avg, living_area_avg, total_area_mode,
                                 floors_max_avg, elevators_avg, years_build_avg,
                                 emergency_state)
SELECT b.application_id, ht.ref_id, wm.ref_id, hu.ref_id,
       b.apartments_avg, b.living_area_avg, b.total_area_mode,
       b.floors_max_avg, b.elevators_avg, b.years_build_avg,
       b.emergency_state
  FROM stg.app_base b
  LEFT JOIN ref_dictionary ht ON ht.category = 'housing_type'   AND ht.code = b.name_housing_type
  LEFT JOIN ref_dictionary wm ON wm.category = 'walls_material' AND wm.code = b.wallsmaterial_mode
  LEFT JOIN ref_dictionary hu ON hu.category = 'house_type'     AND hu.code = b.housetype_mode
 ORDER BY b.application_id;

-- ---------------------------------------------------------------------
-- 3.5. Договоры и платежи по договорам (синтетика)
-- Договор есть у каждой заявки: загруженные строки application_train это
-- уже выданные кредиты. Новых (ожидающих утверждения) договоров в
-- начальных данных нет.
-- ---------------------------------------------------------------------
CREATE TABLE stg.contract_calc AS
SELECT row_number() OVER (ORDER BY b.application_id)::int          AS contract_id,
       b.application_id, b.target, b.name_contract_type,
       (b.application_date + (3 + floor(stg.h(b.application_id, 4) * 12)::int)) AS issue_date,
       b.amt_credit                                                 AS loan_amount,
       b.amt_goods_price,
       b.amt_annuity,
       ROUND((9.0 + 12.0 * (1.0 - COALESCE(b.ext_source_2, 0.5))
                  + 4.0 * stg.h(b.application_id, 5)
                  + CASE WHEN b.name_contract_type = 'Revolving loans' THEN 3.0 ELSE 0.0 END
             )::numeric, 2)::numeric(5,2)                           AS interest_rate,
       LEAST(84, GREATEST(6,
            COALESCE(ROUND(b.amt_credit / NULLIF(b.amt_annuity, 0)),
                     CASE WHEN b.name_contract_type = 'Revolving loans' THEN 12 ELSE 36 END)
       ))::smallint                                                 AS term_months
  FROM stg.app_base b;

ALTER TABLE stg.contract_calc ADD COLUMN instalment numeric(12,2);
UPDATE stg.contract_calc
   SET instalment = COALESCE(amt_annuity, ROUND(loan_amount / term_months * 1.10, 2));
ALTER TABLE stg.contract_calc ADD PRIMARY KEY (contract_id);
ANALYZE stg.contract_calc;

-- Платежи по договорам: ежемесячно от issue_date до опорной даты, пока
-- договор не погашен. TARGET = 0: платежи внесены вовремя (от -2 до +5 дней,
-- в 3 % случаев с задержкой до 40 дней). TARGET = 1: первый платёж либо
-- внесён с задержкой более 90 дней (35 %), либо не внесён, последующие не
-- внесены. Так просрочка свыше 90 дней по правилу fn_refresh_target есть
-- ровно у договоров с target = 1.
CREATE TABLE stg.pay_calc AS
SELECT x.contract_id,
       x.n                                                   AS instalment_number,
       x.due_date,
       x.instalment                                          AS amt_instalment,
       x.payment_date,
       CASE WHEN x.payment_date IS NOT NULL THEN x.instalment END AS amt_payment
  FROM (SELECT c.contract_id, n.n, c.instalment,
               (c.issue_date + make_interval(months => n.n))::date AS due_date,
               CASE
                 WHEN c.target = 0 THEN
                      LEAST((c.issue_date + make_interval(months => n.n))::date
                              + CASE WHEN stg.h(c.contract_id * 100 + n.n, 6) < 0.03
                                     THEN 6 + floor(stg.h(c.contract_id * 100 + n.n, 7) * 35)::int
                                     ELSE floor(stg.h(c.contract_id * 100 + n.n, 7) * 8)::int - 2
                                END,
                            stg.ref_date())
                 WHEN n.n = 1 AND stg.h(c.contract_id, 16) < 0.35 THEN
                      LEAST((c.issue_date + make_interval(months => n.n))::date
                              + 91 + floor(stg.h(c.contract_id * 100 + n.n, 7) * 30)::int,
                            stg.ref_date())
                 ELSE NULL
               END AS payment_date
          FROM stg.contract_calc c
         CROSS JOIN LATERAL generate_series(1, LEAST(c.term_months::int, 7)) AS n(n)
         WHERE (c.issue_date + make_interval(months => n.n))::date <= stg.ref_date()
           AND (n.n - 1) * c.instalment < c.loan_amount
       ) x;

CREATE INDEX ON stg.pay_calc (contract_id);
ANALYZE stg.pay_calc;

-- Статус и остаток: остаток = сумма кредита минус внесённые платежи (как
-- в fn_register_payment); погашенный договор закрыт, договор с target = 1
-- просрочен, остальные действуют.
CREATE TABLE stg.contract_final AS
SELECT c.*,
       COALESCE(p.paid, 0) AS paid,
       CASE WHEN COALESCE(p.paid, 0) >= c.loan_amount THEN 'закрыт'
            WHEN c.target = 1                         THEN 'просрочен'
            ELSE 'действует' END AS status_code
  FROM stg.contract_calc c
  LEFT JOIN (SELECT contract_id, sum(amt_payment) AS paid
               FROM stg.pay_calc GROUP BY contract_id) p USING (contract_id);

ALTER TABLE stg.contract_final ADD PRIMARY KEY (contract_id);

INSERT INTO loan_contract (contract_id, application_id, contract_number,
                           issue_date, loan_amount, interest_rate, term_months,
                           outstanding_amount, status_ref_id)
OVERRIDING SYSTEM VALUE
SELECT f.contract_id, f.application_id,
       'LC-2026-' || lpad(f.contract_id::text, 6, '0'),
       f.issue_date, f.loan_amount, f.interest_rate, f.term_months,
       GREATEST(f.loan_amount - f.paid, 0),
       s.ref_id
  FROM stg.contract_final f
  JOIN ref_dictionary s ON s.category = 'loan_status' AND s.code = f.status_code
 ORDER BY f.contract_id;

INSERT INTO installments_payments (contract_id, instalment_version, instalment_number,
                                   due_date, payment_date, amt_instalment, amt_payment)
SELECT p.contract_id, 1, p.instalment_number, p.due_date, p.payment_date,
       p.amt_instalment, p.amt_payment
  FROM stg.pay_calc p
 ORDER BY p.contract_id, p.instalment_number;

-- ---------------------------------------------------------------------
-- 3.6. Залог (синтетика)
-- Залог есть примерно у 25 % договоров на сумму до 500 тыс., у 45 % более
-- крупных и у 3 % возобновляемых; у 10 % из них два предмета залога.
-- Оценка: от 60 % до 160 % AMT_GOODS_PRICE (при пропуске от суммы кредита),
-- поэтому часть договоров попадает в выборку «обеспечение < 80 %» (Q2).
-- ---------------------------------------------------------------------
INSERT INTO collateral (contract_id, collateral_type_ref_id, appraised_value, appraisal_date)
SELECT c.contract_id, t.ref_id,
       ROUND((COALESCE(c.amt_goods_price, c.loan_amount)
              * (0.60 + 1.00 * stg.h(c.contract_id * 10 + k.k, 9)))::numeric, 2),
       c.issue_date - (1 + floor(stg.h(c.contract_id * 10 + k.k, 10) * 10)::int)
  FROM stg.contract_calc c
 CROSS JOIN LATERAL generate_series(1, 2) AS k(k)
  JOIN ref_dictionary t
    ON t.category = 'collateral_type'
   AND t.code = CASE WHEN stg.h(c.contract_id * 10 + k.k, 12) < 0.20 THEN 'недвижимость'
                     WHEN stg.h(c.contract_id * 10 + k.k, 12) < 0.60 THEN 'автомобиль'
                     WHEN stg.h(c.contract_id * 10 + k.k, 12) < 0.75 THEN 'депозит'
                     ELSE 'оборудование' END
 WHERE stg.h(c.contract_id, 8) < CASE WHEN c.name_contract_type = 'Revolving loans' THEN 0.03
                                      WHEN c.loan_amount > 500000 THEN 0.45
                                      ELSE 0.25 END
   AND (k.k = 1 OR stg.h(c.contract_id, 11) < 0.10)
 ORDER BY c.contract_id, k.k;

-- ---------------------------------------------------------------------
-- 3.7. Поручители (синтетика)
-- Поручитель есть у 8 % договоров до 600 тыс. и у 25 % более крупных.
-- Данные берутся из пула ПДн после строк, выданных клиентам того же пола.
-- ---------------------------------------------------------------------
CREATE TABLE stg.guar_calc AS
SELECT c.contract_id,
       CASE WHEN stg.h(c.contract_id, 14) < 0.5 THEN 'M' ELSE 'F' END AS gender,
       CASE WHEN stg.h(c.contract_id, 20) < 0.60 THEN 'родственник'
            WHEN stg.h(c.contract_id, 20) < 0.85 THEN 'друг'
            ELSE 'коллега' END AS relation
  FROM stg.contract_calc c
 WHERE stg.h(c.contract_id, 13) < CASE WHEN c.loan_amount > 600000 THEN 0.25 ELSE 0.08 END;

INSERT INTO guarantor (contract_id, last_name, first_name, middle_name,
                       passport_no, phone, relation_ref_id)
SELECT g.contract_id, p.last_name, p.first_name, NULLIF(p.middle_name, ''),
       p.passport_no, p.phone, r.ref_id
  FROM (SELECT gc.*,
               row_number() OVER (PARTITION BY gc.gender ORDER BY gc.contract_id) AS rn
          FROM stg.guar_calc gc) g
  JOIN (SELECT cl.gender, count(*) AS n FROM client cl GROUP BY cl.gender) nc
    ON nc.gender = g.gender
  JOIN (SELECT pp.*,
               row_number() OVER (PARTITION BY pp.gender ORDER BY pp.pool_id) AS rn
          FROM stg.person_pool pp) p
    ON p.gender = g.gender AND p.rn = nc.n + g.rn
  JOIN ref_dictionary r ON r.category = 'guarantor_relation' AND r.code = g.relation
 ORDER BY g.contract_id;

DO $$
DECLARE
    n_need bigint;
    n_have bigint;
BEGIN
    SELECT count(*) INTO n_need FROM stg.guar_calc;
    SELECT count(*) INTO n_have FROM credit.guarantor;
    IF n_have <> n_need THEN
        RAISE EXCEPTION 'Пул ПДн мал для поручителей: нужно %, создано %. Увеличьте --per-gender в generate_person_pool.py.',
                        n_need, n_have;
    END IF;
END $$;

-- ---------------------------------------------------------------------
-- 3.8. Кредитная история: прошлые заявки, бюро, платежи по прошлым кредитам
-- ---------------------------------------------------------------------
INSERT INTO previous_application (prev_application_id, client_id, contract_type_ref_id,
                                  status_ref_id, reject_reason_ref_id, goods_category_ref_id,
                                  decision_date, amt_application, amt_credit,
                                  amt_annuity, cnt_payment)
SELECT pc.prev_application_id, ac.client_id, ct.ref_id, st.ref_id, rr.ref_id, gc.ref_id,
       pc.decision_date, pc.amt_application, pc.amt_credit, pc.amt_annuity, pc.cnt_payment
  FROM stg.prev_clean pc
  JOIN stg.app_client ac ON ac.application_id = pc.application_id
  JOIN ref_dictionary ct ON ct.category = 'contract_type'         AND ct.code = pc.name_contract_type
  JOIN ref_dictionary st ON st.category = 'prev_contract_status'  AND st.code = pc.name_contract_status
  LEFT JOIN ref_dictionary rr ON rr.category = 'reject_reason'    AND rr.code = pc.reject_code
  LEFT JOIN ref_dictionary gc ON gc.category = 'goods_category'   AND gc.code = pc.goods_code
 ORDER BY pc.prev_application_id;

-- Бюро: отрицательные суммы (переплата) заменяются нулём, чтобы выполнялись CHECK
INSERT INTO bureau (bureau_id, client_id, credit_active_ref_id, credit_type_ref_id,
                    date_open, date_end_planned, amt_credit_sum, amt_credit_sum_debt,
                    amt_credit_sum_overdue, credit_day_overdue, cnt_credit_prolong)
SELECT x.bureau_id, ac.client_id, ca.ref_id, ct.ref_id,
       b.application_date + x.days_credit,
       CASE WHEN x.days_enddate IS NOT NULL THEN b.application_date + x.days_enddate END,
       CASE WHEN x.sum_credit  < 0 THEN 0 ELSE x.sum_credit  END,
       CASE WHEN x.sum_debt    < 0 THEN 0 ELSE x.sum_debt    END,
       CASE WHEN x.sum_overdue < 0 THEN 0 ELSE x.sum_overdue END,
       GREATEST(x.day_overdue, 0),
       GREATEST(x.prolong, 0)
  FROM (SELECT v.sk_id_bureau::numeric::int                  AS bureau_id,
               v.sk_id_curr::numeric::int                    AS application_id,
               v.credit_active, v.credit_type,
               v.days_credit::numeric::int                   AS days_credit,
               v.days_credit_enddate::numeric::int           AS days_enddate,
               v.amt_credit_sum::numeric(14,2)               AS sum_credit,
               v.amt_credit_sum_debt::numeric(14,2)          AS sum_debt,
               v.amt_credit_sum_overdue::numeric(14,2)       AS sum_overdue,
               v.credit_day_overdue::numeric::int            AS day_overdue,
               v.cnt_credit_prolong::numeric::smallint       AS prolong
          FROM stg.bureau v) x
  JOIN stg.app_base   b  ON b.application_id  = x.application_id
  JOIN stg.app_client ac ON ac.application_id = x.application_id
  JOIN ref_dictionary ca ON ca.category = 'credit_active' AND ca.code = x.credit_active
  JOIN ref_dictionary ct ON ct.category = 'credit_type'   AND ct.code = x.credit_type
 ORDER BY x.bureau_id;

-- Платежи по прошлым кредитам: подвыборка по номеру прошлой заявки
-- (SK_ID_PREV кратен 10, около 10 % кредитов), но каждый выбранный кредит
-- берётся с полной историей платежей.
INSERT INTO installments_payments (prev_application_id, instalment_version, instalment_number,
                                   due_date, payment_date, amt_instalment, amt_payment)
SELECT i.sk_id_prev,
       i.num_instalment_version::smallint,
       i.num_instalment_number::smallint,
       b.application_date + i.days_instalment::int,
       CASE WHEN i.days_entry_payment IS NOT NULL
            THEN b.application_date + i.days_entry_payment::int END,
       i.amt_instalment::numeric(12,2),
       i.amt_payment::numeric(12,2)
  FROM stg.inst_raw i
  JOIN stg.app_base b          ON b.application_id = i.sk_id_curr
  JOIN previous_application pa ON pa.prev_application_id = i.sk_id_prev
 WHERE i.sk_id_prev % 10 = 0
 ORDER BY i.sk_id_prev, i.num_instalment_number, i.num_instalment_version;

-- ---------------------------------------------------------------------
-- 3.9. Последовательности: после явных идентификаторов продолжают с MAX
-- ---------------------------------------------------------------------
SELECT setval(pg_get_serial_sequence('credit.ref_dictionary', 'ref_id'),
              (SELECT max(ref_id) FROM credit.ref_dictionary)),
       setval(pg_get_serial_sequence('credit.client', 'client_id'),
              (SELECT max(client_id) FROM credit.client)),
       setval(pg_get_serial_sequence('credit.application', 'application_id'),
              (SELECT max(application_id) FROM credit.application)),
       setval(pg_get_serial_sequence('credit.loan_contract', 'contract_id'),
              (SELECT max(contract_id) FROM credit.loan_contract));

-- ---------------------------------------------------------------------
-- 3.10. Проверки согласованности (при нарушении транзакция откатывается)
-- ---------------------------------------------------------------------
DO $$
DECLARE
    n bigint;
    total bigint;
BEGIN
    -- у каждой заявки один договор
    SELECT count(*) INTO n
      FROM credit.application a
      LEFT JOIN credit.loan_contract lc ON lc.application_id = a.application_id
     WHERE lc.contract_id IS NULL;
    IF n <> 0 THEN
        RAISE EXCEPTION 'Проверка: заявок без договора %', n;
    END IF;

    -- кредит не больше 50 %% выручки за 2025 год (правило триггера)
    SELECT count(*) INTO n
      FROM credit.loan_contract lc
      JOIN credit.application a ON a.application_id = lc.application_id
      JOIN credit.client_financials f ON f.client_id = a.client_id AND f.fiscal_year = 2025
     WHERE lc.loan_amount > f.revenue * 0.5;
    IF n <> 0 THEN
        RAISE EXCEPTION 'Проверка: договоров с суммой больше 50 %% выручки: %', n;
    END IF;

    -- target = 1 только у договоров с просрочкой более 90 дней на опорную дату
    SELECT count(*) INTO n
      FROM credit.application a
      JOIN credit.loan_contract lc ON lc.application_id = a.application_id
     WHERE a.target = 1
       AND NOT EXISTS (SELECT 1 FROM credit.installments_payments p
                        WHERE p.contract_id = lc.contract_id
                          AND COALESCE(p.payment_date, stg.ref_date()) - p.due_date > 90);
    IF n <> 0 THEN
        RAISE EXCEPTION 'Проверка: договоров с target = 1 без просрочки более 90 дней: %', n;
    END IF;

    SELECT count(*) INTO n
      FROM credit.application a
      JOIN credit.loan_contract lc ON lc.application_id = a.application_id
     WHERE a.target = 0
       AND EXISTS (SELECT 1 FROM credit.installments_payments p
                    WHERE p.contract_id = lc.contract_id
                      AND COALESCE(p.payment_date, stg.ref_date()) - p.due_date > 90);
    IF n <> 0 THEN
        RAISE EXCEPTION 'Проверка: договоров с target = 0 и просрочкой более 90 дней: %', n;
    END IF;

    -- требование задания: не менее 1 млн строк
    SELECT (SELECT count(*) FROM credit.installments_payments)
         + (SELECT count(*) FROM credit.previous_application)
         + (SELECT count(*) FROM credit.bureau)
         + (SELECT count(*) FROM credit.application) INTO total;
    IF total < 1000000 THEN
        RAISE EXCEPTION 'Проверка: в основных таблицах меньше 1 млн строк (%)', total;
    END IF;
END $$;

COMMIT;

-- =====================================================================
-- 4. Завершение: статистика планировщика, отчёт, удаление stg
-- =====================================================================
\echo '== Итоги загрузки'
ANALYZE;

SELECT 'ref_dictionary' AS table_name, count(*) AS row_count FROM credit.ref_dictionary
UNION ALL SELECT 'client',                count(*) FROM credit.client
UNION ALL SELECT 'client_personal',       count(*) FROM credit.client_personal
UNION ALL SELECT 'client_financials',     count(*) FROM credit.client_financials
UNION ALL SELECT 'application',           count(*) FROM credit.application
UNION ALL SELECT 'application_housing',   count(*) FROM credit.application_housing
UNION ALL SELECT 'loan_contract',         count(*) FROM credit.loan_contract
UNION ALL SELECT 'collateral',            count(*) FROM credit.collateral
UNION ALL SELECT 'guarantor',             count(*) FROM credit.guarantor
UNION ALL SELECT 'previous_application',  count(*) FROM credit.previous_application
UNION ALL SELECT 'bureau',                count(*) FROM credit.bureau
UNION ALL SELECT 'installments_payments', count(*) FROM credit.installments_payments
UNION ALL SELECT 'audit_log (должен быть 0)', count(*) FROM credit.audit_log;

SELECT r.code AS loan_status, count(*) AS contracts_cnt
  FROM credit.loan_contract lc
  JOIN credit.ref_dictionary r ON r.ref_id = lc.status_ref_id
 GROUP BY r.code ORDER BY contracts_cnt DESC;

SELECT round(100.0 * avg(target), 2) AS target_pct FROM credit.application;

DROP SCHEMA stg CASCADE;
\echo '== seed.sql завершён. Дальше: triggers_functions.sql, roles.sql, queries.sql'
