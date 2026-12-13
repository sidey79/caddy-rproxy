#!/usr/bin/env bash
set -euo pipefail

CADDYFILE="${1:-caddy/Caddyfile}"

if [[ ! -f "$CADDYFILE" ]]; then
  echo "ERROR: Caddyfile not found: $CADDYFILE" >&2
  exit 1
fi

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

has_fixed_string() {
  local pattern="$1"
  local file="$2"
  if command -v rg >/dev/null 2>&1; then
    rg -n --fixed-strings "$pattern" "$file" >/dev/null
  else
    grep -nF -- "$pattern" "$file" >/dev/null
  fi
}

require_pattern() {
  local pattern="$1"
  local msg="$2"
  if ! has_fixed_string "$pattern" "$CADDYFILE"; then
    fail "$msg"
  fi
}

asset_route_has() {
  local pattern="$1"
  awk '/handle @workflowAssets \{/{in_asset=1} in_asset {print} /handle @apiMe \{/{exit}' "$CADDYFILE" | grep -F -- "$pattern" >/dev/null
}

forbid_pattern() {
  local pattern="$1"
  local msg="$2"
  if has_fixed_string "$pattern" "$CADDYFILE"; then
    fail "$msg"
  fi
}

# Landing host must expose only narrow backup aliases and protect them via Authelia.
require_pattern "path /backup/status" "Missing landing alias /backup/status"
require_pattern "path /backup/names" "Missing landing alias /backup/names"
forbid_pattern "path /backup/*" "Broad /backup/* alias is forbidden on landing host"
require_pattern "rewrite * /webhook/backup/status-public" "Missing rewrite for /backup/status"
require_pattern "rewrite * /webhook/backup/names" "Missing rewrite for /backup/names"
require_pattern "handle @landingBackupStatus {" "Missing landingBackupStatus handle"
require_pattern "handle @landingBackupNames {" "Missing landingBackupNames handle"

# FHEM image auth must keep the original URL through Authelia before strip_prefix runs.
require_pattern "servers :443 {" "Missing HTTPS server configuration required for FHEM mTLS"
require_pattern "protocols h1 h2" "HTTP/3 must be disabled because FHEM uses client certificate authentication"
require_pattern "Keep auth before the static rewrite so Authelia sees the original FHEM URL." "Missing FHEM image auth ordering guard"
require_pattern "rewrite * /__fhem_backend/fhem{uri}" "Missing FHEM image backend fallback"
require_pattern "handle_path /__fhem_backend/* {" "Missing FHEM image backend proxy handler"

# Workflow host webhook protections must remain explicit.
require_pattern 'header X-Telegram-Bot-Api-Secret-Token {$TELEGRAM_WEBHOOK_SECRET}' 'Missing Telegram secret header matcher'
require_pattern "path /webhook/scanservjs/telegram/reissue /webhook-test/scanservjs/telegram/reissue" "Missing Telegram webhook path matcher"
require_pattern "handle @webhooksAuthelia {" "Missing Authelia webhook handling branch"
require_pattern "import authelia_forward_auth" "Missing authelia_forward_auth import"

# Quick structural sanity for webhook mTLS split (must both exist).
require_pattern "@webhooksMtls {" "Missing mTLS webhook matcher"
require_pattern "@webhooksAuthelia {" "Missing non-mTLS webhook matcher"

# Workflow assets must fall back to n8n only with mTLS or after Authelia. A broad
# file_server for /assets/* would shadow the n8n editor's versioned assets.
asset_route_has "@localWorkflowAsset file {path}" || fail "Missing local workflow asset matcher in asset route"
asset_route_has "handle @localWorkflowAsset {" || fail "Missing local workflow asset handler in asset route"
asset_route_has "handle @workflowMtls {" || fail "Missing mTLS workflow asset fallback in asset route"
asset_route_has "import authelia_forward_auth" || fail "Missing Authelia protection for non-mTLS workflow asset fallback"

# dms.* (Paperless) must be protected by Authelia.
dms_block="$(awk '/^dms\.\{\$CADDY_SUBDOMAIN\} \{/{in_dms=1} in_dms {print} in_dms && /^\}/{exit}' "$CADDYFILE")"
grep -Eq 'import authelia_forward_auth( |$)' <<<"$dms_block" \
  || fail "dms block must import authelia_forward_auth"
grep -Fq 'request_header -X-Proxy-Auth' <<<"$dms_block" \
  || fail "dms block must strip X-Proxy-Auth before the upstream"

echo "Auth endpoint policy checks passed: $CADDYFILE"
