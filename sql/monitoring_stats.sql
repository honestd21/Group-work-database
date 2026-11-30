-- =====================================================================
-- monitoring_stats.sql: статистика использования таблиц и запросов (этап 4)
-- СУБД: PostgreSQL 16+, база credit_db, схема credit
--
-- Запросы читает администратор БД: у него роль pg_monitor
-- (pg_read_all_stats и pg_stat_scan_tables), прямого доступа к данным
-- таблиц нет (db_roles.md, п. 5.2). Все запросы читают только системные
-- представления и функции размеров, которым доступ к самим таблицам не нужен.
--
-- Расширения:
--   pg_stat_statements  обязательное: статистика по выполненным запросам
--                       (число вызовов, время, блоки, строки);
--   pgstattuple         необязательное: точная оценка «раздутия» таблиц
--                       и индексов (п. 9).
--
-- Подготовка (один раз, под суперпользователем):
--   1) postgresql.conf (нужен перезапуск сервера):
--        shared_preload_libraries = 'pg_stat_statements'
--        pg_stat_statements.track = all
--        track_io_timing = on
--   2) CREATE EXTENSION IF NOT EXISTS pg_stat_statements SCHEMA public;
--      CREATE EXTENSION IF NOT EXISTS pgstattuple SCHEMA public;
-- Расширение ставится в схему public, чтобы не попасть в схему credit,
-- которая стоит первой в search_path; поэтому представление ниже
-- вызывается как public.pg_stat_statements.
--
-- Статистика накапливается с момента последнего сброса. Перед замерами
-- этапа 7 (EXPLAIN ANALYZE до и после индексов) её сбрасывают:
--   SELECT public.pg_stat_statements_reset();
-- =====================================================================

SET search_path = credit;

-- =====================================================================
-- Часть 1. Запросы: частые и ресурсоёмкие (pg_stat_statements)
-- =====================================================================

-- 1. Самые частые запросы: что система выполняет чаще всего.
SELECT s.queryid,
       s.calls,
       round(s.total_exec_time::numeric, 1)  AS total_ms,
       round(s.mean_exec_time::numeric, 2)   AS mean_ms,
       s.rows,
       left(regexp_replace(s.query, '\s+', ' ', 'g'), 120) AS query_text
FROM public.pg_stat_statements s
JOIN pg_database d ON d.oid = s.dbid
WHERE d.datname = current_database()
ORDER BY s.calls DESC
LIMIT 10;

-- 2. Самые ресурсоёмкие по суммарному времени: на что уходит больше всего
--    процессорного времени сервера (частые и средние по длительности запросы
--    часто важнее одного редкого тяжёлого).
SELECT s.queryid,
       s.calls,
       round(s.total_exec_time::numeric, 1)  AS total_ms,
       round(s.mean_exec_time::numeric, 2)   AS mean_ms,
       round(s.max_exec_time::numeric, 1)    AS max_ms,
       round((100 * s.total_exec_time
              / sum(s.total_exec_time) OVER ())::numeric, 1) AS pct_of_all_time,
       left(regexp_replace(s.query, '\s+', ' ', 'g'), 120) AS query_text
FROM public.pg_stat_statements s
JOIN pg_database d ON d.oid = s.dbid
WHERE d.datname = current_database()
ORDER BY s.total_exec_time DESC
LIMIT 10;

-- 3. Самые тяжёлые по диску: запросы, читающие больше всего блоков с диска
--    (shared_blks_read) и пишущие временные файлы (temp_blks_written:
--    сортировка или хеш-соединение не поместились в work_mem).
SELECT s.queryid,
       s.calls,
       s.shared_blks_read,
       s.shared_blks_hit,
       s.temp_blks_written,
       round(100.0 * s.shared_blks_hit
             / NULLIF(s.shared_blks_hit + s.shared_blks_read, 0), 1) AS cache_hit_pct,
       left(regexp_replace(s.query, '\s+', ' ', 'g'), 120) AS query_text
FROM public.pg_stat_statements s
JOIN pg_database d ON d.oid = s.dbid
WHERE d.datname = current_database()
ORDER BY s.shared_blks_read + s.temp_blks_written DESC
LIMIT 10;

-- 4. Запросы к основным таблицам схемы credit с самым большим временем одного вызова:
--    кандидаты на EXPLAIN ANALYZE и индексы (этап 7).
SELECT s.queryid,
       s.calls,
       round(s.mean_exec_time::numeric, 2)   AS mean_ms,
       round(s.stddev_exec_time::numeric, 2) AS stddev_ms,
       s.rows / NULLIF(s.calls, 0)           AS rows_per_call,
       left(regexp_replace(s.query, '\s+', ' ', 'g'), 120) AS query_text
FROM public.pg_stat_statements s
JOIN pg_database d ON d.oid = s.dbid
WHERE d.datname = current_database()
  AND s.calls >= 1
  AND s.query ~* '\m(application|loan_contract|installments_payments|bureau|client_financials|collateral)\M'
ORDER BY s.mean_exec_time DESC
LIMIT 10;

-- =====================================================================
-- Часть 2. Таблицы: использование и размер
-- =====================================================================

-- 5. Использование таблиц: полные сканирования против индексных, объём
--    изменений и «мёртвые» строки. Много seq_scan на большой таблице и
--    мало idx_scan: признак отсутствующего или не подходящего индекса.
SELECT t.relname                                   AS table_name,
       t.n_live_tup,
       t.n_dead_tup,
       t.seq_scan,
       t.idx_scan,
       round(100.0 * t.idx_scan / NULLIF(t.seq_scan + t.idx_scan, 0), 1) AS idx_scan_pct,
       t.n_tup_ins,
       t.n_tup_upd,
       t.n_tup_del,
       t.last_autovacuum,
       t.last_autoanalyze
FROM pg_stat_user_tables t
WHERE t.schemaname = 'credit'
ORDER BY t.seq_scan + COALESCE(t.idx_scan, 0) DESC;

-- 6. Размер на диске: таблица, индексы и TOAST по каждой таблице схемы.
--    Основной объём ожидается у installments_payments, bureau,
--    previous_application и application.
SELECT c.relname                                         AS table_name,
       pg_size_pretty(pg_table_size(c.oid))              AS table_size,
       pg_size_pretty(pg_indexes_size(c.oid))            AS indexes_size,
       pg_size_pretty(pg_total_relation_size(c.oid))     AS total_size,
       round(100.0 * pg_indexes_size(c.oid)
             / NULLIF(pg_total_relation_size(c.oid), 0), 1) AS indexes_pct
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'credit'
  AND c.relkind IN ('r', 'm')
ORDER BY pg_total_relation_size(c.oid) DESC;

-- 7. Попадание в кеш по таблицам: доля блоков, прочитанных из памяти,
--    а не с диска. Для основных таблиц ожидается больше 95 % после прогрева.
SELECT io.relname                                  AS table_name,
       io.heap_blks_read,
       io.heap_blks_hit,
       round(100.0 * io.heap_blks_hit
             / NULLIF(io.heap_blks_hit + io.heap_blks_read, 0), 1) AS heap_cache_hit_pct,
       io.idx_blks_read,
       io.idx_blks_hit
FROM pg_statio_user_tables io
WHERE io.schemaname = 'credit'
ORDER BY io.heap_blks_read DESC;

-- =====================================================================
-- Часть 3. Индексы: использование и размер
-- =====================================================================

-- 8. Использование индексов: сколько раз индекс применялся и сколько места
--    занимает. Индекс с idx_scan = 0 после длительной работы либо лишний,
--    либо запросы под него не написаны (первичные и уникальные индексы
--    обеспечивают ограничения и в «лишние» не попадают).
SELECT i.relname                                   AS table_name,
       i.indexrelname                              AS index_name,
       i.idx_scan,
       i.idx_tup_read,
       i.idx_tup_fetch,
       pg_size_pretty(pg_relation_size(i.indexrelid)) AS index_size
FROM pg_stat_user_indexes i
WHERE i.schemaname = 'credit'
ORDER BY i.idx_scan, pg_relation_size(i.indexrelid) DESC;

-- 8a. Только неиспользуемые индексы, не связанные с ограничениями.
SELECT i.relname                                   AS table_name,
       i.indexrelname                              AS index_name,
       pg_size_pretty(pg_relation_size(i.indexrelid)) AS index_size
FROM pg_stat_user_indexes i
JOIN pg_index x ON x.indexrelid = i.indexrelid
WHERE i.schemaname = 'credit'
  AND i.idx_scan = 0
  AND NOT x.indisunique
  AND NOT x.indisprimary
ORDER BY pg_relation_size(i.indexrelid) DESC;

-- =====================================================================
-- Часть 4. «Раздутие» таблиц (pgstattuple, необязательно)
-- Читает всю таблицу, поэтому выполняется вне пиковой нагрузки.
-- =====================================================================

-- 9. Доля мёртвых строк и свободного места в самых больших таблицах.
SELECT 'installments_payments' AS table_name, t.table_len, t.dead_tuple_percent, t.free_percent
FROM public.pgstattuple('credit.installments_payments') t
UNION ALL
SELECT 'bureau', t.table_len, t.dead_tuple_percent, t.free_percent
FROM public.pgstattuple('credit.bureau') t
UNION ALL
SELECT 'application', t.table_len, t.dead_tuple_percent, t.free_percent
FROM public.pgstattuple('credit.application') t;

-- =====================================================================
-- Часть 5. Текущая нагрузка
-- =====================================================================

-- 10. Активные запросы и блокировки в данный момент (долгие запросы,
--     ожидания): общий взгляд на то, что мешает работе.
SELECT a.pid,
       a.usename,
       a.state,
       a.wait_event_type,
       a.wait_event,
       now() - a.query_start                       AS running_for,
       left(regexp_replace(a.query, '\s+', ' ', 'g'), 100) AS query_text
FROM pg_stat_activity a
WHERE a.datname = current_database()
  AND a.pid <> pg_backend_pid()
  AND a.state <> 'idle'
ORDER BY a.query_start;
