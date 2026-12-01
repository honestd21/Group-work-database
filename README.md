# Проект по базам данных: потребительское кредитование (Home Credit)

Групповая работа по дисциплине «Базы данных». Проектирование и реализация БД на PostgreSQL по датасету Home Credit Default Risk: от карты данных и нормализации до физической реализации, аналитических запросов и программного доступа.

**Состав группы:**

| Роль | ФИО |
|------|-----|
| Аналитик | Чесноков Данила|
| Администратор | Семенов Роман |
| Разработчик | Мосиенко Даниил |

---

## 1. Датасет (этап 0)

**Название:** Home Credit Default Risk.
**Источник:** Kaggle, https://www.kaggle.com/c/home-credit-default-risk (для скачивания нужна учётная запись Kaggle и принятие правил соревнования).
**Предметная область:** потребительское кредитование и кредитный скоринг. Датасет описывает заявки на кредиты, кредитную историю клиентов (внутреннюю и из кредитных бюро) и платежи по прошлым кредитам.

**Объём.** В сумме датасет содержит более 50 млн строк (требование задания: не менее миллиона):

| Файл | Содержание | Строк (примерно) |
|------|------------|------------------|
| `application_train.csv` | текущие заявки с целевой переменной `TARGET` | 307 тыс. |
| `application_test.csv` | текущие заявки без `TARGET` | 49 тыс. |
| `bureau.csv` | кредиты клиентов в других организациях | 1,7 млн |
| `bureau_balance.csv` | ежемесячные статусы кредитов бюро | 27 млн |
| `previous_application.csv` | прошлые заявки клиентов в Home Credit | 1,7 млн |
| `POS_CASH_balance.csv` | ежемесячные балансы POS и cash кредитов | 10 млн |
| `credit_card_balance.csv` | ежемесячные балансы кредитных карт | 3,8 млн |
| `installments_payments.csv` | платежи по прошлым кредитам | 13,6 млн |
| `HomeCredit_columns_description.csv` | описание столбцов (кодировка `latin-1`) | |

**Какие файлы используются в проекте.** `application_train`, `previous_application`, `bureau`, `installments_payments` (подвыборка). Остальные файлы (`bureau_balance`, `POS_CASH_balance`, `credit_card_balance`, `application_test`) в схему не входят, чтобы удержать объём проекта.

**Синтетические данные.** В датасете нет выручки и прибыли клиентов, договоров, залога, поручителей, персональных данных и платежей по текущим договорам, поэтому они генерируются отдельно (Faker, формулы от реальных полей). Правила и seed: `docs/synthetic_data.md`.

---

## 2. Как получить данные

Полные CSV в репозиторий не входят (размер около 2,7 ГБ, GitHub не принимает файлы больше 100 МБ).

1. Скачать архив с Kaggle (ссылка выше).
2. Распаковать CSV в папку `data/raw/` (она в `.gitignore`).
3. Для проверки структуры в репозитории лежат сэмплы по 5 строк: `data/samples/`.

---

## 3. Структура репозитория

```
/
├── data/
│   ├── raw/                      # исходные CSV (локально, не в git)
│   │   └── .gitkeep              # пустой файл, чтобы папка попала в git
│   └── samples/                  # маленькие сэмплы для просмотра структуры
├── docs/
│   ├── analysis/
│   │   ├── tables_overview.md    # таблицы, типы, индексы, нормализация
│   │   ├── data_classification.md # классификация данных: ПДн, коммерческая тайна, открытые
│   │   ├── domain_description.md # описание предметной области
│   │   ├── data_map.md           # карта данных
│   │   ├── access_matrix.md      # роли и матрица доступа
│   │   ├── data_protection.md    # обезличивание, журналирование, шифрование, копии, сроки
│   │   ├── db_roles.md           # проект ролей PostgreSQL, права, функции, эскиз roles.sql
│   │   └── data_flow.png         # схема потоков данных
│   ├── diagrams/
│   │   └── er_diagram.png        # ER-диаграмма
│   └── synthetic_data.md         # правила генерации синтетики, seed
├── sql/
│   ├── schema.sql                # DDL: таблицы, ограничения, индексы
│   ├── seed.sql                  # тестовые данные (или генерация на Python)
│   ├── queries.sql               # аналитические запросы
│   ├── triggers_functions.sql    # функции, процедуры, триггеры
│   └── roles.sql                 # роли, GRANT/REVOKE
├── python/
│   └── db_access.py              # подключение к БД и выгрузка в pandas
├── .gitignore                    # что не попадает в git: исходные CSV, секреты, служебные файлы
├── README.md
└── report.pdf                    # пояснительная записка
```

---

## 4. Схема БД

13 таблиц, 5 групп:

| Группа | Таблицы |
|--------|---------|
| Клиент | `client`, `client_personal`, `client_financials` |
| Заявка и договор | `application`, `application_housing`, `loan_contract`, `collateral`, `guarantor` |
| Кредитная история | `previous_application`, `bureau` |
| Платежи | `installments_payments` |
| Служебные | `audit_log`, `ref_dictionary` (единый справочник категорий) |

Основные решения:
- Персональные данные (ФИО, паспорт, контакты, адрес) вынесены в отдельные таблицы `client_personal` и `guarantor` для разграничения доступа по 152-ФЗ.
- Категориальные значения (образование, семейное положение, тип договора и др.) хранятся в `ref_dictionary`.
- `installments_payments` хранит платежи и по прошлым кредитам (`prev_application_id`, данные датасета), и по текущим договорам (`contract_id`, синтетика); `CHECK` гарантирует ровно одну привязку.
- Все таблицы находятся в схеме `credit` (PostgreSQL 16+).
- Нормализация доведена до 3НФ. Подробно: `docs/analysis/tables_overview.md`.

ER-диаграмма: `docs/diagrams/er_diagram.png`.

---

## 5. Как развернуть проект

**Требования:** PostgreSQL 16+, Python 3.10+.

1. **Создать базу данных:**
   ```bash
   createdb -U postgres credit_db
   ```

2. **Накатить схему (таблицы, ограничения, индексы):**
   ```bash
   psql -U postgres -d credit_db -f sql/schema.sql
   ```

3. **Установить зависимости Python и загрузить данные:**
   Распаковать исходные CSV-файлы датасета Home Credit Default Risk в `data/raw/` (см. раздел 2), затем выполнить:
   ```bash
   pip install "psycopg[binary]" sqlalchemy pandas python-dotenv
   python python/load_kaggle.py
   ```
   *(Альтернативно для тестовой выборки можно использовать `psql -U postgres -d credit_db -f sql/seed.sql`.)*

4. **Развернуть серверный код, роли и витрину строго в указанном порядке:**
   ```bash
   psql -U postgres -d credit_db -f sql/triggers_functions.sql
   psql -U postgres -d credit_db -f sql/roles.sql
   psql -U postgres -d credit_db -f sql/queries.sql
   ```
   > **Для Windows (PowerShell):** перед запуском `psql` задайте кодировку `$env:PGCLIENTENCODING="UTF8"`. При запуске `sql/queries.sql` можно добавить флаг `-P pager=off`, чтобы не листать вывод вручную.

5. **Настроить подключение для Python:**
   Создать файл `.env` в корне репозитория (не попадает в git):
   ```env
   DB_HOST=localhost
   DB_PORT=5432
   DB_NAME=credit_db
   DB_USER=postgres
   DB_PASSWORD=postgres
   DB_SCHEMA=credit
   ```

6. **Проверить развёртывание и работу Python-модуля:**
   ```bash
   python python/db_access.py
   ```
   Основные команды проверки:
   ```bash
   python python/db_access.py borrower 1 --anon   # параметризованный SELECT
   python python/db_access.py injection-demo      # защита от SQL-инъекций
   python python/db_access.py tx-demo             # транзакции и откат (dry run)
   python python/db_access.py export-mart         # выгрузка витрины в pandas/CSV
   python python/db_access.py quality             # отчёт о качестве данных
   python python/db_access.py pattern-demo        # батчевая загрузка с retry
   ```

---

## 6. Результаты EXPLAIN ANALYZE

Замеры выполнены на PostgreSQL 16 (схема `credit`, объём БД **~1,82 млн строк**: `installments_payments` — 1 000 000, `bureau` — 238 212, `previous_application` — 229 278, `client` / `application` / `loan_contract` / `client_financials` — по 50 000, `collateral` — 35 029, `guarantor` — 15 084). Полные планы с `BUFFERS` и `I/O Timings` сохранены в `docs/stage7/plans_before.txt` и `docs/stage7/plans_after.txt`, сводка — в `docs/stage7/summary_before.csv` и `docs/stage7/summary_after.csv`.

**Методика и кеширование:** PostgreSQL не кеширует результаты SQL-запросов, но кеширует страницы данных в `shared_buffers` и кеше ОС. Для замеров использовалась единая процедура (`python/bench_stage7.py`):
1. Для базового состояния «до» пользовательские индексы отсутствуют (оставлены только `PK`/`UNIQUE` и `audit_log`) и выполнен `ANALYZE`; для состояния «после» создаются индексы из `sql/schema.sql` и выполняется `VACUUM ANALYZE` (статистика и Visibility Map для `Index Only Scan`).
2. Перед каждым запросом перезапускается сервер PostgreSQL (`docker restart pg16_check`, очищает `shared_buffers`), сбрасывается статистика (`pg_stat_reset()`) и включается `track_io_timing = on`.
3. Первый запуск фиксируется как **холодное время** (подтверждается счётчиками `Buffers: shared hit=... read=...` и `I/O Timings` в планах), затем выполняются 5 повторов подряд и берётся медиана (**тёплое время**). Для запросов длиннее 20 с тёплые повторы не выполняются.
4. После закрытия рабочего соединения из нового подключения снимаются накопленные счётчики `pg_stat_user_indexes.idx_scan`.

> **Оговорка по ОС:** замеры выполнялись на Windows (Docker Desktop), где файловый кеш хостовой ОС целиком не сбрасывается (в отличие от `sync; echo 3 > /proc/sys/vm/drop_caches` на Linux). Перезапуск PostgreSQL обеспечивает одинаковый пустой `shared_buffers` для обоих состояний, а фактическое число чтений с диска зафиксировано в `docs/stage7/summary_*.csv`.

### Сравнительная таблица (до и после создания индексов)

| Запрос | Холодный до, мс | Холодный после, мс | Тёплый до, мс | Тёплый после, мс | Ускорение (холодное) | Ускорение (тёплое) | Тип сканирования до / после | Использованные индексы (`idx_scan`, за 6 прогонов) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- |
| **Q1.** ТОП-5 заёмщиков по прибыли + долг | 80.9 | 22.1 | 65.9 | 17.8 | **×3.7** | **×3.7** | `Seq Scan (client_financials, loan_contract)` → `Index Only Scan Backward (client_financials)` + `Index Scan (application, loan_contract)` | `idx_application_client_id` (30), `idx_client_fin_year_profit` (6) |
| **Q2 (вариант 1).** Коррелированный подзапрос | 142 502.3 | 538.2 | — *(>20 с)* | 474.0 | **×264.8** | — | `Seq Scan (loan_contract, collateral)` → `Seq Scan (loan_contract)` + `Index Only Scan (collateral)` | `idx_collateral_contract_id` (1 075 152) |
| **Q2 (вариант 2).** CTE `col_sum` | 139.8 | 106.1 | 108.8 | 98.5 | **×1.3** | **×1.1** | `Seq Scan (loan_contract, collateral)` → `Seq Scan (loan_contract)` + `Index Only Scan (collateral)` | `idx_collateral_contract_id` (6) |
| **Q4.** Доля просрочек по текущим договорам | 55.6 | 30.3 | 46.5 | 28.0 | **×1.8** | **×1.7** | `Parallel Seq Scan (installments_payments)` → `Parallel Index Only Scan (installments_payments)` | `idx_installments_contract_due` (18) |
| **Q6.** Факторы риска (отказы и бюро) | 237.3 | 216.7 | 194.1 | 188.5 | **×1.1** | **×1.0** | `Parallel Seq Scan (previous_application)` + `Seq Scan (bureau, loan_contract)` → `Index Only Scan (previous_application)` + `Index Scan (application)` + `Seq Scan (bureau, loan_contract)` | `idx_prev_app_status_client` (6) |
| **Q_BORROWER.** Карточка (`client_id = 1000`) | 12.6 | 0.275 | 6.8 | 0.067 | **×45.8** | **×101.9** | `Seq Scan (client_financials, application)` → `Index Only Scan Backward (client_financials)` + `Index Scan (client, client_financials, application, loan_contract)` | `idx_application_client_id` (6), `idx_client_fin_year_profit` (6) |

*Итоговый эффект оптимизации Q2 (вариант 1 без индексов → вариант 2 с индексами): ускорение **×1 343.2** по холодному времени (`142 502.3 → 106.1 мс`).*

### Обоснование выбора индексов

- **Составной покрывающий B-tree `idx_client_fin_year_profit (fiscal_year, net_profit DESC, client_id) INCLUDE (revenue)`:** позволяет получить `max(fiscal_year)` обратным проходом по индексу (`Index Only Scan Backward`) и отобрать верхние 5 записей без обращения к таблице. Число чтений с диска (`read`) в Q1 снизилось с **1 709** до **345** блоков.
- **B-tree на внешний ключ `idx_application_client_id (client_id)`:** PostgreSQL не индексирует внешние ключи автоматически; индекс ускоряет точечные выборки заявок клиента в Q1 и `Q_BORROWER` (в `Q_BORROWER` чтения с диска упали с **1 032** до **15** блоков, а тёплое время — в **101,9 раза**).
- **Покрывающий B-tree `idx_collateral_contract_id (contract_id) INCLUDE (appraised_value)`:** включает сумму оценки в листовые страницы индекса, что позволяет суммировать залоги по договору через `Index Only Scan` без чтения таблицы `collateral`.
- **Частичный покрывающий B-tree `idx_installments_contract_due (due_date) INCLUDE (payment_date) WHERE contract_id IS NOT NULL`:** отсекает 800 тыс. платежей по прошлым кредитам (`contract_id IS NULL`), оставляя в индексе только 200 тыс. текущих платежей. В Q4 чтения с диска снизились с **9 746** до **555** блоков (в **17,6 раза**).
- **Составной B-tree `idx_prev_app_status_client (status_ref_id, client_id)`:** ускоряет фильтрацию отказов (`status = 'Refused'`) в `previous_application` и группировку по клиенту через `Index Only Scan`.
- **Индексы с `idx_scan = 0` в данном наборе замеров** (`idx_bureau_client_id`, `idx_bureau_client_overdue`, `idx_installments_contract`, `idx_installments_prev_app`, `idx_loan_contract_status`, `idx_prev_application_client_id`): предназначены для точечных выборок по внешним ключам (история конкретного клиента, график платежей договора, выборка договоров по статусу и периоду). В аналитическом Q6 планировщик сохранил `Seq Scan` по `bureau` и `loan_contract`, так как запрос агрегирует большую часть этих таблиц целиком.

### Оптимизация структуры запроса Q2 (CTE вместо коррелированного подзапроса)

При использовании коррелированного подзапроса по `collateral` и обращении к полю `collateral_total` в `WHERE`, `SELECT` и оконной функции `rank()` планировщик даже с покрывающим индексом `idx_collateral_contract_id` выполняет 5 отдельных узлов `Index Only Scan` (до 50 000 циклов в каждом, `idx_scan = 1 075 152` за 6 прогонов), из-за чего запрос занимает **538.2 мс** на холодном кеше и **474.0 мс** на тёплом.

Вынесение предварительной агрегации залогов в CTE `col_sum` с последующим `LEFT JOIN` к `loan_contract` сокращает число обращений к индексу до **6** (по одному на прогон) и снижает время выполнения до **106.1 мс** (холодный) / **98.5 мс** (тёплый) — итоговое ускорение **×1 343.2** относительно коррелированного варианта без индексов:

```sql
WITH col_sum AS (
    SELECT contract_id, sum(appraised_value) AS collateral_total
    FROM collateral
    GROUP BY contract_id
),
coverage AS (
    SELECT lc.contract_id, lc.contract_number, lc.loan_amount,
           COALESCE(cs.collateral_total, 0) AS collateral_total
    FROM loan_contract lc
    LEFT JOIN col_sum cs ON cs.contract_id = lc.contract_id
)
SELECT cv.contract_id, cv.contract_number, cv.loan_amount, cv.collateral_total,
       round(100.0 * cv.collateral_total / cv.loan_amount, 1) AS coverage_pct,
       round(0.8 * cv.loan_amount - cv.collateral_total, 2) AS shortfall,
       rank() OVER (ORDER BY 0.8 * cv.loan_amount - cv.collateral_total DESC) AS shortfall_rank
FROM coverage cv
WHERE cv.collateral_total < 0.8 * cv.loan_amount
ORDER BY shortfall_rank, cv.contract_id;
```

---

## 7. Роли и права

Права выдаются групповым ролям (`NOLOGIN`), сотрудник входит под личной учётной записью и состоит в нужной группе. Всего 9 ролей: 6 групповых и 3 служебные. `DELETE` не выдан ни одной бизнес-роли, `PUBLIC` не имеет доступа к базе, таблицам и функциям.

| Роль | Доступ |
|------|--------|
| Кредитный менеджер (`credit_manager`) | чтение и ввод клиентов, ПДн, заявок (без изменения скоринговых столбцов), жилья, залога и поручителей; создание договоров; доступа к кредитной истории нет |
| Андеррайтер / риск-менеджер (`underwriter`) | чтение анкеты, заявок, финансов, договоров, залога и кредитной истории; изменение статуса, ставки и срока договора; расчёт риска функцией `fn_credit_risk_level`; доступа к ПДн нет |
| Служба взыскания (`collector`) | ФИО и телефон должника (без паспорта, e-mail и адреса); платежи только по текущим договорам через `v_payments_current`; договоры без ставки, изменение только статуса |
| Аналитик данных (`data_analyst`) | чтение заявок, финансов, договоров, залога, истории и платежей; `client` только через обезличенное `v_client_anon`; витрина `mv_borrower_risk`; доступа к ПДн нет, сессия только для чтения |
| Администратор БД (`db_admin`) | учётные записи и членство в группах, справочник `ref_dictionary`, мониторинг; структуру меняет только через `SET ROLE schema_owner`; бизнес-данные и журнал аудита не читает |
| Служба безопасности (`security_officer`) | чтение журнала `audit_log`, больше ничего |
| `schema_owner` (служебная) | владелец схемы, таблиц, представлений и функций; входа нет |
| `backup_service` (служебная) | резервные копии: читает все данные, поэтому копии шифруются |
| `job_service` (служебная) | только `EXECUTE` на `fn_register_payment`, `fn_purge_expired_data`, `fn_refresh_borrower_risk`; прямых прав на таблицы нет |

Представления и функции, через которые выдаются права:

| Объект | Назначение |
|--------|------------|
| `v_client_anon` | обезличенный `client` для аналитика (возрастные группы, укрупнённые профессии) |
| `v_payments_current` | платежи по текущим договорам для службы взыскания |
| `mv_borrower_risk` | витрина: заёмщики, финансовые показатели, кредитная нагрузка, уровень риска |
| `fn_credit_risk_level` | уровень кредитного риска заёмщика (HIGH / MEDIUM / LOW) |
| `fn_audit_log` | триггерная функция записи в `audit_log` |
| `fn_register_payment` | единственный путь добавить платёж |
| `fn_purge_expired_data` | удаление данных по сроку хранения |
| `fn_refresh_borrower_risk` | обновление витрины `mv_borrower_risk` |

Подробно: `sql/roles.sql`, `docs/analysis/access_matrix.md`, `docs/analysis/data_protection.md`, `docs/analysis/db_roles.md`.
