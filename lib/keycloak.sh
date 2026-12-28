#!/usr/bin/env bash
# Keycloak realm ol-hub. Three kinds of Keycloak (KC_MODE):
#   bundled   the installer's own: its container and its realm. The realm is kept in sync on every run (keycloak_sync).
#   existing  the installer's container on a database (DB_HOST) that already held a Keycloak of yours.
#   external  your own Keycloak at KEYCLOAK_URL. No container is started.
# The installer changes a realm only when it made it itself (KEYCLOAK_MANAGE=auto). For existing and external it only
# looks (keycloak_check): it signs in as the Hub's own client, hub-client, and lists what the Hub and the apps miss,
# with the exact setting to change. That needs no Keycloak administrator password and writes nothing.
#
# keycloak_sync works with kcadm inside the Keycloak container (it logs in with the container's own bootstrap-admin
# variables; no password is passed on a command line). It only ever adds:
#   - hub-spa redirect URIs: the Hub address, every app address, EXTRA_REDIRECT_URIS (URIs added by hand in
#     the admin console are kept). Web origins are "+" in the realm template already.
#   - the built-in admin: user "ol-hub" with the fixed id 9a780e8b... (seeded as admin by the Hub and
#     OL-Integration), linked to the tenant (ol-tenantId, ol-company), password from secrets.env
#   - hub-client's kc-admin-api client scope, which Keycloak 26 demands on every Admin REST API call
# The realm template (config/keycloak/realm-ol-hub.json) already enables unmanaged user attributes, without
# which Keycloak drops ol-tenantId / ol-company / ol-fullname.

# ---- which Keycloak, and may the installer change it --------------------------------------------------------
KC_BUNDLED_ORIGIN=https://hub-enterprise-keycloak:8443
KC_MISSING=()   # what the realm lacks, "<what>|<how to fix>" (keycloak_check)
KC_UNKNOWN=()   # what keycloak_check could not look at, "<what>|<where to look>"
KC_FROM=""      # who made the realm (keycloak_origin)

keycloak_url_ok() {   # keycloak_url_ok <url> -> 0, or 1 with KC_URL_ERR
  KC_URL_ERR=""
  if ! printf '%s' "$1" | grep -Eq '^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$'; then
    KC_URL_ERR="'$1' is not an https address (example: https://sso.example.com/auth)"
  elif ! printf '%s' "$1" | grep -Eq '^https://[^/]+/auth$'; then
    KC_URL_ERR="'$1' must be https://<host>/auth. The Hub always calls Keycloak under /auth, so Keycloak has to answer there: start it with KC_HTTP_RELATIVE_PATH=/auth, or let its proxy publish it under /auth"
  fi
  [ -z "$KC_URL_ERR" ]
}

# From the settings alone (finalize_config): external or bundled, and the addresses compose uses.
# KC_INTERNAL_ORIGIN is what the containers call, without /auth (the Hub adds /auth itself).
derive_keycloak() {
  KEYCLOAK_MANAGE=$(lower "$(trim "$KEYCLOAK_MANAGE")")
  case $KEYCLOAK_MANAGE in auto|true|false) ;; *) die "KEYCLOAK_MANAGE must be auto, true or false" ;; esac
  case $KEYCLOAK_CLIENT_SECRET in *\'*) die "KEYCLOAK_CLIENT_SECRET must not contain a single quote (')" ;; esac
  PROXY_KEYCLOAK_URL=$PUBLIC_KEYCLOAK_URL      # the proxy's own address for the Keycloak container
  KC_CA_FILE=""
  if [ -n "$KEYCLOAK_URL" ]; then
    KC_MODE=external; KC_MANAGED=false
    KEYCLOAK_URL=${KEYCLOAK_URL%/}; KEYCLOAK_INTERNAL_URL=${KEYCLOAK_INTERNAL_URL%/}
    keycloak_url_ok "$KEYCLOAK_URL" || die "KEYCLOAK_URL: $KC_URL_ERR"
    [ -z "$KEYCLOAK_INTERNAL_URL" ] || keycloak_url_ok "$KEYCLOAK_INTERNAL_URL" || die "KEYCLOAK_INTERNAL_URL: $KC_URL_ERR"
    [ "$KEYCLOAK_MANAGE" != true ] || die "KEYCLOAK_MANAGE=true is not possible with KEYCLOAK_URL: the installer has no administrator access to your Keycloak"
    if [ -n "$KEYCLOAK_CA" ]; then
      KC_CA_FILE=$(native_path "$KEYCLOAK_CA")
      case $KC_CA_FILE in /*|[A-Za-z]:*) ;; *) KC_CA_FILE="$(cd "$(dirname "$CONF_FILE")" && pwd)/${KC_CA_FILE#./}" ;; esac
    fi
    PUBLIC_KEYCLOAK_URL=${KEYCLOAK_URL%/auth}
    KC_INTERNAL_ORIGIN=${KEYCLOAK_INTERNAL_URL:-$KEYCLOAK_URL}; KC_INTERNAL_ORIGIN=${KC_INTERNAL_ORIGIN%/auth}
  else
    [ -z "$KEYCLOAK_INTERNAL_URL" ] || die "KEYCLOAK_INTERNAL_URL is only used together with KEYCLOAK_URL"
    [ -z "$KEYCLOAK_CA" ] || die "KEYCLOAK_CA is only used together with KEYCLOAK_URL"
    KC_MODE=bundled; KC_INTERNAL_ORIGIN=$KC_BUNDLED_ORIGIN
    keycloak_managed
  fi
}
keycloak_managed() {
  case $KEYCLOAK_MANAGE:$KC_MODE in true:*|auto:bundled) KC_MANAGED=true ;; *) KC_MANAGED=false ;; esac
}
keycloak_gateway_host() { local h=${KC_INTERNAL_ORIGIN#https://}; printf '%s' "${h%%:*}"; }
keycloak_gateway_port() { local h=${KC_INTERNAL_ORIGIN#https://}; case $h in *:*) printf '%s' "${h##*:}" ;; *) printf 443 ;; esac; }

# Who made realm ol-hub in this database? KC_FROM, kept in secrets.env (KEYCLOAK_REALM_FROM=<who>@<database>), which
# lives as long as the installation:
#   installer  the whole Keycloak there is the installer's own.
#   added      a Keycloak of yours, in which the installer made realm ol-hub after your yes. It keeps that realm in sync,
#              but the tables also hold your other realms: another Keycloak version still needs a yes.
#   existing   a Keycloak of yours that already had realm ol-hub.
# Without a record: a bundled database is the installer's, and so is one its Keycloak container ran on already (an
# install from before the record). Any other Keycloak found in an external database is yours.
# With "start", Keycloak is about to start on that database: everything that start would change in a Keycloak of yours
# needs a yes first. Called before .env is written, so after a "no" nothing is different. Sets KC_FROM, KC_MODE, KC_MANAGED.
keycloak_origin() {   # keycloak_origin [start]
  [ "$KC_MODE" != external ] || return 0
  local rec there
  KC_FROM=""
  if [ "$BUNDLED_DB" = true ]; then KC_DB=bundled; else KC_DB="$OL_DB_HOST:$OL_DB_PORT/$OL_DB_NAME"; fi
  rec=$(secret KEYCLOAK_REALM_FROM)
  if [ "${rec#*@}" = "$KC_DB" ]; then KC_FROM=${rec%%@*}
  elif [ "$BUNDLED_DB" = true ] || { [ -z "$rec" ] && keycloak_ran_here; }; then KC_FROM=installer; fi
  if [ -z "$KC_FROM" ] || { [ "$KC_FROM" != installer ] && [ "${1:-}" = start ]; }; then
    there=$(keycloak_in_db) || exit 1
    case $there in
      none) KC_FROM=installer ;;
      realm)
        if [ -z "$KC_FROM" ] && [ "${1:-}" = start ]; then first_time_existing realm; fi
        KC_FROM=${KC_FROM:-existing} ;;
      norealm)
        if [ "$KC_FROM" != added ] && [ "${1:-}" = start ]; then first_time_existing norealm; fi
        KC_FROM=added ;;
    esac
  fi
  if [ "$KC_FROM" = existing ]; then KC_MODE=existing; else KC_MODE=bundled; fi
  keycloak_managed
  [ "${1:-}" = start ] && [ "$KC_FROM" != installer ] || return 0
  keycloak_version_ok
  [ "$KC_FROM" != added ] || keycloak_record      # the yes to making the realm is asked for once
}
# Keep who made the realm: right before Keycloak starts there, not earlier (until then the database may still change)
keycloak_record() {
  [ "$KC_MODE" != external ] && [ -f "$SECRETS_FILE" ] || return 0
  [ "$(secret KEYCLOAK_REALM_FROM)" = "$KC_FROM@$KC_DB" ] || set_secret KEYCLOAK_REALM_FROM "$KC_FROM@$KC_DB"
}

# Did the installer's Keycloak container run on this very database? Its own settings say so, not install.conf.
keycloak_ran_here() {
  local id has
  id=$(cid keycloak); [ -n "$id" ] || return 1
  case $(docker inspect -f '{{.State.StartedAt}}' "$id" 2>/dev/null) in ''|0001-*) return 1 ;; esac    # never started
  has=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$id" 2>/dev/null | tr -d '\r' | grep -E '^KC_DB_(URL|SCHEMA)=' | sort | tr '\n' ' ' || true)
  [ "$has" = "KC_DB_SCHEMA=keycloak KC_DB_URL=jdbc:postgresql://$OL_DB_HOST:$OL_DB_PORT/$OL_DB_NAME " ]
}
# An image without a version in its tag (a digest): did this very image already run on this database? Then its start
# migrates nothing. Before a download, a tag like "latest" still names the old image, so that does not count.
keycloak_image_ran() {
  case "$CMD:$PULL_IMAGES:$IMAGE_KEYCLOAK" in install:true:*@sha256:*) ;; install:true:*) return 1 ;; esac
  keycloak_ran_here || return 1
  local now; now=$(docker image inspect -f '{{.Id}}' "$IMAGE_KEYCLOAK" 2>/dev/null | tr -d '\r' || true)
  [ -n "$now" ] && [ "$(docker inspect -f '{{.Image}}' "$(cid keycloak)" 2>/dev/null | tr -d '\r')" = "$now" ]
}
# add and remove do not start Keycloak. On tables of yours .env keeps its image, until an install has asked.
keep_keycloak_image() {
  case $KC_FROM in existing|added) ;; *) return 0 ;; esac
  local now; now=$(sed -n "s/^IMAGE_KEYCLOAK='\(.*\)'\$/\1/p" "$ENV_FILE" 2>/dev/null || true)
  [ -n "$now" ] && [ "$now" != "$IMAGE_KEYCLOAK" ] || return 0
  info "Keycloak stays at $now: ./ol-hub-docker.sh install changes it, and asks first"
  IMAGE_KEYCLOAK=$now
}

# What Keycloak left in the database: none | norealm (a Keycloak without realm ol-hub) | realm
keycloak_in_db() {
  local t
  need_postgres_image
  t=$(psql_c "SELECT to_regclass('keycloak.realm') IS NOT NULL;") || die "cannot read the database $KC_DB"
  [ "$t" = t ] || { echo none; return 0; }
  t=$(psql_c "SELECT CASE WHEN count(*) = 0 THEN 'none' WHEN bool_or(name = 'ol-hub') THEN 'realm' ELSE 'norealm' END FROM keycloak.realm;") \
    || die "cannot read Keycloak's tables in $KC_DB"
  echo "$t"
}

# Before the installer's Keycloak starts on tables of yours: the two things Keycloak itself would change on that start
# (create realm ol-hub, migrate its tables to another version) need a clear yes. -y is not one: KEYCLOAK_MANAGE=true is.
kc_keep() { printf '%s' "To keep your Keycloak as it is, set KEYCLOAK_URL to its address (then nothing is started or changed there), or use another database (DB_NAME)"; }
first_time_existing() {   # first_time_existing realm|norealm
  warn "database $KC_DB already holds a Keycloak that this installer did not install"
  if [ "$1" = norealm ]; then
    keycloak_yes "It has no realm ol-hub: Keycloak would create that realm in it. Go on?" \
      || die "nothing was changed. $(kc_keep). To let the installer create the realm there: KEYCLOAK_MANAGE=true in $(basename "$CONF_FILE")"
  fi
  info "If your own Keycloak still runs on this database, stop it now, or set KEYCLOAK_URL to keep using it"
}
# On every install and start: a new IMAGE_KEYCLOAK would migrate your tables too, not only the first start
keycloak_version_ok() {
  local have want q
  have=$(psql_c "SELECT version FROM keycloak.migration_model ORDER BY update_time DESC LIMIT 1;") \
    || die "cannot read the Keycloak version in $KC_DB, so Keycloak is not started there. Nothing was changed"
  have=$(printf '%s\n' "$have" | sed -n '1s/^\([0-9]*\.[0-9]*\.[0-9]*\).*/\1/p')      # 26.8.2.redhat-00001 -> 26.8.2
  want=$(image_version "$IMAGE_KEYCLOAK" | tr ' ' '.')
  if [ -n "$want" ]; then
    [ "$have" != "$want" ] || return 0
    if [ -n "$have" ] && [ "$(printf '%s\n%s\n' "$have" "$want" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)" = "$have" ]; then
      die "its tables are from Keycloak $have, newer than $want in IMAGE_KEYCLOAK: Keycloak cannot go back. $(kc_keep)"
    fi
  elif keycloak_image_ran; then return 0; fi
  q="Its tables are from Keycloak ${have:-(unknown version)}: starting ${want:-$IMAGE_KEYCLOAK} migrates them, and there is no way back. Go on?"
  keycloak_yes "$q" \
    || die "nothing was changed. $(kc_keep). To let Keycloak migrate the tables: back up the database, then KEYCLOAK_MANAGE=true in $(basename "$CONF_FILE")"
}
keycloak_yes() {
  [ "$KEYCLOAK_MANAGE" = true ] && return 0
  interactive || { warn "${1% Go on?}"; return 1; }
  yes_no "$1" n
}

# hub-spa must allow every address a browser opens. In the installer's own realm: the Hub and every app, installed or
# not. In yours: only what this installation uses.
required_redirects() {
  if [ "$KC_MODE" = bundled ]; then
    printf '%s\n' "$PUBLIC_HUB_URL/*" "$PUBLIC_OL_CODE_URL/*" "$PUBLIC_OL_TERMINAL_URL/*" "$PUBLIC_OL_DATAIQ_BATCH_URL/*"
  else
    printf '%s\n' "$PUBLIC_HUB_URL/*"
    if in_list ol-code $SELECTED_APPS; then printf '%s\n' "$PUBLIC_OL_CODE_URL/*"; fi
    if in_list ol-terminal $SELECTED_APPS; then printf '%s\n' "$PUBLIC_OL_TERMINAL_URL/*"; fi
    if in_list ol-dataiq-batch $SELECTED_APPS; then printf '%s\n' "$PUBLIC_OL_DATAIQ_BATCH_URL/*"; fi
  fi
  printf '%s\n' "$EXTRA_REDIRECT_URIS" | tr ' \t' '\n\n' | sed '/^$/d'
}

# ---- look only ----------------------------------------------------------------------------------------------
kc_realm_url() { printf '%s' "$PUBLIC_KEYCLOAK_URL/auth/realms/ol-hub"; }
# relative paths: Git Bash's curl is a Windows program and knows neither /tmp nor /dev/null
kc_tmp_dir() { local d="generated/keycloak-$$"; rm -rf "$d"; mkdir -p "$d"; chmod 700 "$d" 2>/dev/null || true; echo "$d"; }
kc_missing() { KC_MISSING+=("$1|$2"); warn "missing: $1"; info "     fix: $2"; }
kc_unknown() { KC_UNKNOWN+=("$1|$2"); warn "could not check: $1"; info "     look there yourself: $2"; }
kc_said() { case $1 in 000|'') printf 'no answer' ;; *) printf 'HTTP %s' "$1" ;; esac; }   # kc_said <HTTP code>

hub_client_signin() {   # hub_client_signin <dir> -> HTTP code; the answer (hub-client's own token) in <dir>/out.json
  : > "$1/out.json"
  printf '%s' "$(secret KEYCLOAK_MANAGEMENT_CLIENT_SECRET)" \
    | curl_kc -o "$1/out.json" -w '%{http_code}' -d grant_type=client_credentials -d client_id=hub-client --data-urlencode "client_secret@-" \
        "$(kc_realm_url)/protocol/openid-connect/token" 2>/dev/null || true
}
kc_api() {   # kc_api <path under /admin/realms/ol-hub/> <dir> -> HTTP code; the answer in <dir>/out.json
  : > "$2/out.json"
  curl_kc -H @"$2/auth.hdr" -o "$2/out.json" -w '%{http_code}' "$PUBLIC_KEYCLOAK_URL/auth/admin/realms/ol-hub/$1" 2>/dev/null || true
}
kc_has() { tr -d '\n' < "$1/out.json" | grep -Eq "$2"; }   # kc_has <dir> <pattern>
# Does hub-spa accept this address? Asks for the login page as a browser does.
redirect_answer() {   # redirect_answer <uri> <dir> -> HTTP code (2xx, 3xx: accepted, 400: refused)
  curl_kc -o "$2/login.html" -w '%{http_code}' -G "$(kc_realm_url)/protocol/openid-connect/auth" \
    -d client_id=hub-spa -d response_type=code -d scope=openid -d code_challenge_method=S256 \
    -d code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM --data-urlencode "redirect_uri=$1" 2>/dev/null || true
}

# The realm as the Hub and the apps need it. Writes nothing there. 1 = the Hub cannot work with it at all.
keycloak_check() {
  local tmp code tok uri n=0 user rc=0 err
  KC_MISSING=(); KC_UNKNOWN=()
  if [ -n "$KC_CA_FILE" ] && ! grep -q 'BEGIN CERTIFICATE' "$KC_CA_FILE" 2>/dev/null; then
    kc_missing "KEYCLOAK_CA: there is no certificate (PEM) in $KC_CA_FILE" "KEYCLOAK_CA in $(basename "$CONF_FILE"): the file with the CA certificate that signed your Keycloak's certificate"
    return 1
  fi
  tmp=$(kc_tmp_dir)
  code=$(curl_kc -o "$tmp/realm.json" -w '%{http_code}' "$(kc_realm_url)" 2>"$tmp/err") || rc=$?
  if [ "$code" != 200 ]; then
    err=$(tr -d '\r' < "$tmp/err" | sed -n '1s/^curl: *//p')
    rm -rf "$tmp"
    case $code:$rc in
      404:*) kc_missing "there is no realm ol-hub at $(kc_realm_url)" "import the realm file: ./ol-hub-docker.sh keycloak-realm writes it" ;;
      *:51|*:60|*:77) kc_missing "this computer does not trust the certificate of $PUBLIC_KEYCLOAK_URL, so no password is sent there: $err" \
             "KEYCLOAK_CA in $(basename "$CONF_FILE"): the CA certificate (PEM) that signed your Keycloak's certificate, which must name this host and be in date" ;;
      *)     kc_missing "Keycloak does not answer at $(kc_realm_url) (${err:-$(kc_said "$code")})" "this computer must reach that address over HTTPS" ;;
    esac
    return 1
  fi
  ok "realm ol-hub answers at $PUBLIC_KEYCLOAK_URL/auth"
  code=$(hub_client_signin "$tmp")
  tok=$(json_str "$(cat "$tmp/out.json")" access_token)
  if [ -z "$tok" ]; then
    rm -rf "$tmp"
    case $code in
      200|400|401) kc_missing "client hub-client cannot sign in with the secret the Hub has" \
        "Clients > hub-client: Client authentication and Service accounts on; copy its secret (Credentials) to KEYCLOAK_CLIENT_SECRET in $(basename "$CONF_FILE"), then run ./ol-hub-docker.sh install" ;;
      *) kc_unknown "the sign-in of client hub-client ($(kc_said "$code"))" "the log of your Keycloak, then run this again" ;;
    esac
    return 1
  fi
  ok "client hub-client: secret accepted"
  printf 'Authorization: Bearer %s\n' "$tok" > "$tmp/auth.hdr"; unset tok
  code=$(kc_api "users?max=1" "$tmp")
  case $code in
    200) ok "client hub-client: may read users" ;;
    401) kc_missing "Keycloak refuses the Hub's administration calls (401): Team page, add user and change password fail" \
           "Clients > hub-client > Client scopes > Add client scope: kc-admin-api, as Default" ;;
    403) kc_missing "client hub-client may not manage users (HTTP 403)" \
           "Clients > hub-client > Service accounts roles > Assign role: realm-management manage-users, view-users, query-users, view-realm" ;;
    *)   kc_unknown "whether client hub-client may manage users ($(kc_said "$code"))" \
           "Clients > hub-client > Service accounts roles: realm-management manage-users, view-users, query-users, view-realm" ;;
  esac
  while IFS= read -r uri; do
    rc=$(redirect_answer "${uri%\*}" "$tmp")
    case $rc in
      2*|3*) n=$((n + 1)) ;;
      400) kc_missing "client hub-spa does not accept $uri: sign-in there ends with \"Invalid parameter: redirect_uri\"" \
             "Clients > hub-spa > Settings > Valid redirect URIs: add $uri" ;;
      *)   kc_unknown "whether client hub-spa accepts $uri ($(kc_said "$rc"))" "Clients > hub-spa > Settings > Valid redirect URIs" ;;
    esac
  done <<EOT
$(required_redirects)
EOT
  [ "$n" -eq 0 ] || ok "client hub-spa: $n address(es) accepted for sign-in"
  if [ "$code" = 200 ]; then
    code=$(kc_api users/profile "$tmp")
    if [ "$code" != 200 ]; then
      kc_unknown "whether the realm keeps the user attributes ol-tenantId, ol-company and ol-fullname ($(kc_said "$code"))" \
        "Realm settings > General > Unmanaged attributes: Enabled"
    elif ! kc_has "$tmp" '"unmanagedAttributePolicy" *: *"ENABLED"|"name" *: *"ol-tenantId"'; then
      kc_missing "the realm drops the user attributes ol-tenantId, ol-company and ol-fullname" \
        "Realm settings > General > Unmanaged attributes: Enabled"
    fi
    code=$(kc_api "clients?clientId=hub-spa" "$tmp")
    if [ "$code" != 200 ] || ! kc_has "$tmp" '"clientId" *: *"hub-spa"'; then     # 200 without it: hub-client may not see it
      [ "$code" != 200 ] || code="not visible to hub-client"
      case $code in [0-9]*) code=$(kc_said "$code") ;; esac
      kc_unknown "whether client hub-spa puts the tenant into the token ($code)" \
        "Clients > hub-spa > Client scopes > hub-spa-dedicated: a User Attribute mapper for ol-tenantId. To let the installer look: Clients > hub-client > Service accounts roles > Assign role: realm-management view-clients"
    elif ! kc_has "$tmp" '"user.attribute" *: *"ol-tenantId"'; then
      kc_missing "client hub-spa does not put the tenant into the token" \
        "Clients > hub-spa > Client scopes > hub-spa-dedicated: add User Attribute mappers as in the realm file (./ol-hub-docker.sh keycloak-realm)"
    fi
    code=$(kc_api "users/$HUB_ADMIN_ID" "$tmp")
    case $code in
      200) user=$(json_str "$(cat "$tmp/out.json")" username)
           if kc_has "$tmp" '"ol-tenantId" *: *\[ *"[^"]'; then ok "administrator '$user' is there and linked to a tenant"
           else kc_missing "administrator '$user' has no tenant" "Users > $user > Attributes: ol-tenantId = $(tenant_id_target)"; fi ;;
      404) kc_missing "the built-in administrator (user id $HUB_ADMIN_ID) is not in the realm" \
             "Realm settings > Action > Partial import: the realm file of ./ol-hub-docker.sh keycloak-realm, only its user $HUB_ADMIN_USER" ;;
      *)   kc_unknown "whether the built-in administrator (user id $HUB_ADMIN_ID) is in the realm ($(kc_said "$code"))" "Users > $HUB_ADMIN_USER > Attributes: ol-tenantId = $(tenant_id_target)" ;;
    esac
  else
    info "Not looked at yet: user attributes, the tenant in the token, the built-in administrator (hub-client has to read users first)"
  fi
  rm -rf "$tmp"
  n=$(( ${#KC_MISSING[@]} + ${#KC_UNKNOWN[@]} ))
  if [ "$n" -eq 0 ]; then ok "Keycloak has everything the Hub needs"
  else info "Nothing was changed in Keycloak. $n setting(s) to look at, see above; check again: ./ol-hub-docker.sh check-keycloak"; fi
  return 0
}

# The realm to import into your own Keycloak: the template with this installation's addresses, client secret and
# administrator filled in. It holds passwords: readable by you only, and in generated/ (never committed).
REALM_FILE=generated/realm-ol-hub.json
write_realm_file() {
  local uris user
  mkdir -p "$ROOT/generated"
  uris=$(required_redirects | sed 's/.*/"&"/' | tr '\n' ',' ); uris=${uris%,}
  user=$(hub_admin_json ",\"credentials\":[{\"type\":\"password\",\"value\":\"$(secret HUB_ADMIN_PASSWORD)\",\"temporary\":false}]")
  # Read by awk from the environment, so no secret is on a command line. The OpenLegacy login theme is only in the
  # OpenLegacy Keycloak image: without it here, Keycloak uses its own.
  ( umask 077; KC_USER=$user KC_URIS=$uris KC_SECRET=$(secret KEYCLOAK_MANAGEMENT_CLIENT_SECRET) awk '
      function put(line, mark, text,   i) { i = index(line, mark); return i ? substr(line, 1, i - 1) text substr(line, i + length(mark)) : line }
      { sub(/\r$/, "") }
      /^  "(login|account|admin|email)Theme":/ || /"login_theme":/ { next }
      { $0 = put($0, "\"${HUB_SPA_REDIRECT_URI}\"", ENVIRON["KC_URIS"]); $0 = put($0, "${KEYCLOAK_MANAGEMENT_CLIENT_SECRET}", ENVIRON["KC_SECRET"]); print }
      /^  "users": \[/ { print "    " ENVIRON["KC_USER"] "," }' "$ROOT/config/keycloak/realm-ol-hub.json" > "$ROOT/$REALM_FILE.tmp" ) \
    || die "could not write $REALM_FILE"
  mv "$ROOT/$REALM_FILE.tmp" "$ROOT/$REALM_FILE"; chmod 600 "$ROOT/$REALM_FILE" 2>/dev/null || true
  ok "realm file: $REALM_FILE"
}
realm_import_help() {
  cat <<EOT

     In your Keycloak ($PUBLIC_KEYCLOAK_URL/auth/admin), as an administrator:
       1. Realm drop-down > Create realm.
       2. Resource file: $REALM_FILE  (it brings the clients, roles and the user $HUB_ADMIN_USER).
       3. Create.
     The file holds passwords: delete it when the import is done.

EOT
}

# Your Keycloak must be ready before the Hub starts: the realm answers and takes the Hub's client secret
keycloak_ready_or_stop() {
  local realm_there
  while ! keycloak_check; do
    realm_there=true
    case ${KC_MISSING[0]:-} in "there is no realm"*) realm_there=false; write_realm_file; realm_import_help ;; esac
    interactive || die "Keycloak is not ready for the Hub (see above); nothing was changed there. Fix it and run ./ol-hub-docker.sh again: it continues here"
    # a new secret or KEYCLOAK_CA has to be read from install.conf, by a new run
    [ "$realm_there" = false ] || stop_here
    yes_no "     Done? Check again" y || stop_here
  done
}

# After the Hub is up: change the realm (managed), or look and report (not managed)
keycloak_apply() {
  if [ "$KC_MANAGED" = true ]; then
    spin "configuring the sign-in (Keycloak)" keycloak_sync || exit 1
    return 0
  fi
  section "Keycloak check (nothing is changed there)"
  keycloak_check || true
  admin_role_rows
}

# What the installer leaves to you, once more at the end
keycloak_summary() {
  local m
  [ "$KC_MANAGED" != true ] || return 0
  if [ ${#KC_UNKNOWN[@]} -gt 0 ]; then
    printf '\n  %sThe installer could not check %s Keycloak setting(s)%s:\n' "$C_YELLOW" "${#KC_UNKNOWN[@]}" "$C_RESET"
    for m in "${KC_UNKNOWN[@]}"; do printf '    - %s\n      look there yourself: %s\n' "${m%%|*}" "${m#*|}"; done
  fi
  [ ${#KC_MISSING[@]} -gt 0 ] || return 0
  printf '\n  %sKeycloak needs %s setting(s)%s that the installer does not change by itself:\n' "$C_YELLOW" "${#KC_MISSING[@]}" "$C_RESET"
  for m in "${KC_MISSING[@]}"; do printf '    - %s\n      fix: %s\n' "${m%%|*}" "${m#*|}"; done
  [ "$KC_MODE" = external ] || printf '    Or let the installer add them (it asks first):  ./ol-hub-docker.sh sync-keycloak\n'
}

# ---- change (only the installer's own realm, or after a clear yes) --------------------------------------------

# Container-side prelude: log in with a fresh per-call config (a cached session expires), then
# $K <subcommand> ... runs kcadm with it. (kcadm only accepts --config after the subcommand.)
KC_PRELUDE='
  C=$(mktemp /tmp/kcadm.XXXXXX); trap "rm -f $C" EXIT
  kc() { /opt/keycloak/bin/kcadm.sh "$@" --config "$C"; }
  /opt/keycloak/bin/kcadm.sh config credentials --config "$C" --server http://localhost:8080/auth \
    --realm master --user "$KC_BOOTSTRAP_ADMIN_USERNAME" --password "$KC_BOOTSTRAP_ADMIN_PASSWORD" >/dev/null 2>&1 \
    || { echo "kcadm login failed (Keycloak admin from secrets.env: KEYCLOAK_ADMIN_USER / KEYCLOAK_ADMIN_PASSWORD)" >&2; exit 1; }
  K=kc
'
kc_exec() {   # kc_exec '$K get ...'  (stdin is passed through)
  dc exec -T keycloak bash -c "$KC_PRELUDE$1" | tr -d '\r'
}

keycloak_sync() {
  section "Keycloak realm ol-hub"
  [ "$(health_status keycloak)" = healthy ] || wait_healthy keycloak
  kc_exec true >/dev/null 2>&1 < /dev/null \
    || die "Keycloak does not accept the administrator in secrets.env (KEYCLOAK_ADMIN_USER / KEYCLOAK_ADMIN_PASSWORD); the realm settings were not applied. Put an administrator of its realm master there, then run ./ol-hub-docker.sh install"

  # 1. hub-spa redirect URIs (union: existing ones are kept)
  local cid_ existing all json u
  cid_=$(kc_exec '$K get clients -r ol-hub -q clientId=hub-spa --fields id --format csv --noquotes' | sed -n 1p || true)
  [ -n "$cid_" ] || die "client hub-spa not found in realm ol-hub (./ol-hub-docker.sh logs keycloak)"
  json=$(kc_exec "\$K get clients/$cid_ -r ol-hub --fields redirectUris") || die "could not read the hub-spa redirect URIs; nothing was changed"
  existing=$(printf '%s' "$json" | tr -d '\n' \
              | sed -n 's/.*"redirectUris" *: *\[\([^]]*\)\].*/\1/p' | grep -o '"[^"]*"' | tr -d '"' || true)
  all=$( { printf '%s\n' "$existing"; required_redirects; } | grep -v -e '^$' -e '\${' -e '__' | awk '!seen[$0]++' || true)
  if [ "$all" = "$existing" ]; then
    info "hub-spa redirect URIs: nothing to add"
  else
    json="["
    while IFS= read -r u; do if [ -n "$u" ]; then json="$json\"$u\","; fi; done <<EOF
$all
EOF
    json="${json%,}]"
    printf '%s\n' "$json" | kc_exec "read -r J; \$K update clients/$cid_ -r ol-hub -s \"redirectUris=\$J\"" >/dev/null \
      || die "could not update the hub-spa redirect URIs"
    ok "hub-spa redirect URIs: $(printf '%s' "$all" | tr '\n' ' ')"
  fi

  # 2. the built-in admin: realm user "ol-hub" with the fixed id HUB_ADMIN_ID. Created by partial import, the
  #    only admin API that keeps a given id. On a re-run an existing user is left as it is (its password may
  #    have been changed since).
  if kc_exec "\$K get users/$HUB_ADMIN_ID -r ol-hub --fields id" >/dev/null 2>&1; then
    ok "user '$HUB_ADMIN_USER' exists"
  else
    printf '{"ifResourceExists":"SKIP","users":[%s]}' "$(hub_admin_json)" \
      | kc_exec '$K create partialImport -r ol-hub -f -' >/dev/null || true
    kc_exec "\$K get users/$HUB_ADMIN_ID -r ol-hub --fields id" >/dev/null 2>&1 \
      || die "could not create user '$HUB_ADMIN_USER' (id $HUB_ADMIN_ID). Is there another user named '$HUB_ADMIN_USER' or with the e-mail '$HUB_ADMIN_EMAIL'? Delete it in the Keycloak admin console and re-run."
    printf '%s\n' "$(secret HUB_ADMIN_PASSWORD)" \
      | kc_exec "read -r PW; \$K set-password -r ol-hub --userid $HUB_ADMIN_ID --new-password \"\$PW\"" >/dev/null \
      || die "could not set the password of user '$HUB_ADMIN_USER'"
    ok "user '$HUB_ADMIN_USER'${HUB_ADMIN_EMAIL:+ <$HUB_ADMIN_EMAIL>} created, tenant $(tenant_id_target) ($TENANT_ORGANIZATION)"
  fi

  # 3. hub-client's kc-admin-api scope, without which the Hub's Keycloak admin calls answer 401
  cid_=$(kc_exec '$K get clients -r ol-hub -q clientId=hub-client --fields id --format csv --noquotes' | sed -n 1p || true)
  [ -n "$cid_" ] || die "client hub-client not found in realm ol-hub (./ol-hub-docker.sh logs keycloak)"
  hub_client_admin_api_scope "$cid_"

  admin_role_rows
}

# The built-in admin as Keycloak imports it: hub_admin_json [more fields]
hub_admin_json() {
  local email=null
  [ -z "$HUB_ADMIN_EMAIL" ] || email="\"$HUB_ADMIN_EMAIL\""
  printf '%s' "{\"id\":\"$HUB_ADMIN_ID\",\"username\":\"$HUB_ADMIN_USER\",\"email\":$email,\"enabled\":true,\"emailVerified\":true,\"firstName\":\"ol\",\"lastName\":\"hub\",\"attributes\":{\"ol-tenantId\":[\"$(tenant_id_target)\"],\"ol-company\":[\"$TENANT_ORGANIZATION\"],\"ol-fullname\":[\"ol-hub\"]},\"realmRoles\":[\"uma_authorization\",\"offline_access\"],\"clientRoles\":{\"account\":[\"manage-account\",\"view-profile\"]}${1:-}}"
}

# The admin role rows, in the Hub's database and not in Keycloak (normally seeded already for the default tenant;
# added for any other TENANT_ID). Without them every backoffice / licence call answers 503 "Could not resolve the
# tenant role".
admin_role_rows() {
  local tid ds
  tid=$(tenant_id_target)
  ds="data_$(printf '%s' "$tid" | tr '-' '_')"
  psql_c "INSERT INTO auth.tenant_user_role (tenant_id, user_id, role) VALUES ('$tid', '$HUB_ADMIN_ID', 'admin') ON CONFLICT (tenant_id, user_id) DO NOTHING;
DO \$\$ BEGIN
  IF to_regclass('$ds.user_role') IS NOT NULL THEN
    INSERT INTO $ds.user_role (user_id, role) SELECT '$HUB_ADMIN_ID', 'admin'
    WHERE NOT EXISTS (SELECT 1 FROM $ds.user_role WHERE user_id = '$HUB_ADMIN_ID');
  END IF;
END \$\$;" >/dev/null || die "could not write the admin role of user '$HUB_ADMIN_USER'"
  ok "user '$HUB_ADMIN_USER' is admin of tenant $tid"
}

# Keycloak 26 gates the Admin REST API behind this scope, which carries the admin-URL audience the API demands.
# A client that came from a realm import never has it, and every call the Hub makes then answers 401.
hub_client_admin_api_scope() {   # $1 = hub-client id
  local sid have out
  printf '%s' "$1" | grep -Eqx '[0-9a-fA-F-]{36}' || die "unexpected client id for hub-client"
  out=$(kc_exec '$K get client-scopes -r ol-hub --fields id,name --format csv --noquotes') \
    || die "could not list the client scopes of realm ol-hub"
  sid=$(printf '%s\n' "$out" | sed -n 's/^\([^,]*\),kc-admin-api$/\1/p' | sed -n 1p)
  if [ -z "$sid" ]; then
    info "hub-client: this Keycloak has no kc-admin-api scope, so none is needed"
    return
  fi
  have=$(kc_exec "\$K get clients/$1/default-client-scopes -r ol-hub --fields name --format csv --noquotes" || true)
  if printf '%s\n' "$have" | grep -qx 'kc-admin-api'; then
    info "hub-client: already carries the kc-admin-api scope"
    return
  fi
  printf '%s' "$sid" | grep -Eqx '[0-9a-fA-F-]{36}' || die "unexpected client scope id for kc-admin-api"
  kc_exec "\$K update clients/$1/default-client-scopes/$sid -r ol-hub" >/dev/null \
    || die "could not give hub-client the kc-admin-api scope, without which every Keycloak admin call the Hub makes answers 401"
  ok "hub-client: kc-admin-api scope assigned (the Hub uses it from its next Keycloak token)"
}
