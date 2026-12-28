#!/usr/bin/env bash
# Tenant + licences:
#
# 1. seed_tenant - always. A fresh Hub creates no tenant (and no route creates one), so the installer inserts
#    the ACTIVE operational.tenant row by SQL, right after the Hub migration. Default id: the built-in tenant
#    4a6bfc5d... whose admin (Keycloak user ol-hub, 9a780e8b...) OL-Integration seeds in data_<tenant> at boot,
#    so the row must exist before OL-Integration first starts.
#
# 2. activate_license - the master licence (required unless EDGE_LICENSE_ONLY=true). It is activated through the Hub, not by SQL:
#    PUT /backoffice/api/v1/tenants/<id>/license {"license": "<JWT>"} as the admin ol-hub (the shell's licence
#    screen calls the same route). The Hub verifies the signature, refuses expired or non-MASTER licences and
#    stores it. Runs after the apps are up, when the admin role resolves.
#    The calls go from this computer to the proxy (curl --resolve <host>:<port>:127.0.0.1), so no DNS is needed.
#
# 3. store_edge_license - when EDGE_LICENSE_FILE is set: PUT .../tenants/<id>/edge-license {"license": "OL1..."}
#    as the same admin. The Hub verifies the OL Edge signature and expiry and keeps it on the tenant row.

tenant_id_target() { echo "${CONF_TENANT_ID:-$DEFAULT_TENANT_ID}"; }

b64url_decode() {
  local s; s=$(tr '_-' '/+')
  while [ $((${#s} % 4)) -ne 0 ]; do s="$s="; done
  printf '%s' "$s" | base64 -d 2>/dev/null || printf '%s' "$s" | base64 -D 2>/dev/null
}
json_str() { printf '%s' "$1" | tr -d '\n' | sed -n "s/.*\"$2\" *: *\"\([^\"]*\)\".*/\1/p"; }
json_num() { printf '%s' "$1" | tr -d '\n' | sed -n "s/.*\"$2\" *: *\([0-9][0-9]*\).*/\1/p"; }

# Check a licence file locally. 0 = usable (LIC_JWT, LIC_ID, LIC_EXP, LIC_GRACE set); 1 = not (LIC_ERR says why).
check_license() {
  local file=$1 payload f
  LIC_ERR=""
  [ -f "$file" ] || { LIC_ERR="File not found: $file"; return 1; }
  LIC_JWT=$(tr -d ' \r\n\t' < "$file")
  printf '%s' "$LIC_JWT" | grep -Eq '^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$' \
    || { LIC_ERR="$file is not a licence key (it should be the .jwt file from OpenLegacy)"; return 1; }
  payload=$(printf '%s' "$LIC_JWT" | cut -d. -f2 | b64url_decode || true)
  [ -n "$payload" ] || { LIC_ERR="The licence in $file cannot be read (is the file complete?)"; return 1; }
  printf '%s' "$payload" | grep -Eq '"licenseType" *: *"MASTER"' \
    || { LIC_ERR="$file is not a master licence. Ask OpenLegacy for the master-licence key."; return 1; }
  for f in masterLicenseId expirationDate gracePeriodDays tenantId issueDate; do
    printf '%s' "$payload" | grep -q "\"$f\"" || { LIC_ERR="The licence in $file has no $f - ask OpenLegacy for a new one"; return 1; }
  done
  LIC_ID=$(json_str "$payload" masterLicenseId)
  LIC_EXP=$(json_str "$payload" expirationDate); LIC_GRACE=$(json_num "$payload" gracePeriodDays)
  return 0
}

# Check MASTER_LICENSE_FILE (stops on a bad file) and show what it is
read_license() {
  check_license "$MASTER_LICENSE_FILE" || die "$LIC_ERR"
  info "licence $LIC_ID: expires ${LIC_EXP:-?}, grace period ${LIC_GRACE:-?} days"
  case $LIC_EXP in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]*)
      if [ "$(printf '%s' "$LIC_EXP" | cut -c1-10)" \< "$(date -u +%Y-%m-%d)" ]; then
        warn "the licence expired on $LIC_EXP - the Hub accepts it only within its ${LIC_GRACE:-?}-day grace period"
      fi ;;
  esac
}

# Keep the licence in this folder as master-license.jwt, so re-runs and upgrades always find it
keep_license_file() {   # keep_license_file <file>
  local dest="$ROOT/master-license.jwt"
  if [ "$1" != "$dest" ]; then
    if [ -f "$dest" ] && ! cmp -s "$1" "$dest"; then mv "$dest" "$dest.previous"; fi
    cp "$1" "$dest"
    [ "${QUIET_LICENSE:-false}" = true ] || info "licence copied to master-license.jwt in this folder"
  fi
  chmod 600 "$dest" 2>/dev/null || true
  MASTER_LICENSE_FILE=$dest
  # during the first questions install.conf does not exist yet: they save it when all are answered
  if [ "${CONF_EXISTS:-true}" = true ]; then set_conf MASTER_LICENSE_FILE ./master-license.jwt; fi
}

# Ask for the licence file until a usable one is given (3 empty answers: stop)
ask_license() {
  interactive || die "A master licence is required: put the .jwt file from OpenLegacy in this folder as master-license.jwt and run again."
  local def="" f empty=0 found
  if [ -f "$ROOT/master-license.jwt" ]; then def=./master-license.jwt
  else
    found=$(cd "$ROOT" && ls -1 ./*.jwt 2>/dev/null || true)
    [ "$(printf '%s\n' "$found" | grep -c .)" = 1 ] && def=$found
  fi
  echo "     The .jwt file you received from OpenLegacy. Easiest: copy it into this"
  echo "     folder first. You can also type its full path, or drag the file in here."
  echo
  while :; do
    ask f "     Licence file" "$def"
    f=$(printf '%s' "$f" | sed "s/^[\"']//; s/[\"']\$//")
    if [ -z "$f" ]; then
      empty=$((empty + 1))
      [ "$empty" -lt 3 ] || die "The installation needs the master licence. Ask OpenLegacy for it, then run ./ol-hub-docker.sh again."
      echo "     The installation cannot start without the licence file."
      continue
    fi
    if [ "$f" = "$def" ]; then f="$ROOT/${f#./}"; else f=$(abs_path "$f" || true); fi
    if check_license "$f"; then break; fi
    echo "     $LIC_ERR"
  done
  printf '     %sOK%s  master licence, valid until %s\n' "$C_GREEN" "$C_RESET" "${LIC_EXP%%T*}"
  QUIET_LICENSE=true keep_license_file "$f"
}

# The installer does not start without a usable licence
require_license() {
  local f=$MASTER_LICENSE_FILE
  if [ -z "$f" ] && [ -f "$ROOT/master-license.jwt" ]; then f="$ROOT/master-license.jwt"; fi
  if [ -n "$f" ]; then
    f=$(native_path "$f")
    case $f in /*|[A-Za-z]:*) ;; *) f="$(cd "$(dirname "$CONF_FILE")" && pwd)/${f#./}" ;; esac
    if check_license "$f"; then keep_license_file "$f"; return 0; fi
    warn "$LIC_ERR"
  else
    warn "No master licence yet (MASTER_LICENSE_FILE in install.conf)."
  fi
  section "Master licence (required)"
  ask_license
}

# 1. The ACTIVE tenant row (idempotent)
seed_tenant() {
  section "Tenant"
  local tid contact st
  tid=$(tenant_id_target)
  contact=${TENANT_CONTACT:-$HUB_ADMIN_USER}
  psql_stdin -v "tid=$tid" -v "org=$TENANT_ORGANIZATION" -v "contact=$contact" >/dev/null <<'SQL' \
    || die "could not write the tenant (did the Hub migration run? ./ol-hub-docker.sh logs ol-hub-migrate)"
INSERT INTO operational.tenant (id, organization, contact_person, created_at, status, update_status_at, update_at)
VALUES (:'tid'::uuid, :'org', :'contact', now(), 'ACTIVE', now(), now())
ON CONFLICT (id) DO NOTHING;
SQL
  st=$(psql_c "SELECT status FROM operational.tenant WHERE id = '$tid';" | sed -n 1p || true)
  [ -n "$st" ] || die "tenant $tid was not written"
  [ "$st" = ACTIVE ] || warn "tenant $tid exists with status $st (not ACTIVE) - left as it is"
  ok "tenant $tid ($st, $TENANT_ORGANIZATION)"
}

# Licence state of the tenant -> "<licence id>|<expiry>" or "" (used by status)
tenant_license() {
  psql_c "SELECT coalesce(m.id::text,'none') || '|' || coalesce(to_char(m.expiration_date AT TIME ZONE 'UTC','YYYY-MM-DD'),'') FROM operational.tenant t LEFT JOIN operational.master_license m ON m.id = t.master_license_id WHERE t.id = '$(tenant_id_target)';" 2>/dev/null | sed -n 1p || true
}

curl_hub() {   # curl to the Hub: its public name resolved to this computer (no DNS needed)
  curl -sk --max-time 60 --resolve "$HUB_HOST:$HTTPS_PORT:127.0.0.1" "$@"
}
# curl to Keycloak. The bundled one is this computer too. Yours (KEYCLOAK_URL) is somewhere else, even when it has the
# name the bundled one would get: passwords go there over the network, so its certificate is always checked.
curl_kc() {
  local revoke=""
  if [ "${KC_MODE:-bundled}" != external ]; then
    curl -sk --max-time 60 --resolve "$KEYCLOAK_HOST:$HTTPS_PORT:127.0.0.1" "$@"
    return
  fi
  # Windows' own TLS (Git Bash's curl) refuses a private CA that publishes no revocation list. Like a browser, go on then.
  case $(curl --version 2>/dev/null) in *[Ss]channel*) revoke=--ssl-revoke-best-effort ;; esac
  if [ -n "$KC_CA_FILE" ]; then curl -sS --max-time 60 $revoke --cacert "$(native_file "$KC_CA_FILE")" "$@"
  else curl -sS --max-time 60 $revoke "$@"; fi
}

# Admin token for user ol-hub (hub-spa password grant) -> stdout. Never printed by callers.
admin_token() {
  printf "%s" "$(secret HUB_ADMIN_PASSWORD)" | curl_kc -d grant_type=password -d client_id=hub-spa -d "username=$HUB_ADMIN_USER" \
    --data-urlencode "password@-" "$PUBLIC_KEYCLOAK_URL/auth/realms/ol-hub/protocol/openid-connect/token" 2>/dev/null \
    | sed -n 's/.*"access_token" *: *"\([^"]*\)".*/\1/p' || true
}

# PUT <dir>/body.json to the Hub as the admin -> HUB_PUT_CODE, the answer in <dir>/out.json
hub_put_as_admin() {   # hub_put_as_admin <path> <dir>
  local tok i
  for i in 1 2 3 4 5 6; do   # the admin role may take a moment to resolve right after the apps start
    tok=$(admin_token)
    if [ -z "$tok" ]; then
      if [ "$KC_MANAGED" != true ]; then   # your own realm: its ol-hub user has a password only you know
        warn "the installer cannot sign in as '$HUB_ADMIN_USER': your Keycloak has another password for it, no such user, or did not answer (see above)"
        HUB_PUT_CODE=no-sign-in; return 0
      fi
      [ "$i" -lt 6 ] && { info "  no sign-in token from $PUBLIC_KEYCLOAK_URL yet - retrying in 10s ($i/6)"; sleep 10; continue; }
      rm -rf "$2"; die "user '$HUB_ADMIN_USER' cannot sign in at $PUBLIC_KEYCLOAK_URL (./ol-hub-docker.sh sync-keycloak, then ./ol-hub-docker.sh activate-license)"
    fi
    printf 'Authorization: Bearer %s\n' "$tok" > "$2/auth.hdr"
    HUB_PUT_CODE=$(curl_hub -o "$2/out.json" -w '%{http_code}' -X PUT -H @"$2/auth.hdr" -H 'Content-Type: application/json' \
      --data-binary @"$2/body.json" "$PUBLIC_HUB_URL$1" || true)
    rm -f "$2/auth.hdr"
    case $HUB_PUT_CODE in 2*) break ;; 503|000|502|504) ;; *) break ;; esac   # 4xx: refused for good
    info "  the Hub answered $HUB_PUT_CODE - retrying in 10s ($i/6)"; sleep 10
  done
  unset tok
}

hub_put_error() {   # hub_put_error <dir>: the Hub's message, at most 300 characters
  local out msg; out=$(cat "$1/out.json" 2>/dev/null || true)
  msg=$(json_str "$out" detailedMessage)
  [ -n "$msg" ] || msg=$(json_str "$out" message)
  printf '%s' "$msg" | cut -c1-300
}

# relative path inside this folder: Git Bash's curl is a Windows program and cannot open /tmp paths
licence_tmp_dir() { local d="generated/licence-$$"; rm -rf "$d"; mkdir -p "$d"; chmod 700 "$d" 2>/dev/null || true; echo "$d"; }

# 2. and 3. Licences through the Hub (idempotent)
activate_license() {
  if [ -n "$MASTER_LICENSE_FILE" ]; then
    activate_master_license
  elif [ "$EDGE_LICENSE_ONLY" != true ]; then
    warn "No licence file (MASTER_LICENSE_FILE) - the Hub runs without a licence. Add it later: ./ol-hub-docker.sh activate-license <file>"
  fi
  store_edge_license
}

activate_master_license() {
  section "Master licence"
  read_license
  local tid owner linked tmp msg row
  tid=$(tenant_id_target)

  # One licence, one tenant
  owner=$(psql_c "SELECT tenant_id FROM operational.master_license WHERE id = '$LIC_ID';" | sed -n 1p || true)
  if [ -n "$owner" ] && [ "$owner" != "$tid" ]; then
    die "licence $LIC_ID is already used by tenant $owner - a tenant needs its own licence (or set TENANT_ID=$owner)"
  fi
  # Already active for this tenant: nothing to do (no admin login needed)
  linked=$(psql_c "SELECT to_char(m.expiration_date AT TIME ZONE 'UTC','YYYY-MM-DD') FROM operational.tenant t JOIN operational.master_license m ON m.id = t.master_license_id WHERE t.id = '$tid' AND m.id = '$LIC_ID';" | sed -n 1p || true)
  if [ -n "$linked" ]; then
    ok "licence $LIC_ID is already active (expires $linked)"
    return 0
  fi

  if ! command -v curl >/dev/null 2>&1; then
    warn "curl is not installed here: activate the licence in the Hub instead (sign in as $HUB_ADMIN_USER, licence screen, paste the contents of $MASTER_LICENSE_FILE)"
    return 0
  fi
  tmp=$(licence_tmp_dir)
  printf '{"license":"%s"}' "$LIC_JWT" > "$tmp/body.json"
  hub_put_as_admin "/backoffice/api/v1/tenants/$tid/license" "$tmp"
  if [ "$HUB_PUT_CODE" = no-sign-in ]; then
    rm -rf "$tmp"
    warn "the licence is not active yet: sign in to $PUBLIC_HUB_URL as an administrator and activate $(basename "$MASTER_LICENSE_FILE") there"
    return 0
  fi
  if [ "${HUB_PUT_CODE#2}" = "$HUB_PUT_CODE" ]; then
    msg=$(hub_put_error "$tmp")
    rm -rf "$tmp"
    die "the Hub refused the licence: HTTP $HUB_PUT_CODE${msg:+ - $msg}. $([ "$CMD" = install ] && echo "The apps were not started. ")Check the licence file with OpenLegacy (a master licence for this installation), then run ./ol-hub-docker.sh again."
  fi
  rm -rf "$tmp"

  row=$(tenant_license)
  [ "${row%%|*}" = "$LIC_ID" ] || die "the Hub accepted the licence but tenant $tid is linked to '${row%%|*}'"
  ok "licence $LIC_ID activated (expires ${row#*|})"
}

check_edge_license() {   # check_edge_license <file>: 0 = usable (EDGE_LIC set); 1 = not (LIC_ERR says why)
  LIC_ERR=""
  [ -f "$1" ] || { LIC_ERR="File not found: $1"; return 1; }
  EDGE_LIC=$(tr -d ' \r\n\t' < "$1")
  printf '%s' "$EDGE_LIC" | grep -Eq '^OL1\.[A-Za-z0-9._-]+$' \
    || { LIC_ERR="$1 is not an offline OL Edge licence (OL1.<...>), the only kind the Hub stores"; return 1; }
}

read_edge_license() { check_edge_license "$EDGE_LICENSE_FILE" || die "EDGE_LICENSE_FILE: $LIC_ERR"; }

# First run with EDGE_LICENSE_ONLY=true: the OL Edge licence file (empty: none yet, stored later)
ask_edge_license() {
  local def="" f
  if [ -n "$EDGE_LICENSE_FILE" ]; then def=$EDGE_LICENSE_FILE; elif [ -f "$ROOT/edge-license.txt" ]; then def=./edge-license.txt; fi
  echo "     The file with the tenant's OL Edge licence (OL1.<...>). Empty: none yet."
  echo
  while :; do
    ask f "     OL Edge licence file" "$def"
    f=$(printf '%s' "$f" | sed "s/^[\"']//; s/[\"']\$//")
    if [ -z "$f" ]; then
      warn "No OL Edge licence: the tenant runs on none until you set EDGE_LICENSE_FILE and run ./ol-hub-docker.sh create-tenant"
      EDGE_LICENSE_FILE=""; return 0
    fi
    if [ "$f" = ./edge-license.txt ]; then f="$ROOT/edge-license.txt"; else f=$(abs_path "$f" || true); fi
    if check_edge_license "$f"; then EDGE_LICENSE_FILE=$f; return 0; fi
    echo "     $LIC_ERR"
    interactive || die "EDGE_LICENSE_FILE: $LIC_ERR"
  done
}

# same, differs, or unknown when the row cannot be read. Compared here: the licence never goes into SQL.
edge_license_state() {   # edge_license_state <tenant>
  local r
  r=$(psql_c "SELECT 'v:' || coalesce(edge_license, '') FROM operational.tenant WHERE id = '$1';" 2>/dev/null | sed -n 1p) || r=""
  case $r in
    v:*) if [ "${r#v:}" = "$EDGE_LIC" ]; then echo same; else echo differs; fi ;;
    *) echo unknown ;;
  esac
}

# Is an OL Edge licence stored? yes, no, or unknown (e.g. a Hub without the column). Never reads the value.
tenant_edge_license_set() {
  local r
  r=$(psql_c "SELECT (edge_license IS NOT NULL)::text FROM operational.tenant WHERE id = '$(tenant_id_target)';" 2>/dev/null | sed -n 1p) || r=""
  case $r in true) echo yes ;; false) echo no ;; *) echo unknown ;; esac
}

# IMAGE_HUB's tag is 4.0.5 or older (no switch, no edge-license route). A digest or other tag: no.
hub_image_predates_edge_license() {
  local v IFS=.
  v=$(printf '%s' "${IMAGE_HUB##*:}" | sed -n 's/^\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')
  [ -n "$v" ] || return 1
  set -- $v
  [ "$1" -lt 4 ] || { [ "$1" -eq 4 ] && [ "$2" -eq 0 ] && [ "$3" -le 5 ]; }
}

# 3. The tenant's OL Edge licence through the Hub (idempotent)
store_edge_license() {
  if [ -z "$EDGE_LICENSE_FILE" ]; then
    [ "$EDGE_LICENSE_ONLY" != true ] || warn "EDGE_LICENSE_FILE not set - the tenant has no OL Edge licence and runs on none; set it and run ./ol-hub-docker.sh create-tenant"
    return 0
  fi
  section "OL Edge licence"
  read_edge_license
  local tid tmp msg
  tid=$(tenant_id_target)
  if [ "$(edge_license_state "$tid")" = same ]; then
    ok "OL Edge licence from $EDGE_LICENSE_FILE already stored for tenant $tid - skipped"
    return 0
  fi
  command -v curl >/dev/null 2>&1 || die "curl is not installed here: it is needed to store the OL Edge licence"
  tmp=$(licence_tmp_dir)
  printf '{"license":"%s"}' "$EDGE_LIC" > "$tmp/body.json"
  hub_put_as_admin "/backoffice/api/v1/tenants/$tid/edge-license" "$tmp"
  if [ "$HUB_PUT_CODE" = no-sign-in ]; then
    rm -rf "$tmp"
    warn "the OL Edge licence is not stored yet: sign in to $PUBLIC_HUB_URL as an administrator and store it there"
    return 0
  fi
  if [ "${HUB_PUT_CODE#2}" = "$HUB_PUT_CODE" ]; then
    msg=$(hub_put_error "$tmp")
    rm -rf "$tmp"
    local stopped=""; [ "$CMD" != install ] || stopped=" The apps were not started."
    [ "$HUB_PUT_CODE" != 404 ] || die "storing the OL Edge licence failed: HTTP 404 - the Hub image has no edge-license route (it needs a Hub newer than 4.0.5: IMAGE_HUB)${msg:+ - $msg}.$stopped"
    die "storing the OL Edge licence failed: HTTP $HUB_PUT_CODE${msg:+ - $msg}.$stopped"
  fi
  rm -rf "$tmp"
  case $(edge_license_state "$tid") in
    same) ok "OL Edge licence from $EDGE_LICENSE_FILE stored for tenant $tid" ;;
    unknown) warn "the Hub accepted the OL Edge licence (HTTP $HUB_PUT_CODE), but tenant $tid could not be read back to confirm it" ;;
    *) die "the Hub accepted the OL Edge licence but tenant $tid holds a different one" ;;
  esac
}
