#!/usr/bin/env bash
# secrets.env (generated once, never overwritten), .env (the values docker-compose.yml reads, rewritten on
# every run), generated/hub-apps.env (the Hub's per-app switches), generated/ol-integration-licence.env
# and generated/ol-termiq-links.env, ol-dataiq-links.env (the other apps these two use).
#
# Secrets are generated once and only ever added: rotating an encryption key in place makes the data stored
# with it unreadable. A re-run only adds keys that are missing (one exception: repair_dataiq_key). Every secret is
# generated up front (also for apps that are not installed), so docker compose never meets an empty variable.

SECRETS_FILE="$ROOT/secrets.env"
ENV_FILE="$ROOT/.env"
HUB_APPS_FILE="$ROOT/generated/hub-apps.env"
LICENCE_ENV_FILE="$ROOT/generated/ol-integration-licence.env"
TERMIQ_LINKS_FILE="$ROOT/generated/ol-termiq-links.env"
DATAIQ_LINKS_FILE="$ROOT/generated/ol-dataiq-links.env"
BUNDLED_DB_HOST=hub-enterprise-postgres      # the postgres service (docker-compose.yml)

# KEY spec  (spec: @alnum:N | @hex:N bytes | @b64url:N bytes | @pksign | a literal value)
SECRET_SPECS="
OL_DB_PASSWORD @alnum:24
KEYCLOAK_ADMIN_USER admin
KEYCLOAK_ADMIN_PASSWORD @alnum:24
OL_HUB_ENCRYPT_SECRET @alnum:32
OL_HUB_PK_API_KEY_SIGN @pksign
OL_INTERNAL_SERVICE_SECRET @hex:32
KEYCLOAK_MANAGEMENT_CLIENT_SECRET @alnum:32
HUB_ADMIN_PASSWORD @alnum:20
OL_INTEGRATION_RBAC_APP_KEY oli-@hex:24
OL_COREIQ_RBAC_APP_KEY coreiq-@hex:24
OL_CODE_ADMIN admin
OL_CODE_PASSWORD @alnum:24
OL_CODE_CREDENTIAL_ENCRYPTION_KEY @hex:32
OL_TERMINAL_ADMIN admin
OL_TERMINAL_PASSWORD @alnum:24
OL_TERMINAL_CREDENTIAL_ENCRYPTION_KEY @hex:32
COREIQ_ADMIN admin
COREIQ_PASSWORD @alnum:24
COREIQ_ADMIN_PASSKEY @alnum:32
COREIQ_CREDENTIAL_ENCRYPTION_KEY @hex:32
ATOMIQ_ADMIN_PASSKEY @alnum:32
ATOMIQ_SETTINGS_ENCRYPTION_KEY @hex:32
ATOMIQ_CREDENTIAL_ENCRYPTION_KEY @hex:32
DATAIQ_DB_ENCRYPTION_SECRET @b64url:32
DATAIQ_BATCH_API_KEY @hex:24
"

IMAGE_KEYS="IMAGE_POSTGRES IMAGE_KEYCLOAK IMAGE_HUB IMAGE_PROXY IMAGE_OL_INTEGRATION IMAGE_OL_TERMIQ IMAGE_OL_DATAIQ
IMAGE_OL_DATAIQ_BATCH IMAGE_OL_NEXT IMAGE_OL_SPEC IMAGE_OL_CODE IMAGE_OL_TERMINAL IMAGE_OL_COREIQ IMAGE_OL_ATOMIQ"

# ---- generators (only /dev/urandom and coreutils; openssl for the RSA key, or the PostgreSQL image's) ------
gen_alnum() {
  local out=""
  while [ ${#out} -lt "$1" ]; do out="$out$(head -c 600 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')"; done
  printf '%s' "${out:0:$1}"
}
gen_hex() { head -c "$1" /dev/urandom | od -An -tx1 -v | tr -d ' \n'; }
gen_b64url() { head -c "$1" /dev/urandom | base64 | tr -d '\n' | tr '+/' '-_'; }   # base64url, padded
# Hub API-key signing key, in the format the Hub reads: "{base64}" + base64(PKCS#8 PEM, RSA 2048)
gen_pk_sign() {
  local pem=""
  if command -v openssl >/dev/null 2>&1; then
    pem=$(openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 2>/dev/null | tr -d '\r' || true)
  fi
  if [ -z "$pem" ]; then
    info "openssl not found here - generating the Hub signing key with the PostgreSQL image"
    pem=$(docker run --rm --entrypoint openssl "$IMAGE_POSTGRES" genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 2>/dev/null | tr -d '\r' || true)
  fi
  case $pem in *"BEGIN PRIVATE KEY"*) ;; *) die "Could not generate an RSA key (install openssl and re-run)" ;; esac
  printf '{base64}%s' "$(printf '%s\n' "$pem" | base64 | tr -d '\n')"
}

# DataIQ decodes its key as base64url (ol-common AesEncryption). Earlier installers stored plain base64, and a key
# holding '+' or '/' failed every encrypt and decrypt ("Password encryption failed"). Rewriting those two characters
# keeps the same 32 key bytes, so nothing already stored is lost. Returns 1 when there is nothing to repair.
repair_dataiq_key() {
  local tmp="$SECRETS_FILE.tmp.$$"
  grep -q '^DATAIQ_DB_ENCRYPTION_SECRET=.*[+/]' "$SECRETS_FILE" || return 1
  ( umask 077
    awk 'index($0, "DATAIQ_DB_ENCRYPTION_SECRET=") == 1 { gsub(/[+]/, "-"); gsub("/", "_") } { print }' \
      "$SECRETS_FILE" > "$tmp" ) && mv "$tmp" "$SECRETS_FILE" || { rm -f "$tmp"; die "could not rewrite $SECRETS_FILE"; }
  ok "secrets.env: DATAIQ_DB_ENCRYPTION_SECRET rewritten as base64url (same key)"
}

ensure_secrets() {
  local added=0 repaired=0 key spec val prefix
  if [ ! -f "$SECRETS_FILE" ]; then
    cat > "$SECRETS_FILE" <<'EOF'
# OpenLegacy Hub - secrets. Generated once by ol-hub-docker.sh; values are only ever added, never changed
# (one exception: a DataIQ key in the wrong format is rewritten, as the same key).
# KEEP THIS FILE and back it up together with the data volumes: the encryption keys below are needed to read
# the data. To change a password, change it here AND in the component (Keycloak console, ...), then re-run.
EOF
  fi
  chmod 600 "$SECRETS_FILE" 2>/dev/null || true
  if repair_dataiq_key; then repaired=1; fi
  while read -r key spec; do
    [ -n "$key" ] || continue
    grep -q "^$key=" "$SECRETS_FILE" && continue
    prefix=""
    case $spec in ?*@*) prefix=${spec%%@*}; spec=@${spec#*@} ;; esac   # a literal prefix: oli-@hex:24
    case $spec in
      @alnum:*) val=$(gen_alnum "${spec#@alnum:}") ;;
      @hex:*)   val=$(gen_hex "${spec#@hex:}") ;;
      @b64url:*) val=$(gen_b64url "${spec#@b64url:}") ;;
      @pksign)  val=$(gen_pk_sign) ;;
      *)        val=$spec ;;
    esac
    [ -n "$val" ] || die "could not generate $key"
    val=$prefix$val
    printf "%s='%s'\n" "$key" "$val" >> "$SECRETS_FILE"
    added=$((added + 1))
  done <<EOF
$SECRET_SPECS
EOF
  # your own Keycloak's client hub-client: its secret, not a generated one
  if [ -n "$KEYCLOAK_CLIENT_SECRET" ] && [ "$(secret KEYCLOAK_MANAGEMENT_CLIENT_SECRET)" != "$KEYCLOAK_CLIENT_SECRET" ]; then
    set_secret KEYCLOAK_MANAGEMENT_CLIENT_SECRET "$KEYCLOAK_CLIENT_SECRET"
    ok "secrets.env: the KEYCLOAK_CLIENT_SECRET you gave"
  fi
  load_kv_file "$SECRETS_FILE"
  if [ "$added" -gt 0 ]; then ok "secrets.env: $added value(s) generated"
  elif [ "$repaired" -eq 0 ]; then info "secrets.env exists - unchanged"; fi
}

# Change one value in secrets.env: only for values that are not generated here (your Keycloak's client secret, a record)
set_secret() {   # set_secret KEY VALUE
  local tmp="$SECRETS_FILE.tmp.$$"
  ( umask 077; { grep -v "^$1=" "$SECRETS_FILE" || true; printf "%s='%s'\n" "$1" "$2"; } > "$tmp" ) || die "could not write $(basename "$SECRETS_FILE")"
  mv "$tmp" "$SECRETS_FILE"
}

secret() { tr -d '\r' < "$SECRETS_FILE" 2>/dev/null | sed -n "s/^$1='\(.*\)'\$/\1/p"; }

# Who answers RBAC while OL-Integration is attached (install.conf INTEGRATION_RBAC). The Hub decides, by version:
#   legacy - Hub 4.0.3 and earlier: OL-Integration's data_<tenant> schemas are the authority; the Hub refuses to start
#            attached with anything but OL_RBAC_READ_SOURCE / OL_RBAC_WRITE_SOURCE = legacy.
#   hub    - Hub 4.0.4 and later (HUB-38, HUB-138): the Hub is the authority. It refuses to start attached unless both
#            sources are hub, OL_GROUP_EVENTS_ENABLED=true and OL_RBAC_APP_KEYS binds ol-integration to the key
#            OL-Integration sends as OL_RBAC_APP_KEY (OL_INTEGRATION_RBAC_APP_KEY in secrets.env). OL-Integration 4.0.5
#            and later refuse to start without that key.
# auto reads the version from the IMAGE_HUB tag; a tag without x.y.z is taken as a current Hub (hub).
image_version() {   # image_version <image> -> "4 0 4", or nothing
  local tag=${1##*/}
  case $tag in *:*) tag=${tag#*:} ;; *) return 0 ;; esac
  printf '%s\n' "$tag" | sed -n 's/^[^0-9]*\([0-9][0-9]*\)\.\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2 \3/p'
}
rbac_of_version() {   # rbac_of_version "4 0 4" -> hub | legacy (empty -> hub)
  [ -n "$1" ] || { echo hub; return; }
  set -- $1
  if [ "$1" -gt 4 ] || { [ "$1" -eq 4 ] && { [ "$2" -gt 0 ] || [ "$3" -ge 4 ]; }; }; then echo hub; else echo legacy; fi
}
integration_rbac() {
  case $(printf '%s' "${INTEGRATION_RBAC:-auto}" | tr 'A-Z' 'a-z') in
    legacy) echo legacy ;;
    hub) echo hub ;;
    auto|"") rbac_of_version "$(image_version "$IMAGE_HUB")" ;;
    *) die "INTEGRATION_RBAC=$INTEGRATION_RBAC in install.conf: use auto, legacy (Hub 4.0.3 and earlier) or hub (Hub 4.0.4 and later)" ;;
  esac
}
# CoreIQ's half of the posture. CoreIQ must also work without OL-Integration, and Hub 4.0.4 and 4.0.5 open the
# internal port CoreIQ registers its resource types on only with OL-Integration attached (4.0.6 and later always do,
# HUB-182). Without that port CoreIQ refuses every catalog and admin call with 503, so there it runs standalone.
# It also needs a Hub version we could actually read: with a digest or a floating tag, integration_rbac assumes a
# current Hub, but assuming wrong here would put CoreIQ's /api/admin/* behind a role no one can grant on an older
# Hub. So an unparsed tag leaves CoreIQ standalone, and INTEGRATION_RBAC=hub is the explicit opt-in.
# Reads SELECTED_APPS: everything installed after this run, so remove sets it to what stays before asking.
# Call it before write_env: .env carries the resolved INTEGRATION_RBAC (docker-compose.yml reads it) and
# write_env loads .env back, so afterwards an auto that resolved to hub is indistinguishable from an explicit
# one. write_env settles the answer into COREIQ_HUB_RBAC, and later steps read that.
coreiq_rbac() {
  local v
  [ "$(integration_rbac)" = hub ] || { echo legacy; return; }
  v=$(image_version "$IMAGE_HUB")
  if [ -z "$v" ]; then
    case $(printf '%s' "${INTEGRATION_RBAC:-auto}" | tr 'A-Z' 'a-z') in hub) echo hub ;; *) echo legacy ;; esac
    return
  fi
  if in_list ol-integration ${SELECTED_APPS:-}; then echo hub; return; fi
  set -- $v
  if [ "$1" -gt 4 ] || { [ "$1" -eq 4 ] && { [ "$2" -gt 0 ] || [ "$3" -ge 6 ]; }; }; then echo hub; else echo legacy; fi
}

# One line for the output, and a warning when OL-Integration's image is from the other side of Hub 4.0.4.
report_integration_rbac() {
  local rbac oli how
  rbac=$(integration_rbac)
  case $(printf '%s' "${INTEGRATION_RBAC:-auto}" | tr 'A-Z' 'a-z') in
    auto|"") how="from IMAGE_HUB ${IMAGE_HUB##*/}" ;;
    *) how="INTEGRATION_RBAC in install.conf" ;;
  esac
  info "OL-Integration RBAC: $rbac ($how)"
  if in_list ol-coreiq ${SELECTED_APPS:-}; then
    if [ "$(coreiq_rbac)" = "$rbac" ]; then
      info "CoreIQ RBAC: $rbac"
      if [ "$rbac" = hub ] && [ -z "$(image_version "$IMAGE_HUB")" ] && ! in_list ol-integration ${SELECTED_APPS:-}; then
        warn "INTEGRATION_RBAC=hub without OL Integration needs a Hub 4.0.6 or later: on an earlier one CoreIQ answers 503"
      fi
    elif [ -n "$(image_version "$IMAGE_HUB")" ]; then
      info "CoreIQ RBAC: standalone (before 4.0.6, the Hub answers CoreIQ only with OL Integration installed)"
    else
      info "CoreIQ RBAC: standalone"
      warn "the Hub version cannot be read from IMAGE_HUB ${IMAGE_HUB##*/}: CoreIQ stays standalone, so its resource types and grants do not reach the Hub. On a Hub 4.0.4 or later (4.0.6 or later without OL Integration), set INTEGRATION_RBAC=hub in install.conf to switch it on"
    fi
  fi
  oli=$(image_version "$IMAGE_OL_INTEGRATION")
  if in_list ol-integration ${SELECTED_APPS:-} ${INSTALLED_APPS:-} \
    && [ -n "$oli" ] && [ "$(rbac_of_version "$oli")" != "$rbac" ]; then
    warn "IMAGE_OL_INTEGRATION ${IMAGE_OL_INTEGRATION##*/} expects RBAC $(rbac_of_version "$oli"), but the Hub uses $rbac: use a Hub and an OL-Integration of the same release (both 4.0.3 or earlier, or both 4.0.4 or later)"
  fi
}

# The compose profiles for the selected apps (+ the bundled database)
compose_profiles() {
  local p="" a
  [ "$BUNDLED_DB" = true ] && p="bundled-db"
  for a in $SELECTED_APPS; do p="${p:+$p,}$a"; done
  printf '%s' "$p"
}

# The database that the settings name, for SQL before .env is written
db_from_settings() {
  OL_DB_NAME=$DB_NAME; OL_DB_USER=$DB_USER
  if [ "$BUNDLED_DB" = true ]; then
    OL_DB_HOST=$BUNDLED_DB_HOST; OL_DB_PORT=5432; OL_DB_PASSWORD=$(secret OL_DB_PASSWORD)
  else
    OL_DB_HOST=$DB_HOST; OL_DB_PORT=$DB_PORT; OL_DB_PASSWORD=$DB_PASSWORD
  fi
}
# The settings of what is installed: .env, also when install.conf was changed since
load_env() {
  load_kv_file "$SECRETS_FILE"
  load_kv_file "$ENV_FILE"
  if [ "$OL_DB_HOST" = "$BUNDLED_DB_HOST" ]; then BUNDLED_DB=true; else BUNDLED_DB=false; fi
}

# .env: everything docker-compose.yml reads. Rewritten on every run; edit install.conf / images.conf instead.
write_env() {
  local tmp="$ENV_FILE.tmp.$$" k
  kv() { printf "%s='%s'\n" "$1" "$2"; }
  {
    echo "# GENERATED by ol-hub-docker.sh from install.conf, images.conf and secrets.env on $(date '+%Y-%m-%d %H:%M')."
    echo "# Do not edit: change those files and run ./ol-hub-docker.sh again."
    kv COMPOSE_PROFILES "$(compose_profiles)"
    # *.localhost names need hosts-file entries in the app containers (see docker-compose.localhost.yml);
    # with your own Keycloak (KEYCLOAK_URL) the bundled one is switched off (docker-compose.external-keycloak.yml)
    k=docker-compose.yml
    if is_localhost_domain; then k="$k:docker-compose.localhost.yml"; fi
    if [ "$KC_MODE" = external ]; then k="$k:docker-compose.external-keycloak.yml"; fi
    if [ "$k" != docker-compose.yml ]; then
      kv COMPOSE_PATH_SEPARATOR ":"
      kv COMPOSE_FILE "$k"
    fi
    echo "# addresses"
    kv HUB_HOST "$HUB_HOST"; kv KEYCLOAK_HOST "$KEYCLOAK_HOST"; kv OL_CODE_HOST "$OL_CODE_HOST"
    kv OL_TERMINAL_HOST "$OL_TERMINAL_HOST"; kv OL_DATAIQ_BATCH_HOST "$OL_DATAIQ_BATCH_HOST"
    kv PUBLIC_HUB_URL "$PUBLIC_HUB_URL"; kv PUBLIC_KEYCLOAK_URL "$PUBLIC_KEYCLOAK_URL"
    kv PROXY_KEYCLOAK_URL "$PROXY_KEYCLOAK_URL"; kv KEYCLOAK_INTERNAL_ORIGIN "$KC_INTERNAL_ORIGIN"
    kv KEYCLOAK_GATEWAY_HOST "$(keycloak_gateway_host)"; kv KEYCLOAK_GATEWAY_PORT "$(keycloak_gateway_port)"
    kv PUBLIC_OL_CODE_URL "$PUBLIC_OL_CODE_URL"; kv PUBLIC_OL_TERMINAL_URL "$PUBLIC_OL_TERMINAL_URL"
    kv PUBLIC_OL_DATAIQ_BATCH_URL "$PUBLIC_OL_DATAIQ_BATCH_URL"
    kv APP_REDIRECT_URLS "$APP_REDIRECT_URLS"; kv APP_HOST_LABEL "$APP_HOST_LABEL"
    kv HTTPS_PORT "$HTTPS_PORT"; kv HTTP_PORT "$HTTP_PORT"; kv TLS_MODE "$TLS_MODE"; kv ACME_EMAIL "$ACME_EMAIL"
    echo "# database"
    db_from_settings
    for k in OL_DB_HOST OL_DB_PORT OL_DB_NAME OL_DB_USER OL_DB_PASSWORD; do eval "kv $k \"\${$k}\""; done
    echo "# images"
    for k in $IMAGE_KEYS; do
      eval "[ -n \"\${$k:-}\" ]" || die "$k is not set (images.conf)"
      eval "kv $k \"\${$k}\""
    done
    echo "# who answers RBAC with OL-Integration attached (integration_rbac), and the apps' keys when the Hub does"
    kv INTEGRATION_RBAC "$(integration_rbac)"
    # TENANT_ROLES_PATH: where apps read tenant roles (OL_TENANT_ROLES_BASE_URL) - auth-service when the Hub
    # answers RBAC, else OL-Integration
    if [ "$(integration_rbac)" = hub ]; then
      kv INTEGRATION_RBAC_APP_KEY "$(secret OL_INTEGRATION_RBAC_APP_KEY)"
      kv TENANT_ROLES_PATH auth-service
    else
      kv INTEGRATION_RBAC_APP_KEY ""
      kv TENANT_ROLES_PATH backend
    fi
    # CoreIQ's half: every value below is empty when the Hub does not answer CoreIQ (coreiq_rbac): it runs standalone
    if [ "$(coreiq_rbac)" = hub ]; then
      kv COREIQ_HUB_RBAC true
      kv COREIQ_RBAC_APP_KEY "$(secret OL_COREIQ_RBAC_APP_KEY)"
      kv COREIQ_TENANT_ROLES_BASE_URL http://ol-hub:8080/auth-service
      kv COREIQ_AUTH_INTERNAL_URL http://ol-hub
      kv COREIQ_AUTH_INTERNAL_PORT 9095
      kv COREIQ_INTERNAL_SERVICE_SECRET "$(secret OL_INTERNAL_SERVICE_SECRET)"
    else
      kv COREIQ_HUB_RBAC false
      kv COREIQ_RBAC_APP_KEY ""
      kv COREIQ_TENANT_ROLES_BASE_URL ""
      kv COREIQ_AUTH_INTERNAL_URL ""
      kv COREIQ_AUTH_INTERNAL_PORT ""
      kv COREIQ_INTERNAL_SERVICE_SECRET ""
    fi
    echo "# secrets (from secrets.env)"
    while read -r k _; do
      if [ -n "$k" ] && [ "$k" != OL_DB_PASSWORD ]; then kv "$k" "$(secret "$k")"; fi
    done <<EOF
$SECRET_SPECS
EOF
  } > "$tmp"
  mv "$tmp" "$ENV_FILE"
  chmod 600 "$ENV_FILE" 2>/dev/null || true
  # values that only exist in .env (OL_DB_HOST, ...) for the rest of this run
  load_kv_file "$ENV_FILE"
}

# generated/hub-apps.env: the Hub settings of the apps switched on (config/hub/apps/<app>.env).
# An app is switched on only once it answers: a switch without a running app stops the Hub shell from loading.
write_hub_switches() {   # write_hub_switches "app app ..."
  mkdir -p "$ROOT/generated"
  local tmp="$HUB_APPS_FILE.tmp.$$" a keys
  {
    echo "# GENERATED by ol-hub-docker.sh: RBAC source + the Hub settings of every app switched on in the Hub."
    echo "# Switched on: ${1:-<none>}"
    in_list ol-integration $1 || tr -d '\r' < "$ROOT/config/hub/rbac-hub.env"
    for a in $1; do
      tr -d '\r' < "$ROOT/config/hub/apps/$a.env" | sed \
        -e "s|\${PUBLIC_HUB_URL}|$PUBLIC_HUB_URL|g" \
        -e "s|\${PUBLIC_KEYCLOAK_URL}|$PUBLIC_KEYCLOAK_URL|g" \
        -e "s|\${PUBLIC_OL_CODE_URL}|$PUBLIC_OL_CODE_URL|g" \
        -e "s|\${PUBLIC_OL_TERMINAL_URL}|$PUBLIC_OL_TERMINAL_URL|g" \
        -e "s|\${PUBLIC_OL_DATAIQ_BATCH_URL}|$PUBLIC_OL_DATAIQ_BATCH_URL|g" \
        -e "s|\${INTEGRATION_RBAC}|$(integration_rbac)|g"
    done
    # Hub 4.0.4 and later (integration_rbac = hub): one OL_RBAC_APP_KEYS line binds every app that answers RBAC
    if [ "$(integration_rbac)" = hub ]; then
      keys=""
      if in_list ol-integration $1; then
        echo "OL_GROUP_EVENTS_ENABLED=true"
        keys="ol-integration=$(secret OL_INTEGRATION_RBAC_APP_KEY)"
      fi
      # COREIQ_HUB_RBAC, not coreiq_rbac: write_env has already settled it, and it ran before .env was loaded
      # back. Selected, not only answering: a CoreIQ that is slow or down would otherwise stay refused by the
      # Hub until the next installer run. Not INSTALLED_APPS - remove must revoke the key, and it still lists
      # the app being removed.
      if [ "${COREIQ_HUB_RBAC:-false}" = true ] && in_list ol-coreiq $1 ${SELECTED_APPS:-}; then
        keys="${keys:+$keys,}coreiq=$(secret OL_COREIQ_RBAC_APP_KEY)"
      fi
      [ -z "$keys" ] || echo "OL_RBAC_APP_KEYS=$keys"
    fi
    [ "${EDGE_LICENSE_ONLY:-false}" != true ] || echo "OL_HUB_LICENSE_LIMITS_ENABLED=true"
  } > "$tmp"
  chmod 600 "$tmp" 2>/dev/null || true
  mv "$tmp" "$HUB_APPS_FILE"
}

# Apps switched on in the Hub right now (from generated/hub-apps.env)
hub_switched_on() {
  [ -f "$HUB_APPS_FILE" ] && sed -n 's/^# Switched on: //p' "$HUB_APPS_FILE" | sed 's/<none>//'
  return 0
}

# generated/ol-integration-licence.env: OL-Integration's half of EDGE_LICENSE_ONLY. Always written, because
# an env_file that may be missing needs Compose 2.24 and the installer supports 2.20.
write_licence_env() {
  mkdir -p "$ROOT/generated"
  local tmp="$LICENCE_ENV_FILE.tmp.$$"
  {
    echo "# GENERATED by ol-hub-docker.sh: OL-Integration's settings for EDGE_LICENSE_ONLY=${EDGE_LICENSE_ONLY:-false}."
    if [ "${EDGE_LICENSE_ONLY:-false}" = true ]; then
      echo "OL_HUB_LICENSE_LIMITS_ENABLED=true"
      echo "OL_BACKOFFICE_INTERNAL_URL=http://ol-hub:9098"
    fi
  } > "$tmp"
  mv "$tmp" "$LICENCE_ENV_FILE"
}

# generated/ol-termiq-links.env and ol-dataiq-links.env: where TermIQ and DataIQ find OL-Integration, and DataIQ its
# batch part. Without the other app the setting must be absent: TermIQ and DataIQ then work alone. Always written,
# because docker-compose.yml names the files.
write_links_env() {   # write_links_env "<installed apps>"
  local url=http://ol-integration:8080/backend note="# GENERATED by ol-hub-docker.sh: the other apps this one uses."
  mkdir -p "$ROOT/generated"
  { echo "$note"
    if in_list ol-integration $1; then echo "BACKEND_SERVICE_URL=$url"; echo "OL_INTEGRATION_BASE_URL=$url"; fi
  } > "$TERMIQ_LINKS_FILE.tmp.$$"
  { echo "$note"
    if in_list ol-integration $1; then echo "BACKEND_SERVICE_URL=$url"; fi
    # the batch worker's own address, so DataIQ's "View job" link opens from a browser
    if in_list ol-dataiq-batch $1; then echo "BATCH_SERVICE_URL=$PUBLIC_OL_DATAIQ_BATCH_URL"; fi
  } > "$DATAIQ_LINKS_FILE.tmp.$$"
  mv "$TERMIQ_LINKS_FILE.tmp.$$" "$TERMIQ_LINKS_FILE"
  mv "$DATAIQ_LINKS_FILE.tmp.$$" "$DATAIQ_LINKS_FILE"
}
ensure_links_env() {   # an install made before these files existed
  [ ! -f "$TERMIQ_LINKS_FILE" ] || [ ! -f "$DATAIQ_LINKS_FILE" ] || return 0
  write_links_env "$INSTALLED_APPS"
}

# The licence mode the running Hub was given (true/false)
installed_license_mode() {
  if [ -f "$HUB_APPS_FILE" ] && grep -q '^OL_HUB_LICENSE_LIMITS_ENABLED=true' "$HUB_APPS_FILE"; then echo true; else echo false; fi
}

# An install made before this file existed: write it in the mode the Hub runs, so compose finds it
ensure_licence_env() {
  [ ! -f "$LICENCE_ENV_FILE" ] || return 0
  local keep=${EDGE_LICENSE_ONLY:-}
  EDGE_LICENSE_ONLY=$(installed_license_mode)
  write_licence_env
  EDGE_LICENSE_ONLY=$keep
}
