# Генератор DDL-миграций схемы PostgreSQL

Анонимный PL/pgSQL-скрипт (`DO $$ ... END $$;`), который анализирует все обычные (непартиционированные) таблицы в целевой схеме PostgreSQL и выводит DDL-команды миграции через `RAISE NOTICE` (по одному уведомлению на оператор или предупреждение) для ограничения максимального размера строковых, JSON и массивных колонок.

- **Совместимость:** PostgreSQL 10+
- **Зависимости:** отсутствуют (используется только `pg_catalog`, постоянные объекты в БД не создаются)

## Файлы

- [`generate_schema_migration.sql`](generate_schema_migration.sql) — основной скрипт генерации DDL (блок `DO $$`).
- [`test_generate_schema_migration.sql`](test_generate_schema_migration.sql) — автономный набор SQL-тестов (выполняется внутри транзакции и полностью откатывается).
- [`run_tests.sh`](run_tests.sh) — скрипт запуска тестов в Docker, выполняющий `test_generate_schema_migration.sql` и сквозную (end-to-end) проверку `generate_schema_migration.sql`.
- [`goal.md`](goal.md) — исходное описание задачи.

## Конфигурация

Настройте переменные в верхней части блока `DECLARE` в файле `generate_schema_migration.sql`:

| Переменная | Тип | Значение по умолчанию | Описание |
| --- | --- | --- | --- |
| `v_target_schema` | `text` | `'public'` | Анализируемая схема. Если схема не существует, выбрасывается исключение. |
| `v_varchar_max_len` | `integer` | `4194304` | Максимальная длина в символах для `varchar(N)` (допустимый диапазон PostgreSQL: `1..10485760`). |
| `v_octet_max_bytes` | `integer` | `4194304` | Максимальный размер сериализованного значения в байтах UTF-8 (`4 MiB`) для `CHECK`-ограничений. |
| `v_excluded_tables` | `text[]` | `ARRAY['databasechangelog', 'databasechangeloglock', 'flyway_schema_history']` | Имена обычных таблиц, которые следует пропустить. Укажите `ARRAY[]::text[]`, чтобы обрабатывать все таблицы. |
| `v_generate_forward` | `boolean` | `true` | Генерировать прямые команды миграции `ALTER TABLE`. |
| `v_generate_precheck` | `boolean` | `true` | Генерировать проверки отсутствия строк, превышающих лимиты, до запуска миграции. При одновременном `v_generate_forward := true` оборачивает проверки и прямой DDL в условный блок `DO $$ ... END $$;`. |
| `v_generate_rollback` | `boolean` | `false` | Генерировать команды отката `ALTER TABLE` (всегда отдельной секцией вне блока `DO $$`), восстанавливающие точные исходные типы (`text` или неограниченный `varchar`) и удаляющие добавленные `CHECK`-ограничения. |

## Правила работы

### Область охвата таблиц

- **Включаются:** обычные непартиционированные базовые таблицы (`relkind = 'r' AND NOT relispartition`), не указанные в `v_excluded_tables`.
- **Пропускаются:** родительские партиционированные таблицы, дочерние партиции, представления (`VIEW`), материализованные представления (`MATERIALIZED VIEW`), внешние таблицы (`FOREIGN TABLE`), удалённые колонки и пользовательские домены (`DOMAIN`).

### Обработка типов колонок

| Тип колонки | Прямой DDL | DDL отката | Примечания |
| --- | --- | --- | --- |
| Неограниченный `varchar` | `ALTER TABLE s.t ALTER COLUMN c TYPE varchar(<limit>);` | `ALTER TABLE s.t ALTER COLUMN c TYPE varchar;` | Выводит `-- WARNING`, если на колонку ссылается view или materialized view. |
| `text` | `ALTER TABLE s.t ALTER COLUMN c TYPE varchar(<limit>);` | `ALTER TABLE s.t ALTER COLUMN c TYPE text;` | Выводит `-- WARNING`, если на колонку ссылается view или materialized view. |
| Ограниченный `varchar(N)`, где `N <= limit` | *(нет)* | *(нет)* | Пропускается без вывода. |
| Ограниченный `varchar(N)`, где `N > limit` | *(нет)* | *(нет)* | Выводит `-- WARNING` со схемой, таблицей, колонкой и текущим значением `N`. |
| `json`, `jsonb`, `text[]`, `varchar[]`, `json[]`, `jsonb[]` | `ALTER TABLE s.t ADD CONSTRAINT <name> CHECK (octet_length(c::text) <= <limit>);` | `ALTER TABLE s.t DROP CONSTRAINT IF EXISTS <name>;` | Пропускается, если ограничение с таким именем уже существует в `pg_constraint`. |
| Пользовательские домены | *(нет)* | *(нет)* | Игнорируются (учитываются только базовые типы `pg_catalog` с `pg_type.typtype = 'b'`). |

### Режимы вывода

- **`v_generate_precheck := true` и `v_generate_forward := true` (по умолчанию — защищённая миграция):** генерирует единый блок PL/pgSQL `DO $$ ... END $$;` с массивом статусов `v_checks boolean[] := ARRAY[]::boolean[];` и итоговым флагом `v_all_checks_passed boolean;`. Для каждой целевой колонки выполняется быстрая проверка `v_checks[N] := NOT EXISTS (...)`, итоговый статус вычисляется через `COALESCE(true = ALL(v_checks), false)`, а все команды `ALTER TABLE` выполняются внутри `IF v_all_checks_passed THEN ... ELSE RAISE NOTICE '...'; END IF;` (при наличии нарушающих строк DDL пропускается с итоговым `RAISE NOTICE`).
- **`v_generate_precheck := true` и `v_generate_forward := false`:** генерирует отдельные запросы `SELECT ... count(*) AS violating_rows` для точного подсчёта нарушающих строк по каждой колонке.
- **`v_generate_precheck := false` и `v_generate_forward := true`:** генерирует отдельные команды `ALTER TABLE` без обёртки `DO $$`.
- **`v_generate_rollback := true`:** всегда выводит отдельную секцию `-- === ROLLBACK DDL ===` вне/после блока `DO $$`.

### Именование ограничений

Имена ограничений формируются по шаблону `chk_<таблица>_<колонка>_max_size`. Если длина имени превышает лимит идентификаторов PostgreSQL в 63 байта (`NAMEDATALEN - 1`), имя детерминированно усекается до ≤ 54 байт UTF-8 и дополняется суффиксом `_<8-символьный-md5-хэш>`, чтобы избежать коллизий при неявном усечении.

## Использование

### Через `psql`

1. Отредактируйте переменные в блоке `DECLARE` в начале `generate_schema_migration.sql`.
2. Выполните скрипт на целевой базе данных:

```bash
psql -h <host> -U <user> -d <dbname> -f generate_schema_migration.sql
```

Чтобы убрать префиксы `NOTICE:  ` и сохранить результат напрямую в `.sql`-файл:

```bash
psql -h <host> -U <user> -d <dbname> -f generate_schema_migration.sql 2>&1 \
  | sed -n 's/^psql:.*NOTICE:  //p; s/^NOTICE:  //p' \
  > migration.sql
```

### Через GUI-клиенты (DBeaver, DataGrip, pgAdmin)

Откройте `generate_schema_migration.sql`, настройте переменные в `DECLARE` и выполните скрипт. Сгенерированные команды и предупреждения появятся на панели Output / Messages.

## Важные особенности PostgreSQL

- **Символы и байты:** `varchar(N)` ограничивает количество **символов**, тогда как `octet_length(col::text)` ограничивает размер в **байтах UTF-8**.
- **Блокировки:** каждая команда `ALTER TABLE` выполняется отдельно с немедленной проверкой данных. `ALTER COLUMN TYPE` переписывает таблицу под блокировкой `ACCESS EXCLUSIVE`, а `ADD CONSTRAINT ... CHECK (...)` сканирует таблицу под блокировкой `ACCESS EXCLUSIVE`. Для крупных таблиц рекомендуется сначала выполнить pre-check запросы (`v_generate_precheck := true`) и планировать миграцию в окно обслуживания.
- **Зависимые представления:** PostgreSQL запрещает `ALTER COLUMN TYPE`, если на колонку ссылается какое-либо представление или материализованное представление. Перед применением DDL проверьте строки `-- WARNING`.

## Запуск тестов

### Автоматический запуск в Docker (рекомендуется)

Запускает и `test_generate_schema_migration.sql`, и сквозную проверку `generate_schema_migration.sql` во временном контейнере PostgreSQL:

```bash
./run_tests.sh
```

Переопределите образ (через позиционный аргумент или переменную `PG_IMAGE`), чтобы проверить совместимость с PostgreSQL 10/11 или использовать внутренний/зеркальный реестр:

```bash
./run_tests.sh postgres:10-alpine
PG_IMAGE=postgres:11-alpine ./run_tests.sh
PG_IMAGE=mirror.gcr.io/library/postgres:16-alpine ./run_tests.sh
```

### На существующем экземпляре PostgreSQL

Набор SQL-тестов создаёт временную схему внутри транзакции `BEGIN ... ROLLBACK`, проверяет все правила генерации, выполняет сгенерированные pre-check запросы, прямой DDL, проверку срабатывания ограничений, идемпотентность повторного запуска и DDL отката, после чего полностью откатывает изменения:

```bash
psql -h <host> -U <user> -d <dbname> -v ON_ERROR_STOP=1 -f test_generate_schema_migration.sql
```
