#!/bin/bash
#
# Резервные копии Bahor Market в хранилище S3 UzCloud (deploy/README.md).
# Перенесено из SavdEx (deploy/server/backup.sh) и обобщено: база — по
# адресу, файлы — не с диска, а из бакета сайта.
#
#   backup.sh db        копия базы: pg_dump, проверка, шифрование gpg —
#                       <префикс>/db/bahor-ГГГГ-ММ-ДД.dump.gpg, 30 дней
#   backup.sh db МЕТКА  то же, отдельным файлом со временем и меткой —
#                       bahor-ГГГГ-ММ-ДД-ЧЧММ-МЕТКА.dump.gpg; ночную копию
#                       того же дня не заменяет (метка release — перед
#                       выкладкой со схемой базы)
#   backup.sh files     файлы сайта из его бакета: только новые и
#                       изменённые, зашифрованы rclone crypt —
#                       <префикс>/files/ в бакете копий
#   backup.sh check     проверка восстановления: последняя ночная копия
#                       базы — из хранилища, расшифровка, загрузка во
#                       временную базу без сети и сверка с боевой; 20
#                       случайных файлов — из копии, сверка с бакетом
#                       сайта. Временная база и расшифрованная копия
#                       удаляются сразу
#
# Расписание (cron пользователя deploy на машине базы):
#   40 3 * * *  backup.sh db       ночная копия базы
#   15 * * * *  backup.sh files    файлы — каждый час
#   30 7 * * *  backup.sh check    проверка восстановления — каждое утро
#
# Настройки — в $BAHOR_HOME/env/backup.env (кладёт выкладка из секретов
# GitHub, в репозитории их нет):
#   BACKUP_DATABASE_URL  адрес базы (postgres://…), пользователь с правом
#                        читать все таблицы
#   S3_ENDPOINT, S3_ACCESS_KEY, S3_SECRET_KEY — хранилище UzCloud
#   S3_BUCKET            бакет копий (не бакет сайта)
#   S3_FILES_BUCKET      бакет файлов сайта — откуда копировать файлы
#   BACKUP_PASSPHRASE    пароль шифрования: без него копию не открыть,
#                        хранится ещё и вне серверов (менеджер паролей)
# Необязательные:
#   BACKUP_PREFIX        папка в бакете копий, по умолчанию prod
#   CHECK_TABLES         главные таблицы для сверки строк, через пробел
#   CHECK_MIN_TABLES     сколько таблиц минимум в копии, по умолчанию 10
#   HC_PING_DB, HC_PING_FILES, HC_PING_RESTORE — адреса Healthchecks:
#                        начало, удача или сбой; сигнала нет вовремя —
#                        тревога в Telegram
#
# Нужны: docker, gpg, curl. pg_dump, psql и rclone — из образов Docker.
set -euo pipefail

APP_HOME=${BAHOR_HOME:-/opt/bahor}
ENV_DIR=$APP_HOME/env
WORK=$APP_HOME/backup
PG_IMAGE=postgres:18
RCLONE_IMAGE=rclone/rclone:1.68
KEEP_DAYS=30

what=${1:?db, files или check}
label=${2:-}
if [ -n "$label" ] && ! [[ "$label" =~ ^[a-z0-9-]{1,32}$ ]]; then
    echo "Метка копии — латиница, цифры и дефис: «$label» не подходит" >&2
    exit 1
fi

if [ ! -s "$ENV_DIR/backup.env" ]; then
    echo "$(date -Iseconds) ОШИБКА: нет $ENV_DIR/backup.env — копия не снята." >&2
    exit 1
fi
# shellcheck disable=SC1091
. "$ENV_DIR/backup.env"
: "${BACKUP_DATABASE_URL:?}" "${S3_ENDPOINT:?}" "${S3_BUCKET:?}" "${S3_FILES_BUCKET:?}" \
    "${S3_ACCESS_KEY:?}" "${S3_SECRET_KEY:?}" "${BACKUP_PASSPHRASE:?}"
prefix=${BACKUP_PREFIX:-prod}
min_tables=${CHECK_MIN_TABLES:-10}
check_tables=${CHECK_TABLES:-}
for table in $check_tables; do
    if ! [[ "$table" =~ ^[a-z_][a-z0-9_]{0,62}$ ]]; then
        echo "CHECK_TABLES: «$table» — не имя таблицы" >&2
        exit 1
    fi
done
export BACKUP_DATABASE_URL

# ── Сигналы в Healthchecks.io ──────────────────────────────────────
# Копия с меткой (перед выкладкой) сигнала не шлёт: она не по
# расписанию и заслонила бы собой пропущенную ночную
hc_url=""
if [ "$what" = db ] && [ -z "$label" ]; then
    hc_url=${HC_PING_DB:-}
elif [ "$what" = files ]; then
    hc_url=${HC_PING_FILES:-}
elif [ "$what" = check ]; then
    hc_url=${HC_PING_RESTORE:-}
fi
# hc_ping <"" | /start | /fail> [текст — виден в Healthchecks у сигнала]
hc_ping() {
    [ -n "$hc_url" ] || return 0
    curl -fsS -m 10 --retry 3 -o /dev/null --data-raw "${2:-}" "$hc_url$1" 2> /dev/null \
        || echo "$(date -Iseconds) ВНИМАНИЕ: сигнал в Healthchecks не ушёл" >&2
}
disk_free() {
    df -h --output=avail "$WORK" 2> /dev/null | tail -n 1 | tr -d ' ' || true
}
# Конец — удача или сбой, по коду выхода; заодно — без расшифрованной
# копии базы на диске и без временной базы проверки
plain=""
check_dir=""
check_box=""
files_log=""
report=""
finish() {
    local status=$?
    if [ -n "$plain" ]; then
        rm -f "$plain"
    fi
    if [ -n "$check_box" ]; then
        docker rm -fv "$check_box" > /dev/null 2>&1 || true
    fi
    if [ -n "$check_dir" ]; then
        rm -rf "$check_dir"
    fi
    if [ -n "$files_log" ]; then
        rm -f "$files_log"
    fi
    if [ "$status" -eq 0 ]; then
        hc_ping "" "$report"
    else
        hc_ping /fail "${report:-сбой, подробности — в журнале копий на машине базы; свободно на диске: $(disk_free)}"
    fi
}
trap finish EXIT
hc_ping /start

# ── База: pg_dump и psql из образа, адрес — через окружение ────────
# (-e ИМЯ без значения: в списке процессов адреса с паролем не видно)
pg() {
    docker run --rm -i --network host -e BACKUP_DATABASE_URL "$PG_IMAGE" "$@"
}
live() {
    # shellcheck disable=SC2016  # адрес раскрывается в контейнере
    pg sh -c 'psql "$BACKUP_DATABASE_URL" -X -Atqc "$1"' sh "$1"
}

# ── Хранилище ──────────────────────────────────────────────────────
# «s3» — хранилище, «site» — бакет файлов сайта, «files» — зашифрованные
# копии файлов поверх бакета копий
export RCLONE_CONFIG_S3_TYPE=s3
export RCLONE_CONFIG_S3_PROVIDER=Other
export RCLONE_CONFIG_S3_ENDPOINT="$S3_ENDPOINT"
export RCLONE_CONFIG_S3_ACCESS_KEY_ID="$S3_ACCESS_KEY"
export RCLONE_CONFIG_S3_SECRET_ACCESS_KEY="$S3_SECRET_KEY"
export RCLONE_CONFIG_S3_FORCE_PATH_STYLE=true
export RCLONE_CONFIG_SITE_TYPE=alias
export RCLONE_CONFIG_SITE_REMOTE="s3:$S3_FILES_BUCKET"
export RCLONE_CONFIG_FILES_TYPE=crypt
export RCLONE_CONFIG_FILES_REMOTE="s3:$S3_BUCKET/$prefix/files"
RCLONE_CONFIG_FILES_PASSWORD=$(docker run --rm -i "$RCLONE_IMAGE" obscure - --config "" <<< "$BACKUP_PASSPHRASE")
export RCLONE_CONFIG_FILES_PASSWORD

# rclone <аргументы rclone…> — рабочая папка видна в контейнере как /work
rclone() {
    docker run --rm --network host -v "$WORK:/work" \
        -e RCLONE_CONFIG_S3_TYPE -e RCLONE_CONFIG_S3_PROVIDER -e RCLONE_CONFIG_S3_ENDPOINT \
        -e RCLONE_CONFIG_S3_ACCESS_KEY_ID -e RCLONE_CONFIG_S3_SECRET_ACCESS_KEY \
        -e RCLONE_CONFIG_S3_FORCE_PATH_STYLE \
        -e RCLONE_CONFIG_SITE_TYPE -e RCLONE_CONFIG_SITE_REMOTE \
        -e RCLONE_CONFIG_FILES_TYPE -e RCLONE_CONFIG_FILES_REMOTE -e RCLONE_CONFIG_FILES_PASSWORD \
        "$RCLONE_IMAGE" "$@" --s3-no-check-bucket --config ""
}

# files_reason <вывод rclone> <код выхода> — почему копия не снялась,
# одной строкой для Healthchecks. Без имён файлов: в именах загруженных
# файлов могут быть данные людей
files_reason() {
    local out="$1" code="$2" errors why
    errors=$(grep -c ' ERROR : ' "$out" || true)
    if grep -qi 'no space left on device' "$out"; then
        why="на машине кончилось место"
    elif grep -qiE 'QuotaExceeded|quota exceeded' "$out"; then
        why="хранилище S3 переполнено"
    elif grep -qiE 'InvalidAccessKeyId|SignatureDoesNotMatch|AccessDenied|403 Forbidden' "$out"; then
        why="хранилище не принимает ключи — доступ запрещён"
    elif grep -qiE 'NoSuchBucket|directory not found' "$out"; then
        why="нет бакета $S3_FILES_BUCKET или $S3_BUCKET"
    elif grep -qiE 'no such host|connection refused|i/o timeout|TLS handshake|connection reset|status ?code: 5[0-9][0-9]' "$out"; then
        why="хранилище $S3_ENDPOINT недоступно или отвечает ошибкой"
    elif grep -qiE 'Cannot connect to the Docker daemon|failed to connect to the docker API|Unable to find image|pull access denied' "$out"; then
        why="не запустился rclone в Docker"
    else
        why="причина не распознана"
    fi
    echo "$why (rclone: код $code, ошибок $errors; свободно на диске: $(disk_free))"
}

umask 077
mkdir -p "$WORK"

case "$what" in
    db)
        stamp=$(date +%Y-%m-%d)
        if [ -n "$label" ]; then
            stamp="$(date +%Y-%m-%d-%H%M)-$label"
        fi
        plain="$WORK/bahor-$stamp.dump"
        file="bahor-$stamp.dump.gpg"

        # shellcheck disable=SC2016  # адрес раскрывается в контейнере
        pg sh -c 'pg_dump -d "$BACKUP_DATABASE_URL" --format=custom --compress=9' > "$plain"
        size=$(stat -c %s "$plain")
        tables=$(pg pg_restore --list < "$plain" | grep -c 'TABLE DATA' || true)
        if [ "$tables" -lt "$min_tables" ]; then
            echo "$(date -Iseconds) ОШИБКА: копия базы подозрительно мала ($size байт, таблиц с данными: $tables из $min_tables)." >&2
            exit 1
        fi

        gpg --batch --yes --pinentry-mode loopback --symmetric --cipher-algo AES256 \
            --passphrase-fd 3 --output "$WORK/$file" "$plain" 3<<< "$BACKUP_PASSPHRASE"
        rm -f "$plain"
        plain=""

        rclone copyto "/work/$file" "s3:$S3_BUCKET/$prefix/db/$file"
        rclone delete --min-age "${KEEP_DAYS}d" "s3:$S3_BUCKET/$prefix/db/"
        # На машине — три последние ночи: быстрое восстановление без хранилища
        find "$WORK" -maxdepth 1 -name 'bahor-*.dump.gpg' -mtime +3 -delete
        echo "$(date -Iseconds) Копия базы: $prefix/db/$file, $((size / 1024)) КБ"
        ;;
    files)
        # Только новые и изменённые; удалённые с сайта в копии остаются —
        # копия и от случайного удаления тоже
        files_log=$(mktemp "$WORK/files.XXXXXX")
        code=0
        rclone copy site: files: --stats-one-line --stats-log-level NOTICE \
            > "$files_log" 2>&1 || code=$?
        cat "$files_log"
        if [ "$code" -ne 0 ]; then
            report="копия файлов не снялась: $(files_reason "$files_log" "$code")"
            echo "$(date -Iseconds) ОШИБКА: $report" >&2
            exit "$code"
        fi
        echo "$(date -Iseconds) Копия файлов: $S3_FILES_BUCKET → $prefix/files/"
        ;;
    check)
        # Копия, из которой ни разу не поднимались, — ещё не копия. Как при
        # аварии: копия из хранилища, пароль шифрования, пустая база. Итог —
        # одной строкой, без данных из базы
        started=$(date +%s)
        fail() {
            report="$1"
            echo "$(date -Iseconds) ОШИБКА проверки восстановления: $1" >&2
            exit 1
        }

        for dir in "$WORK" "$(docker info -f '{{.DockerRootDir}}')"; do
            free=$(df --output=avail -k "$dir" | tail -n 1)
            if [ "$free" -lt 2097152 ]; then
                fail "мало места на диске ($dir: $((free / 1024)) МБ свободно, нужно 2 ГБ)"
            fi
        done

        # Последняя ночная копия — по имени, свежесть — по времени загрузки:
        # не старше 26 часов
        status=0
        listing=$(rclone lsf --files-only --format "tp" --separator ";" \
            --time-format RFC3339 --include "bahor-????-??-??.dump.gpg" \
            "s3:$S3_BUCKET/$prefix/db/" 2> /dev/null) || status=$?
        # 3 — папки нет: в S3 это и есть «ни одной копии»
        if [ "$status" -ne 0 ] && [ "$status" -ne 3 ]; then
            fail "хранилище $S3_ENDPOINT недоступно (rclone, код $status)"
        fi
        latest=$(sort -t ";" -k 2 <<< "$listing" | tail -n 1)
        name=${latest#*;}
        if [ -z "$name" ]; then
            fail "в хранилище нет ночных копий базы ($prefix/db/)"
        fi
        uploaded=$(date -d "${latest%%;*}" +%s)
        age=$(( ($(date +%s) - uploaded) / 3600 ))
        if [ "$age" -gt 26 ]; then
            fail "последняя ночная копия $name снята $age ч назад — ночные копии не снимаются"
        fi

        check_dir=$(mktemp -d "$WORK/check.XXXXXX")
        inside=/work/${check_dir#"$WORK"/}
        rclone copyto "s3:$S3_BUCKET/$prefix/db/$name" "$inside/$name"
        plain="$check_dir/check.dump"
        if ! gpg --batch --quiet --pinentry-mode loopback --passphrase-fd 3 \
            --output "$plain" --decrypt "$check_dir/$name" 3<<< "$BACKUP_PASSPHRASE" 2> /dev/null; then
            fail "копия $name не расшифровывается паролем BACKUP_PASSPHRASE"
        fi
        rm -f "$check_dir/$name"
        size=$(stat -c %s "$plain")

        # Временная база: без сети, вход без пароля — только изнутри
        # контейнера; удаляется при любом исходе (finish)
        # (-v: данные образа — в анонимном томе, без -v он остаётся на диске)
        check_box=bahor-restore-check
        docker rm -fv "$check_box" > /dev/null 2>&1 || true
        docker run -d --rm --name "$check_box" --network none --memory 1g \
            -e POSTGRES_HOST_AUTH_METHOD=trust -e POSTGRES_DB=restore_check \
            "$PG_IMAGE" -c shared_buffers=128MB -c fsync=off -c synchronous_commit=off \
            -c full_page_writes=off > /dev/null
        # По TCP: во время первого запуска образ поднимает базу только на сокете
        for _ in $(seq 1 60); do
            docker exec "$check_box" pg_isready -q -h 127.0.0.1 -U postgres && break
            sleep 1
        done
        docker exec "$check_box" pg_isready -q -h 127.0.0.1 -U postgres \
            || fail "временная база для проверки не запустилась"
        restored() { docker exec "$check_box" psql -U postgres -d restore_check -X -Atqc "$1"; }

        # Владельцы и права — роли боевой базы, во временной их нет
        errors="$check_dir/restore.err"
        if ! docker exec -i "$check_box" pg_restore -U postgres -d restore_check \
            --no-owner --no-acl --exit-on-error < "$plain" 2> "$errors"; then
            # В тексте ошибки бывают строки данных — только её начало,
            # без почт и телефонов
            first=$( (grep -m 1 'error:' "$errors" || true) | cut -c 1-160 \
                | sed -E 's/[[:alnum:]._%+-]+@[[:alnum:].-]+\.[[:alpha:]]{2,}/[почта]/g; s/\+?[0-9][0-9 ()-]{7,}[0-9]/[номер]/g')
            fail "копия $name не загружается в пустую базу: ${first:-pg_restore завершился с ошибкой}"
        fi
        rm -f "$plain"
        plain=""

        tables=$(restored "select count(*) from pg_tables where schemaname = 'public'")
        if [ "$tables" -lt "$min_tables" ]; then
            fail "после загрузки копии $name в базе $tables таблиц из $min_tables — копия неполная"
        fi
        # Главные таблицы: в копии не меньше 90% строк боевой базы (боевая
        # с ночи только растёт; меньше — копия старая или обрезанная)
        shares=""
        for table in $check_tables; do
            got=$(restored "select count(*) from $table")
            now=$(live "select count(*) from $table")
            if [ "$got" -lt 1 ] && [ "$now" -gt 0 ]; then
                fail "в копии $name таблица $table пуста"
            fi
            share=$(( now > 0 ? got * 100 / now : 100 ))
            if [ "$share" -lt 90 ]; then
                fail "в копии $name в таблице $table $share% строк боевой базы — копия старая или неполная"
            fi
            shares="${shares:+$shares, }$table $share%"
        done
        docker rm -fv "$check_box" > /dev/null 2>&1 || true
        check_box=""

        # Файлы: 20 случайных старше двух часов (свежие ещё ждут почасовой
        # копии) — из копии, расшифровкой, побайтно с бакетом сайта
        if ! rclone lsf -R --files-only --min-age 2h site: > "$check_dir/all-files.txt" 2> /dev/null; then
            fail "не читается бакет файлов $S3_FILES_BUCKET"
        fi
        shuf -n 20 "$check_dir/all-files.txt" > "$check_dir/files.txt"
        sampled=$(wc -l < "$check_dir/files.txt")
        files="файлов нет — сверять нечего"
        if [ "$sampled" -gt 0 ]; then
            if ! rclone check site: files: --files-from "$inside/files.txt" --download --one-way \
                > "$check_dir/files.log" 2>&1; then
                differ=$( (grep -oE '[0-9]+ differences found' "$check_dir/files.log" || true) \
                    | head -n 1 | grep -oE '^[0-9]+' || true)
                fail "копия файлов: из $sampled случайных файлов не совпали или не нашлись в копии: ${differ:-?}"
            fi
            files="файлы: $sampled из $sampled совпали"
        fi

        report="копия $name ($((size / 1024)) КБ, снята $age ч назад) поднимается: таблиц $tables${shares:+, $shares от боевой}; $files; $(( $(date +%s) - started )) с"
        echo "$(date -Iseconds) Проверка восстановления: $report"
        ;;
    *)
        echo "Что делать: db, files или check" >&2
        exit 1
        ;;
esac
