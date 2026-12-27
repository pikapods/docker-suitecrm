#!/bin/sh
# SuiteCRM bootstrap — runs once before s6 starts nginx + php-fpm.
# POSIX sh.
set -eu

APP_DIR=/var/www/html
DATA_DIR=/data
CONFIG_PHP=${DATA_DIR}/config.php
LIB_DIR=/usr/local/share/suitecrm-bootstrap
# The health check passes while this exists, so a long migration isn't killed.
MIGRATING_FLAG=/tmp/suitecrm-migrating
rm -f "$MIGRATING_FLAG"

log() { printf '[suitecrm-bootstrap] %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

# ---------------------------------------------------------------------------
# 0. Preflight: /data writability.
# ---------------------------------------------------------------------------
if ! ( : > "${DATA_DIR}/.write-test" ) 2>/dev/null; then
    cat >&2 <<EOF
ERROR: ${DATA_DIR} is not writable by the container (container UID:GID $(id -u):$(id -g)).
       Ownership of the bind-mount target must match how the container sees it.
       The right fix depends on your runtime — see README "User & permissions":
         - rootful docker/podman bind mount: chown the host dir to $(id -u):$(id -g)
         - rootless podman: add --userns=keep-id:uid=$(id -u),gid=$(id -g)
         - or use a named volume
         - or rebuild with --build-arg WWW_DATA_UID=...
EOF
    exit 1
fi
rm -f "${DATA_DIR}/.write-test"

# ---------------------------------------------------------------------------
# 1. Validate env.
# ---------------------------------------------------------------------------
: "${APP_URL:?APP_URL is required}"
: "${DB_HOST:?DB_HOST is required}"
: "${DB_NAME:?DB_NAME is required}"
: "${DB_USER:?DB_USER is required}"
: "${DB_PASS:?DB_PASS is required}"
: "${ADMIN_USER:?ADMIN_USER is required}"
: "${ADMIN_PASS:?ADMIN_PASS is required}"

DB_PORT=${DB_PORT:-3306}
case "$DB_PORT" in
    ''|*[!0-9]*)
        die "DB_PORT must be numeric, got '${DB_PORT}'"
        ;;
esac
export DB_HOST DB_PORT DB_NAME DB_USER DB_PASS
db() { php "${LIB_DIR}/db.php" "$@"; }
SITE_NAME=${SITE_NAME:-SuiteCRM}

# ---------------------------------------------------------------------------
# 2. Provision /data tree. Idempotent.
# ---------------------------------------------------------------------------
mkdir -p \
    "${DATA_DIR}/custom" \
    "${DATA_DIR}/upload" \
    "${DATA_DIR}/cache" \
    "${DATA_DIR}/public" \
    "${DATA_DIR}/oauth2"
touch "${DATA_DIR}/config.php" "${DATA_DIR}/config_override.php"

SKEL=/usr/local/share/suitecrm-skel
# cp -r (not -a) — the running container UID should own the copied files; -a's
# ownership-preservation fails noisily on non-root and we don't want it anyway.

# custom/ is user data: seed only when missing. Container runtimes seed named
# volumes from the image, but bind mounts start empty.
if [ ! -d "${DATA_DIR}/custom/Extension" ]; then
    log "seeding /data/custom from ${SKEL}/custom"
    cp -r "${SKEL}/custom/." "${DATA_DIR}/custom/"
fi

# ---------------------------------------------------------------------------
# 3. Wait for MySQL. 30s deadline.
# ---------------------------------------------------------------------------
log "waiting for mysql at ${DB_HOST}:${DB_PORT} (30s deadline)"
deadline=$(( $(date +%s) + 30 ))
while ! db_error=$(db ping 2>&1); do
    if [ "$(date +%s)" -ge "$deadline" ]; then
        die "mysql at $DB_HOST:$DB_PORT not reachable within 30s: ${db_error}"
    fi
    sleep 1
done
log "mysql is reachable"

# ---------------------------------------------------------------------------
# 4. First-boot detection: silent install if installer_locked is not true.
# ---------------------------------------------------------------------------
needs_install=1
if [ -s "$CONFIG_PHP" ] && grep -qE "installer_locked['\"]?[[:space:]]*=>[[:space:]]*true" "$CONFIG_PHP"; then
    needs_install=0
fi

# Refuse to silent-install over a populated DB. setup_db_drop_tables=true
# (set in config_si.php below) is destructive; the installer_locked check
# above only proves THIS config volume hasn't been installed before, not
# that the DB itself is empty. Guard against operators pointing a fresh
# /data at a populated DB belonging to a different deployment.
if [ "$needs_install" -eq 1 ]; then
    user_count=$(db count-users) || die "could not check whether DB '$DB_NAME' is empty"
    if [ "$user_count" -gt 0 ]; then
        die "DB '$DB_NAME' already has a populated 'users' table but \
this container's /data has no installer_locked marker. Refusing to \
silent-install — it would drop your tables. Restore the matching /data \
volume, or wipe the DB intentionally before retrying."
    fi
fi

# PHP-escape a single-quoted string literal: backslash and single-quote are
# the only metacharacters inside '...' in PHP.
php_squote() {
    printf "%s" "$1" | sed -e "s/\\\\/\\\\\\\\/g" -e "s/'/\\\\'/g"
}

if [ "$needs_install" -eq 1 ]; then
    log "installer_locked not detected — running silent install"

    APP_URL_E=$(php_squote "$APP_URL")
    DB_HOST_E=$(php_squote "$DB_HOST")
    DB_NAME_E=$(php_squote "$DB_NAME")
    DB_USER_E=$(php_squote "$DB_USER")
    DB_PASS_E=$(php_squote "$DB_PASS")
    ADMIN_USER_E=$(php_squote "$ADMIN_USER")
    ADMIN_PASS_E=$(php_squote "$ADMIN_PASS")
    SITE_NAME_E=$(php_squote "$SITE_NAME")

    # Keys verified against install/install_utils.php::pullSilentInstallVarsIntoSession()
    # at v7.15.1. setup_db_create_database/user=false: we expect the DB and user
    # to already exist (compose provisions them). setup_db_drop_tables=true is
    # required for the installer to call create_default_users() and seed the
    # admin row — with drop_tables=false performSetup.php branches to
    # set_admin_password() instead, which assumes user #1 already exists and
    # silently leaves the users table empty. Safe because we gate this whole
    # block on installer_locked!=true AND probe for a populated users table
    # above before reaching this point.
    cat > "${APP_DIR}/config_si.php" <<PHP
<?php
\$sugar_config_si = array(
    'setup_site_url'                    => '${APP_URL_E}',
    'setup_db_host_name'                => '${DB_HOST_E}',
    'setup_db_port_num'                 => '${DB_PORT}',
    'setup_db_database_name'            => '${DB_NAME_E}',
    'setup_db_type'                     => 'mysql',
    'setup_db_manager'                  => 'MysqliManager',
    'setup_db_admin_user_name'          => '${DB_USER_E}',
    'setup_db_admin_password'           => '${DB_PASS_E}',
    'setup_db_sugarsales_user'          => '${DB_USER_E}',
    'setup_db_sugarsales_password'      => '${DB_PASS_E}',
    'setup_db_create_database'          => false,
    'setup_db_create_sugarsales_user'   => false,
    'setup_db_drop_tables'              => true,
    'setup_db_collation'                => 'utf8_general_ci',
    'setup_db_charset'                  => 'utf8',
    'setup_site_admin_user_name'        => '${ADMIN_USER_E}',
    'setup_site_admin_password'         => '${ADMIN_PASS_E}',
    'setup_system_name'                 => '${SITE_NAME_E}',
    'setup_license_accept'              => true,
    'demoData'                          => 'no',
    'default_currency_iso4217'          => 'USD',
    'default_currency_name'             => 'US Dollar',
    'default_currency_significant_digits' => 2,
    'default_currency_symbol'           => '\$',
    'default_date_format'               => 'Y-m-d',
    'default_time_format'               => 'H:i',
    'default_decimal_seperator'         => '.',
    'default_export_charset'            => 'ISO-8859-1',
    'default_language'                  => 'en_us',
    'default_locale_name_format'        => 's f l',
    'default_number_grouping_seperator' => ',',
    'export_delimiter'                  => ',',
);
PHP
    chmod 600 "${APP_DIR}/config_si.php"

    # Spin up a transient PHP web server for the installer. install.php uses
    # header() and \$_SERVER, so CLI invocation requires heavy shimming —
    # the built-in server is the path of least resistance.
    php -S 127.0.0.1:8765 -t "$APP_DIR" >/tmp/silent-install.log 2>&1 &
    PHP_PID=$!
    # Ensure cleanup even on early exit.
    trap 'kill "$PHP_PID" 2>/dev/null || true; rm -f "${APP_DIR}/config_si.php"' EXIT INT TERM

    # Wait for the port to come up (≤10s). Any HTTP response — including a
    # non-2xx — proves the server is listening; we use `-o /dev/null -w` so a
    # 4xx from the installer's redirect chain still counts as "up".
    port_deadline=$(( $(date +%s) + 10 ))
    while :; do
        code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 2 \
            'http://127.0.0.1:8765/install.php' 2>/dev/null || true)
        if [ "$code" != "000" ]; then
            break
        fi
        if [ "$(date +%s)" -ge "$port_deadline" ]; then
            kill "$PHP_PID" 2>/dev/null || true
            cat /tmp/silent-install.log >&2 || true
            die "transient php server did not come up within 10s"
        fi
        sleep 1
    done

    log "invoking silent installer (up to 300s)"
    if ! curl -fsS --max-time 300 \
            -o /tmp/silent-install.body \
            -D /tmp/silent-install.headers \
            'http://127.0.0.1:8765/install.php?goto=SilentInstall&cli=true' 2>/tmp/silent-install.err; then
        kill "$PHP_PID" 2>/dev/null || true
        wait "$PHP_PID" 2>/dev/null || true
        log "silent install HTTP call failed — dumping artifacts:"
        log "--- /tmp/silent-install.log ---"
        cat /tmp/silent-install.log >&2 || true
        log "--- /tmp/silent-install.err ---"
        cat /tmp/silent-install.err >&2 || true
        log "--- /tmp/silent-install.body (first 200 lines) ---"
        head -n 200 /tmp/silent-install.body >&2 || true
        die "silent install failed"
    fi

    kill "$PHP_PID" 2>/dev/null || true
    wait "$PHP_PID" 2>/dev/null || true
    trap - EXIT INT TERM
    rm -f "${APP_DIR}/config_si.php"

    if ! grep -qE "installer_locked['\"]?[[:space:]]*=>[[:space:]]*true" "$CONFIG_PHP"; then
        log "silent install completed without writing installer_locked=true"
        log "--- /tmp/silent-install.body (first 200 lines) ---"
        head -n 200 /tmp/silent-install.body >&2 || true
        die "installer_locked not set after silent install"
    fi
    log "silent install complete — installer_locked=true"
    rm -f /tmp/silent-install.body /tmp/silent-install.headers /tmp/silent-install.err /tmp/silent-install.log
else
    log "installer_locked=true detected — skipping silent install"
fi

# ---------------------------------------------------------------------------
# 5. DB/URL reconciliation on every boot. Mutates only dbconfig and site_url;
#    leaves installer_locked, unique_key, and everything else untouched.
# ---------------------------------------------------------------------------
log "reconciling /data/config.php with current env"
APP_URL_E=$(php_squote "$APP_URL")
DB_HOST_E=$(php_squote "$DB_HOST")
DB_NAME_E=$(php_squote "$DB_NAME")
DB_USER_E=$(php_squote "$DB_USER")
DB_PASS_E=$(php_squote "$DB_PASS")

php -r "
\$config_path = '${CONFIG_PHP}';
\$sugar_config = array();
include \$config_path;
if (!is_array(\$sugar_config)) {
    fwrite(STDERR, \"config.php did not define \\\$sugar_config as array\n\");
    exit(1);
}
if (!isset(\$sugar_config['dbconfig']) || !is_array(\$sugar_config['dbconfig'])) {
    \$sugar_config['dbconfig'] = array();
}
\$sugar_config['site_url']                    = '${APP_URL_E}';
\$sugar_config['dbconfig']['db_host_name']    = '${DB_HOST_E}';
\$sugar_config['dbconfig']['db_port']         = '${DB_PORT}';
\$sugar_config['dbconfig']['db_user_name']    = '${DB_USER_E}';
\$sugar_config['dbconfig']['db_password']     = '${DB_PASS_E}';
\$sugar_config['dbconfig']['db_name']         = '${DB_NAME_E}';
\$sugar_config['dbconfig']['db_type']         = 'mysql';
\$sugar_config['dbconfig']['db_manager']      = 'MysqliManager';
// Trust the public host as an HTTP referer. SuiteCRM's checkHTTPReferer()
// (include/MVC/SugarApplication.php) compares the browser's Referer host
// against \$_SERVER['SERVER_NAME'], NOT site_url. Behind a reverse proxy the
// in-container SERVER_NAME is the proxy-forwarded Host (effectively localhost),
// never the public name, so every modify action (Save, …) trips the XSRF guard
// unless the public host is whitelisted here. parse_url strips any port, which
// is what checkHTTPReferer compares; the !empty guard skips a schemeless URL.
// We only append to .list — never .actions, which would disable CSRF wholesale.
\$ref_host = parse_url('${APP_URL_E}', PHP_URL_HOST);
if (!empty(\$ref_host)) {
    if (!isset(\$sugar_config['http_referer']) || !is_array(\$sugar_config['http_referer'])) {
        \$sugar_config['http_referer'] = array();
    }
    if (!isset(\$sugar_config['http_referer']['list']) || !is_array(\$sugar_config['http_referer']['list'])) {
        \$sugar_config['http_referer']['list'] = array();
    }
    if (!in_array(\$ref_host, \$sugar_config['http_referer']['list'], true)) {
        \$sugar_config['http_referer']['list'][] = \$ref_host;
    }
}
\$dump = \"<?php\n\" . '\$sugar_config = ' . var_export(\$sugar_config, true) . \";\n\";
if (file_put_contents(\$config_path, \$dump) === false) {
    fwrite(STDERR, \"could not write \$config_path\n\");
    exit(1);
}
" || die "config reconciliation failed"

# ---------------------------------------------------------------------------
# 6. SuiteCRM version change: drop caches generated by the old code and migrate
#    the database, config and customisations. Needs the reconciled config.php.
# ---------------------------------------------------------------------------
# Version whose code last generated the caches. Migration state is kept in the
# DB instead, so that restoring a DB backup also restores the matching state.
VERSION_STAMP=${DATA_DIR}/.suitecrm-version
BACKUP_ROOT=${DATA_DIR}/backups
# Bump to migrate volumes again that an earlier revision of migrate.php handled.
MIGRATION_REVISION=1

app_version=$(sed -n "s/^\$suitecrm_version *= *'\([^']*\)'.*/\1/p" "${APP_DIR}/suitecrm_version.php")
[ -n "$app_version" ] || die "could not read version from suitecrm_version.php"
last_version=$(cat "$VERSION_STAMP" 2>/dev/null || true)
migration_target="${app_version}:${MIGRATION_REVISION}"

version_lt() {
    [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$1" ]
}

# Same files as Quick Repair and Rebuild, plus the concatenated JS and
# relationship caches. The rest of cache/ holds state that is not rebuilt
# (fetched mail, embedded images, workflow round-robin positions).
clear_generated_cache() {
    cache=${DATA_DIR}/cache
    for dir in Relationships dashlets include jsLanguage modules/Relationships \
               modules/SugarFeed smarty themes; do
        [ ! -d "${cache}/${dir}" ] || find "${cache}/${dir}" -type f -delete
    done
    [ ! -d "${cache}/modules" ] || find "${cache}/modules" -type f \( \
        -name '*vardefs.php' -o -name '*.tpl' -o -name '*.js' \
        -o -path '*/language/*.lang.php' -o -name 'unified_search_modules.php' \
        \) -delete
}

create_backup() {
    # Leftovers of interrupted backups would fill the volume on a restart loop.
    rm -rf "${BACKUP_ROOT}"/*.partial
    partial="${BACKUP_ROOT}/$1.partial"
    (
        umask 077
        set -o pipefail
        mkdir -p "$partial" &&
        MYSQL_PWD="$DB_PASS" mariadb-dump --skip-ssl-verify-server-cert \
            --single-transaction --no-tablespaces --default-character-set=utf8mb4 \
            -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" "$DB_NAME" \
            | gzip > "${partial}/database.sql.gz" &&
        cp "$CONFIG_PHP" "${DATA_DIR}/config_override.php" "$partial/" &&
        tar -czf "${partial}/custom.tar.gz" -C "$DATA_DIR" custom
    ) && mv "$partial" "${BACKUP_ROOT}/$1"
}

migrate() {
    pending_version=$(db get pending_version) || die "could not read migration state"
    if [ -n "$pending_version" ]; then
        # The database may be half migrated: keep the original version and backup.
        from=$(db get pending_from) || die "could not read migration state"
        backup=$(db get pending_backup) || die "could not read migration state"
        log "resuming the unfinished migration from ${from} (backup: ${backup})"
    else
        backup=
    fi

    package=$(php "${LIB_DIR}/find-upgrade-package.php" "$from" "$app_version") ||
        die "upgrading from ${from} to ${app_version} is not supported. Upgrade to an \
image of an intermediate SuiteCRM release first."

    : > "$MIGRATING_FLAG"
    if [ -z "$backup" ]; then
        if [ "${MIGRATION_BACKUP:-TRUE}" = "TRUE" ]; then
            backup="${from}-to-${app_version}-$(date +%Y%m%d%H%M%S)"
            log "backing up to ${BACKUP_ROOT}/${backup}"
            create_backup "$backup" ||
                die "backup failed, nothing was migrated. Check free space on /data, or set \
MIGRATION_BACKUP=FALSE if you have your own database backup."
        else
            backup=none
            log "MIGRATION_BACKUP is not TRUE — migrating without a backup"
        fi
        { db set pending_from "$from" && db set pending_backup "$backup"; } ||
            die "could not write migration state"
    fi
    db set pending_version "$app_version" || die "could not write migration state"

    log "migrating SuiteCRM ${from} -> ${app_version}"
    clear_generated_cache
    rm -rf "${DATA_DIR}/cache/upgrades/temp"
    php "${LIB_DIR}/migrate.php" "$package" >&2 ||
        die "migration to ${app_version} failed, not starting SuiteCRM. The next start retries \
it. To go back, restore the backup '${backup}' from ${BACKUP_ROOT} and run the previous image \
— see README \"Upgrades\"."

    { db set migrated "$migration_target" && db delete pending_version &&
        db delete pending_from && db delete pending_backup; } ||
        die "could not write migration state"
    printf '%s\n' "$app_version" > "$VERSION_STAMP"

    # Keep only the backup of the latest migration.
    for dir in "${BACKUP_ROOT}"/*-to-*; do
        [ ! -d "$dir" ] || [ "$dir" = "${BACKUP_ROOT}/${backup}" ] || rm -rf "$dir"
    done
    rm -f "$MIGRATING_FLAG"
}

if [ "$needs_install" -eq 1 ]; then
    db set migrated "$migration_target" || die "could not write migration state"
    printf '%s\n' "$app_version" > "$VERSION_STAMP"
else
    migrated=$(db get migrated) || die "could not read migration state"
    # Images without migration tracking left the version the volume was installed
    # with in config.php, even after an upgrade.
    from=${migrated%:*}
    [ -n "$from" ] || from=$(php -r 'include $argv[1]; echo $sugar_config["suitecrm_version"] ?? "";' "$CONFIG_PHP")
    [ -n "$from" ] || die "could not determine the installed SuiteCRM version"

    newest=$(db get pending_version) || die "could not read migration state"
    [ -n "$newest" ] || newest=$from
    if version_lt "$app_version" "$newest"; then
        die "this image has SuiteCRM ${app_version}, but the database was migrated to ${newest}. \
Downgrades are not supported: use an image with ${newest} or later, or restore a backup — see \
README \"Upgrades\"."
    fi

    if [ "$migrated" != "$migration_target" ]; then
        migrate
    elif [ "$last_version" != "$app_version" ]; then
        log "caches were generated by SuiteCRM ${last_version:-unknown} — clearing"
        clear_generated_cache
        printf '%s\n' "$app_version" > "$VERSION_STAMP"
    fi
fi

# ---------------------------------------------------------------------------
# 7. Permissions sweep on /data — symlink targets must be writable by www-data.
# ---------------------------------------------------------------------------
# Owned by the running container UID/GID (set by docker-php-serversideup-set-id
# at build time when WWW_DATA_UID overridden).
chown -R "$(id -u):$(id -g)" \
    "${DATA_DIR}/custom" \
    "${DATA_DIR}/upload" \
    "${DATA_DIR}/cache" \
    "${DATA_DIR}/public" \
    "${DATA_DIR}/oauth2" 2>/dev/null || true

log "bootstrap complete"
