# Серверы: копии и проверка восстановления

Скрипт — `backup.sh`, перенесён из SavdEx. Запускает cron пользователя
`deploy` на машине базы:

| Когда | Команда | Что делает | Сигнал |
|---|---|---|---|
| каждую ночь, 03:40 | `backup.sh db` | pg_dump → проверка размера и таблиц → шифрование gpg (AES256) → `<префикс>/db/` в бакете копий; хранится 30 дней, на машине — 3 последние ночи | `HC_PING_DB` |
| каждый час, :15 | `backup.sh files` | новые и изменённые файлы из бакета сайта → `<префикс>/files/`, зашифрованы rclone crypt; удалённые с сайта в копии остаются | `HC_PING_FILES` |
| каждое утро, 07:30 | `backup.sh check` | последняя ночная копия (не старше 26 ч) скачивается, расшифровывается и поднимается во временной базе без сети; таблиц не меньше `CHECK_MIN_TABLES`, в `CHECK_TABLES` — не меньше 90% строк боевой; 20 случайных файлов сверяются побайтно | `HC_PING_RESTORE` |
| перед выкладкой со схемой базы | `backup.sh db release` | отдельная копия с меткой, ночную не заменяет, сигнала не шлёт | — |

```cron
40 3 * * *  /opt/bahor/src/deploy/backup.sh db    >> /opt/bahor/backup/backup.log 2>&1
15 * * * *  /opt/bahor/src/deploy/backup.sh files >> /opt/bahor/backup/backup.log 2>&1
30 7 * * *  /opt/bahor/src/deploy/backup.sh check >> /opt/bahor/backup/backup.log 2>&1
```

## Настройки

`/opt/bahor/env/backup.env` (права 600, владелец `deploy`). Кладёт
выкладка из секретов GitHub; в репозитории значений нет.

| Имя | Что |
|---|---|
| `BACKUP_DATABASE_URL` | адрес базы `postgres://…`, пользователь с правом читать все таблицы |
| `S3_ENDPOINT` | `https://s3.uzcstorage.uz` |
| `S3_ACCESS_KEY`, `S3_SECRET_KEY` | ключи UzCloud с доступом к обоим бакетам |
| `S3_BUCKET` | бакет копий — отдельный от бакета сайта |
| `S3_FILES_BUCKET` | бакет файлов сайта |
| `BACKUP_PASSPHRASE` | пароль шифрования копий; второй экземпляр — в менеджере паролей, вне серверов |
| `BACKUP_PREFIX` | папка в бакете копий, по умолчанию `prod` |
| `CHECK_TABLES` | главные таблицы для сверки строк, через пробел (появятся вместе с кодом) |
| `CHECK_MIN_TABLES` | минимум таблиц в копии, по умолчанию 10 |
| `HC_PING_DB`, `HC_PING_FILES`, `HC_PING_RESTORE` | адреса проверок в Healthchecks.io; сигнала нет вовремя — тревога в Telegram |

На машине нужны `docker`, `gpg`, `curl`; `pg_dump`, `psql` и `rclone` —
из образов `postgres:18` и `rclone/rclone:1.68`.

Данные граждан Узбекистана не покидают страну: и база, и копии — в
UzCloud.

## Восстановление вручную

```sh
rclone copyto s3:<бакет копий>/prod/db/bahor-ГГГГ-ММ-ДД.dump.gpg ./copy.dump.gpg
gpg --decrypt --output copy.dump copy.dump.gpg     # пароль — BACKUP_PASSPHRASE
pg_restore -d <пустая база> --no-owner --no-acl --exit-on-error copy.dump
```
