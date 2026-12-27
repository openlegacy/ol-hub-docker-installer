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
  if [ -n "$KEYCLOAK_URL" ]; then
    KC_MODE=external; KC_MANAGED=false
    KEYCLOAK_URL=${KEYCLOAK_URL%/}; KEYCLOAK_INTERNAL_URL=${KEYCLOAK_INTERNAL_URL%/}
    keycloak_url_ok "$KEYCLOAK_URL" || die "KEYCLOAK_URL: $KC_URL_ERR"
    [ -z "$KEYCLOAK_INTERNAL_URL" ] || keycloak_url_ok "$KEYCLOAK_INTERNAL_URL" || die "KEYCLOAK_INTERNAL_URL: $KC_URL_ERR"
    [ "$KEYCLOAK_MANAGE" != true ] || die "KEYCLOAK_MANAGE=true is not possible with KEYCLOAK_URL: the installer has no administrator access to your Keycloak"
    PUBLIC_KEYCLOAK_URL=${KEYCLOAK_URL%/auth}
    KC_INTERNAL_ORIGIN=${KEYCLOAK_INTERNAL_URL:-$KEYCLOAK_URL}; KC_INTERNAL_ORIGIN=${KC_INTERNAL_ORIGIN%/auth}
  else
    [ -z "$KEYCLOAK_INTERNAL_URL" ] || die "KEYCLOAK_INTERNAL_URL is only used together with KEYCLOAK_URL"
    KC_MODE=bundled; KC_INTERNAL_ORIGIN=$KC_BUNDLED_ORIGIN
    keycloak_managed
  fi
}
keycloak_managed() {
  case $KEYCLOAK_MANAGE:$KC_MODE in true:*|auto:bundled) KC_MANAGED=true ;; *) KC_MANAGED=false ;; esac
}
keycloak_gateway_host() { local h=${KC_INTERNAL_ORIGIN#https://}; printf '%s' "${h%%:*}"; }
keycloak_gateway_port() { local h=${KC_INTERNAL_ORIGIN#https://}; case $h in *:*) printf '%s' "${h##*:}" ;; *) printf 443 ;; esac; }

# Did this installer make the realm in this database? Decided once, before its Keycloak first starts there, and kept
# in secrets.env (KEYCLOAK_REALM_FROM), which lives as long as the installation. Without a record: a bundled database
# is the installer's, and so is one its Keycloak container ran on already (an install from before the record); any
# other Keycloak found in an external database is yours. Sets KC_MODE, KC_MANAGED.
keycloak_origin() {
  [ "$KC_MODE" != external ] || return 0
  local db rec from there
  if [ "$BUNDLED_DB" = true ]; then db=bundled; else db="$DB_HOST:$DB_PORT/$DB_NAME"; fi
  rec=$(secret KEYCLOAK_REALM_FROM)
  if [ "${rec#*@}" = "$db" ]; then from=${rec%%@*}
  else
    from=installer
    if [ "$BUNDLED_DB" != true ] && { [ -n "$rec" ] || [ -z "$(cid keycloak)" ]; }; then
      there=$(keycloak_in_db)
      case $there in
        none) ;;
        norealm) first_time_existing norealm; keycloak_version_ok ;;   # after the yes, realm ol-hub is one the installer makes
        *) from=existing; first_time_existing realm ;;
      esac
    fi
    set_secret KEYCLOAK_REALM_FROM "$from@$db"
  fi
  if [ "$from" = existing ]; then KC_MODE=existing; else KC_MODE=bundled; fi
  keycloak_managed
  [ "$KC_MODE:${1:-}" != existing:install ] || keycloak_version_ok
}

# What Keycloak left in the database: none | norealm (a Keycloak without realm ol-hub) | realm
keycloak_in_db() {
  local t
  t=$(psql_c "SELECT to_regclass('keycloak.realm') IS NOT NULL;") || die "cannot read the database $DB_HOST:$DB_PORT/$DB_NAME"
  [ "$t" = t ] || { echo none; return 0; }
  t=$(psql_c "SELECT CASE WHEN count(*) = 0 THEN 'none' WHEN bool_or(name = 'ol-hub') THEN 'realm' ELSE 'norealm' END FROM keycloak.realm;") \
    || die "cannot read Keycloak's tables in $DB_HOST:$DB_PORT/$DB_NAME"
  echo "$t"
}

# Before the installer's Keycloak starts on tables of yours: the two things Keycloak itself would change on that start
# (create realm ol-hub, migrate its tables to another version) need a clear yes. -y is not one: KEYCLOAK_MANAGE=true is.
kc_keep() { printf '%s' "To keep your Keycloak as it is, set KEYCLOAK_URL to its address (then nothing is started or changed there), or use another database (DB_NAME)"; }
first_time_existing() {   # first_time_existing realm|norealm
  warn "database $DB_HOST:$DB_PORT/$DB_NAME already holds a Keycloak that this installer did not install"
  if [ "$1" = norealm ]; then
    keycloak_yes "It has no realm ol-hub: Keycloak would create that realm in it. Go on?" \
      || die "nothing was changed. $(kc_keep). To let the installer create the realm there: KEYCLOAK_MANAGE=true in $(basename "$CONF_FILE")"
  fi
  info "If your own Keycloak still runs on this database, stop it now, or set KEYCLOAK_URL to keep using it"
}
# On every install: a new IMAGE_KEYCLOAK would migrate your tables too, not only the first start
keycloak_version_ok() {
  local have want
  have=$(psql_c "SELECT version FROM keycloak.migration_model ORDER BY update_time DESC LIMIT 1;" 2>/dev/null | sed -n 1p || true)
  want=$(image_version "$IMAGE_KEYCLOAK" | tr ' ' '.')
  if [ -n "$have" ] && [ "$have" != "$want" ]; then
    if [ -n "$want" ] && [ "$(printf '%s\n%s\n' "$have" "$want" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)" = "$have" ]; then
      die "its tables are from Keycloak $have, newer than $want in IMAGE_KEYCLOAK: Keycloak cannot go back. $(kc_keep)"
    fi
    keycloak_yes "Its tables are from Keycloak $have: starting ${want:-$IMAGE_KEYCLOAK} migrates them, and there is no way back. Go on?" \
      || die "nothing was changed. $(kc_keep). To let Keycloak migrate the tables: back up the database, then KEYCLOAK_MANAGE=true in $(basename "$CONF_FILE")"
  fi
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

hub_client_token() {   # -> stdout: hub-client's own token; empty when Keycloak refuses the secret
  printf '%s' "$(secret KEYCLOAK_MANAGEMENT_CLIENT_SECRET)" \
    | curl_hub -d grant_type=client_credentials -d client_id=hub-client --data-urlencode "client_secret@-" \
        "$(kc_realm_url)/protocol/openid-connect/token" \
    | sed -n 's/.*"access_token" *: *"\([^"]*\)".*/\1/p' || true
}
kc_api() {   # kc_api <path under /admin/realms/ol-hub/> <dir> -> HTTP code; the answer in <dir>/out.json
  : > "$2/out.json"
  curl_hub -H @"$2/auth.hdr" -o "$2/out.json" -w '%{http_code}' "$PUBLIC_KEYCLOAK_URL/auth/admin/realms/ol-hub/$1" 2>/dev/null || true
}
kc_has() { tr -d '\n' < "$1/out.json" | grep -Eq "$2"; }   # kc_has <dir> <pattern>
# Does hub-spa accept this address? Asks for the login page as a browser does.
redirect_accepted() {   # redirect_accepted <uri> <dir> -> 0 yes
  local code
  code=$(curl_hub -o "$2/login.html" -w '%{http_code}' -G "$(kc_realm_url)/protocol/openid-connect/auth" \
    -d client_id=hub-spa -d response_type=code -d scope=openid -d code_challenge_method=S256 \
    -d code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM --data-urlencode "redirect_uri=$1" 2>/dev/null || true)
  case $code in 2*|3*) return 0 ;; *) return 1 ;; esac
}

# The realm as the Hub and the apps need it. Writes nothing there. 1 = the Hub cannot work with it at all.
keycloak_check() {
  local tmp code tok uri n=0 user
  KC_MISSING=()
  tmp=$(kc_tmp_dir)
  code=$(curl_hub -o "$tmp/realm.json" -w '%{http_code}' "$(kc_realm_url)" 2>/dev/null || true)
  if [ "$code" != 200 ]; then
    rm -rf "$tmp"
    case $code in
      404) kc_missing "there is no realm ol-hub at $(kc_realm_url)" "import the realm file: ./ol-hub-docker.sh keycloak-realm writes it" ;;
      *)   kc_missing "Keycloak does not answer at $(kc_realm_url) (HTTP $code)" "this computer must reach that address over HTTPS" ;;
    esac
    return 1
  fi
  ok "realm ol-hub answers at $PUBLIC_KEYCLOAK_URL/auth"
  tok=$(hub_client_token)
  if [ -z "$tok" ]; then
    rm -rf "$tmp"
    kc_missing "client hub-client cannot sign in with the secret the Hub has" \
      "Clients > hub-client: Client authentication and Service accounts on; copy its secret (Credentials) to KEYCLOAK_CLIENT_SECRET in $(basename "$CONF_FILE"), then run ./ol-hub-docker.sh install"
    return 1
  fi
  ok "client hub-client: secret accepted"
  printf 'Authorization: Bearer %s\n' "$tok" > "$tmp/auth.hdr"; unset tok
  code=$(kc_api "users?max=1" "$tmp")
  case $code in
    200) ok "client hub-client: may read users" ;;
    401) kc_missing "Keycloak refuses the Hub's administration calls (401): Team page, add user and change password fail" \
           "Clients > hub-client > Client scopes > Add client scope: kc-admin-api, as Default" ;;
    *)   kc_missing "client hub-client may not manage users (HTTP $code)" \
           "Clients > hub-client > Service accounts roles > Assign role: realm-management manage-users, view-users, query-users, view-realm" ;;
  esac
  while IFS= read -r uri; do
    if redirect_accepted "${uri%\*}" "$tmp"; then n=$((n + 1))
    else kc_missing "client hub-spa does not accept $uri: sign-in there ends with \"Invalid parameter: redirect_uri\"" \
           "Clients > hub-spa > Settings > Valid redirect URIs: add $uri"; fi
  done <<EOT
$(required_redirects)
EOT
  [ "$n" -eq 0 ] || ok "client hub-spa: $n address(es) accepted for sign-in"
  if [ "$code" = 200 ]; then
    if [ "$(kc_api users/profile "$tmp")" = 200 ] \
       && ! kc_has "$tmp" '"unmanagedAttributePolicy" *: *"ENABLED"|"name" *: *"ol-tenantId"'; then
      kc_missing "the realm drops the user attributes ol-tenantId, ol-company and ol-fullname" \
        "Realm settings > General > Unmanaged attributes: Enabled"
    fi
    if [ "$(kc_api "clients?clientId=hub-spa" "$tmp")" = 200 ] && kc_has "$tmp" '"clientId" *: *"hub-spa"' \
       && ! kc_has "$tmp" '"user.attribute" *: *"ol-tenantId"'; then
      kc_missing "client hub-spa does not put the tenant into the token" \
        "Clients > hub-spa > Client scopes > hub-spa-dedicated: add User Attribute mappers as in the realm file (./ol-hub-docker.sh keycloak-realm)"
    fi
    case $(kc_api "users/$HUB_ADMIN_ID" "$tmp") in
      200) user=$(json_str "$(cat "$tmp/out.json")" username)
           if kc_has "$tmp" '"ol-tenantId" *: *\[ *"[^"]'; then ok "administrator '$user' is there and linked to a tenant"
           else kc_missing "administrator '$user' has no tenant" "Users > $user > Attributes: ol-tenantId = $(tenant_id_target)"; fi ;;
      404) kc_missing "the built-in administrator (user id $HUB_ADMIN_ID) is not in the realm" \
             "Realm settings > Action > Partial import: the realm file of ./ol-hub-docker.sh keycloak-realm, only its user $HUB_ADMIN_USER" ;;
    esac
  fi
  rm -rf "$tmp"
  if [ ${#KC_MISSING[@]} -eq 0 ]; then ok "Keycloak has everything the Hub needs"
  else info "Nothing was changed in Keycloak. ${#KC_MISSING[@]} setting(s) to look at, see above; check again: ./ol-hub-docker.sh check-keycloak"; fi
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
    case ${KC_MISSING[0]} in "there is no realm"*) realm_there=false; write_realm_file; realm_import_help ;; esac
    interactive || die "Keycloak is not ready for the Hub (see above); nothing was changed there. Fix it and run ./ol-hub-docker.sh again: it continues here"
    # a new secret has to be read from install.conf, by a new run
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
  [ "$KC_MANAGED" != true ] && [ ${#KC_MISSING[@]} -gt 0 ] || return 0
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
  existing=$(kc_exec "\$K get clients/$cid_ -r ol-hub --fields redirectUris" | tr -d '\n' \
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
