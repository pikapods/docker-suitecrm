# SuiteCRM 7 image — self-maintained, derived from serversideup/php.
# See README.md for design notes and usage.
#
# Build:
#   docker build \
#     --build-arg SUITECRM_VERSION=7.15.1 \
#     --build-arg PHP_VERSION=8.4 \
#     -t ghcr.io/pikapods/docker-suitecrm:7.15.1-php8.4 .

ARG PHP_VERSION=8.4
ARG BASE_IMAGE=serversideup/php:${PHP_VERSION}-fpm-nginx-alpine
FROM ${BASE_IMAGE}

ARG PHP_VERSION
ARG SUITECRM_VERSION=7.15.1
ARG SUITECRM_RELEASE_BASE=https://github.com/SuiteCRM/SuiteCRM/releases/download

# CI supplies these; local builds get harmless defaults so `docker build` still
# works without ceremony. IMAGE_REVISION=r0 marks an unpublished local build.
ARG IMAGE_REVISION=r0
ARG BASE_IMAGE_DIGEST=
ARG VCS_REF=
ARG BUILD_DATE=

LABEL org.opencontainers.image.title="SuiteCRM" \
      org.opencontainers.image.description="Self-maintained SuiteCRM 7 container" \
      org.opencontainers.image.source="https://github.com/pikapods/docker-suitecrm" \
      org.opencontainers.image.licenses="AGPL-3.0" \
      org.opencontainers.image.version="${SUITECRM_VERSION}-${IMAGE_REVISION}" \
      org.opencontainers.image.base.name="serversideup/php:${PHP_VERSION}-fpm-nginx-alpine" \
      org.opencontainers.image.base.digest="${BASE_IMAGE_DIGEST}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.created="${BUILD_DATE}"

USER root

# Runtime + build dependencies.
# Runtime: mariadb-client (backups; mariadb-connector-c has the auth plugin that
# MySQL 8 needs), tzdata, curl, unzip.
# No dcron — cron.php runs as an s6 longrun service.
RUN apk add --no-cache \
        curl \
        mariadb-client \
        mariadb-connector-c \
        tzdata \
        unzip \
    && install-php-extensions \
        mysqli \
        pdo_mysql \
        gd \
        imap \
        intl \
        soap \
        ldap \
        bcmath \
        zip \
        gnupg \
        exif \
        opcache \
    && rm -f /usr/bin/composer

# Fetch and unpack the SuiteCRM release tarball. The zip unpacks to
# SuiteCRM-X.Y.Z/ — strip that prefix so the app lands at /var/www/html.
# vendor/ is shipped in the release zip; we do NOT run composer.
RUN curl -fsSL -o /tmp/suitecrm.zip \
        "${SUITECRM_RELEASE_BASE}/v${SUITECRM_VERSION}/SuiteCRM-${SUITECRM_VERSION}.zip" \
    && mkdir -p /tmp/suitecrm-extract \
    && unzip -q /tmp/suitecrm.zip -d /tmp/suitecrm-extract \
    && rm -rf /var/www/html \
    && mv "/tmp/suitecrm-extract/SuiteCRM-${SUITECRM_VERSION}" /var/www/html \
    && rm -rf /tmp/suitecrm.zip /tmp/suitecrm-extract

# Migration scripts from upstream's upgrade packages, for the bootstrap to run.
# The image already has the new code, so the files to add or remove are left out.
# Upstream has no package for X.Y.x -> X.Y.0, and may stop shipping the one for
# the previous series; the package that in-place upgrades need is required.
RUN set -eu; \
    mkdir -p /usr/local/share/suitecrm-upgrade; \
    series="${SUITECRM_VERSION%.*}"; \
    previous="${series%.*}.$(( ${series##*.} - 1 ))"; \
    case "$SUITECRM_VERSION" in *.0) required="$previous" ;; *) required="$series" ;; esac; \
    for from in "$series" "$previous"; do \
        url="${SUITECRM_RELEASE_BASE}/v${SUITECRM_VERSION}/SuiteCRM-Upgrade-${from}.x-to-${SUITECRM_VERSION}.zip"; \
        code=$(curl -sSL -o /tmp/upgrade.zip -w '%{http_code}' "$url"); \
        if [ "$code" = 404 ] && [ "$from" != "$required" ]; then continue; fi; \
        [ "$code" = 200 ] || { echo "HTTP $code for $url" >&2; exit 1; }; \
        unzip -q /tmp/upgrade.zip manifest.php 'scripts/*' -x 'scripts/files_to_*' \
            -d "/usr/local/share/suitecrm-upgrade/${from}"; \
        test -f "/usr/local/share/suitecrm-upgrade/${from}/scripts/post_install.php"; \
        : "post_install.php warns when these are missing"; \
        mkdir -p "/usr/local/share/suitecrm-upgrade/${from}/scripts/files_to_add_post/include" \
            "/usr/local/share/suitecrm-upgrade/${from}/scripts/files_to_add_post/modules" \
            "/usr/local/share/suitecrm-upgrade/${from}/scripts/files_to_add_post/themes"; \
    done; \
    rm -f /tmp/upgrade.zip

# Replace mutable paths with symlinks into /data. Targets won't resolve until
# the bootstrap mkdir -p's them on first boot. Module Loader output under
# modules/ and themes/ is intentionally NOT persisted — Studio customisations
# under custom/ are the supported customisation path. See README.
#
# SuiteCRM's own `data/` is core code despite its name and stays in the image.
# public/ holds images of email templates; the OAuth2 keys are for the V8 API.
RUN mkdir -p /data/custom /data/public /data/oauth2 \
        /usr/local/share/suitecrm-skel \
    && cp -a /var/www/html/custom /usr/local/share/suitecrm-skel/custom \
    && cp -a /var/www/html/custom/. /data/custom/ \
    && rm -rf /var/www/html/custom /var/www/html/upload \
              /var/www/html/cache /var/www/html/public \
    && rm -f /var/www/html/config.php /var/www/html/config_override.php \
    && ln -s /data/config.php          /var/www/html/config.php \
    && ln -s /data/config_override.php /var/www/html/config_override.php \
    && ln -s /data/custom              /var/www/html/custom \
    && ln -s /data/upload              /var/www/html/upload \
    && ln -s /data/cache               /var/www/html/cache \
    && ln -s /data/public              /var/www/html/public \
    && ln -s /data/oauth2/private.key  /var/www/html/Api/V8/OAuth2/private.key \
    && ln -s /data/oauth2/public.key   /var/www/html/Api/V8/OAuth2/public.key \
    && chown -R www-data:www-data /data \
    && chown -R www-data:www-data /var/www/html

# Build-arg UID/GID override. See README "User & permissions".
ARG WWW_DATA_UID=82
ARG WWW_DATA_GID=82
RUN if [ "$WWW_DATA_UID" != "82" ] || [ "$WWW_DATA_GID" != "82" ]; then \
        docker-php-serversideup-set-id www-data "${WWW_DATA_UID}:${WWW_DATA_GID}" \
     && docker-php-serversideup-set-file-permissions --owner "${WWW_DATA_UID}:${WWW_DATA_GID}" \
     && chown "${WWW_DATA_UID}:${WWW_DATA_GID}" /data; \
    fi

VOLUME /data

# Overlay our entrypoint hook + s6 cron service + nginx site config.
COPY rootfs/ /

# - chmod *before* docker-php-serversideup-s6-init: the init tool moves
#   /etc/entrypoint.d/*.sh into /etc/s6-overlay/scripts/ and renames them, so
#   chmod afterwards at the original path would fail.
# - chown /etc/nginx to www-data: ServerSideUp's 10-init-webserver-config
#   runs as www-data and renders /etc/nginx/nginx.conf at boot.
RUN chmod +x /etc/entrypoint.d/20-suitecrm-bootstrap.sh \
             /etc/s6-overlay/s6-rc.d/suitecrm-cron/run \
    && chown -R www-data:www-data /etc/nginx \
    && docker-php-serversideup-s6-init

# Image defaults.
# AUTORUN_ENABLED=false: we own the boot sequence.
# SSL_MODE=off: TLS terminates at the reverse proxy.
# ENABLE_SUITECRM_CRON=TRUE: SuiteCRM Schedulers (inbound email, workflows,
# reminders) are broken without per-minute cron.
ENV AUTORUN_ENABLED=false \
    SSL_MODE=off \
    ENABLE_SUITECRM_CRON=TRUE \
    MIGRATION_BACKUP=TRUE \
    APP_BASE_DIR=/var/www/html \
    NGINX_WEBROOT=/var/www/html \
    PHP_OPCACHE_ENABLE=1

# Health endpoint hits the login page (cheap, no auth, exercises nginx + php-fpm).
# start-period bumped to 180s — silent install on first boot can take 60-180s.
# Passes during a migration, which can take longer on a large database.
HEALTHCHECK --interval=30s --timeout=10s --start-period=180s --retries=3 \
    CMD test -e /tmp/suitecrm-migrating || curl -fsS 'http://localhost:8080/index.php?action=Login&module=Users' -o /dev/null || exit 1

EXPOSE 8080

USER www-data
