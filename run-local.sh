#!/usr/bin/env bash
# =============================================================================
#  run-local.sh - run the runtime update jobs locally (Linux / macOS / Git Bash)
#
#    ./run-local.sh minor            # minor+patch job, then e-mail
#    ./run-local.sh major            # major job, then e-mail
#    ./run-local.sh both             # minor, then major (two PRs per repo), e-mail after each
#    ./run-local.sh email minor      # only (re)send the e-mail of the last minor run
#    ./run-local.sh check            # check tools and settings, run nothing
#
#  Settings: .env in this folder (copy .env.example). Variables exported in the shell win over .env.
# =============================================================================
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"
ENV_FILE="${ENV_FILE:-$ROOT/.env}"

c_ok=$'\e[32m'; c_w=$'\e[33m'; c_e=$'\e[31m'; c_0=$'\e[0m'; [[ -t 1 ]] || { c_ok=""; c_w=""; c_e=""; c_0=""; }
ok()   { printf '%s[ OK ]%s %s\n' "$c_ok" "$c_0" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$c_w" "$c_0" "$*"; }
err()  { printf '%s[FAIL]%s %s\n' "$c_e" "$c_0" "$*"; }

# ---- load .env without overriding variables already exported in the shell ----
load_env() {
  [[ -f "$ENV_FILE" ]] || { warn "no $ENV_FILE - using exported variables only (cp .env.example .env)"; return; }
  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    key="${BASH_REMATCH[2]}"; val="${BASH_REMATCH[3]}"
    if [[ "$val" =~ ^\"(.*)\"[[:space:]]*(#.*)?$ ]]; then val="${BASH_REMATCH[1]}"
    elif [[ "$val" =~ ^\'(.*)\'[[:space:]]*(#.*)?$ ]]; then val="${BASH_REMATCH[1]}"
    else val="${val%%[[:space:]]#*}"; val="${val%"${val##*[![:space:]]}"}"; fi
    [[ -n "${!key+x}" ]] && continue          # already set in the shell -> keep
    export "$key=$val"
  done < "$ENV_FILE"
  ok "settings loaded from $ENV_FILE"
}

PY=""
check() {
  local bad=0 t
  for t in git curl jq awk sed sort base64; do
    command -v "$t" >/dev/null 2>&1 && ok "$t" || { err "missing: $t"; bad=1; }
  done
  (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 3) )) && ok "bash $BASH_VERSION" || { err "bash 4.3+ required"; bad=1; }
  for t in python3 python py; do command -v "$t" >/dev/null 2>&1 && "$t" -c 'import sys; sys.exit(sys.version_info < (3, 8))' 2>/dev/null && { PY="$t"; break; }; done
  [[ -n "$PY" ]] && ok "python: $PY" || { err "python 3.8+ missing"; bad=1; }
  [[ -n "$PY" ]] && { "$PY" -c 'import openpyxl' 2>/dev/null && ok "openpyxl (Excel in/out)" || warn "openpyxl missing - only .csv list and CSV summary (pip install openpyxl)"; }
  command -v gcloud >/dev/null 2>&1 && ok "gcloud (Cloud Run runtime list)" || warn "gcloud missing - runtime list from endoflife data"
  if [[ -n "${REPO_LIST:-}" ]]; then [[ -f "$REPO_LIST" ]] && ok "repo list: $REPO_LIST" || { err "REPO_LIST not found: $REPO_LIST"; bad=1; }
  elif [[ -f config/repositories.xlsx ]]; then ok "repo list: config/repositories.xlsx"
  elif [[ -f config/repositories.csv ]]; then ok "repo list: config/repositories.csv"
  else err "no config/repositories.xlsx or .csv"; bad=1; fi
  if [[ "${DRY_RUN:-true}" != "true" ]]; then
    [[ -n "${GITHUB_TOKEN:-}" ]] && ok "GITHUB_TOKEN set" || warn "GITHUB_TOKEN empty - only repos with their own Token_Name can be pushed"
  else ok "DRY_RUN=true - no push / PR"; fi
  if [[ "${SEND_EMAIL:-true}" == "true" && "${EMAIL_TEST_MODE:-false}" != "true" ]]; then
    local v; for v in ACS_ENDPOINT ACS_ACCESS_KEY ACS_SENDER TEAM_EMAIL; do
      if [[ "$v" != TEAM_EMAIL && -n "${ACS_CONNECTION_STRING:-}" && "$v" != ACS_SENDER ]]; then continue; fi
      [[ -n "${!v:-}" && "${!v}" != *"<"* ]] && ok "$v set" || { err "$v missing (or still a placeholder)"; bad=1; }
    done
  else ok "e-mail: $([[ "${SEND_EMAIL:-true}" != "true" ]] && echo off || echo 'test mode (print only)')"; fi
  return $bad
}

gcp_login() {
  [[ -n "${GOOGLE_APPLICATION_CREDENTIALS:-}" && -f "${GOOGLE_APPLICATION_CREDENTIALS}" ]] || return 0
  command -v gcloud >/dev/null 2>&1 || return 0
  export CLOUDSDK_CONFIG="$ROOT/.gcloud"
  gcloud auth activate-service-account --key-file="$GOOGLE_APPLICATION_CREDENTIALS" --quiet >/dev/null 2>&1 && ok "gcloud: service account activated (workspace only)"
  [[ -n "${GCP_PROJECT:-}" ]] && gcloud config set project "$GCP_PROJECT" --quiet >/dev/null 2>&1
}

run_job() {   # minor|major -> exit code of the script
  local job="$1" script
  case "$job" in
    minor) script="runtime-minor-patch/minor-runtime-update.sh" ;;
    major) script="runtime-major/major-runtime-update.sh" ;;
  esac
  echo; ok "running $script"
  bash "$ROOT/$script" ${REPO_LIST:+"$REPO_LIST"}
}

send_mail() {   # minor|major
  local dir; [[ "$1" == "minor" ]] && dir="reports/minor-patch" || dir="reports/major"
  [[ "${SEND_EMAIL:-true}" == "true" ]] || { warn "SEND_EMAIL=false - no e-mail"; return 0; }
  [[ -f "$dir/summary.properties" ]] || { warn "no report data in $dir - no e-mail"; return 0; }
  echo; ok "e-mail for $dir ($([[ "${EMAIL_TEST_MODE:-false}" == "true" ]] && echo 'TEST MODE - nothing is sent' || echo 'via ACS'))"
  "$PY" "$ROOT/acs-email-sender.py" --report-dir "$dir"
}

main() {
  local cmd="${1:-}" rc=0 r
  [[ -z "$cmd" ]] && { sed -n '3,12p' "$0"; exit 1; }
  load_env
  echo "---- checks ----"
  if ! check; then err "fix the items above first"; exit 2; fi
  [[ "$cmd" == "check" ]] && exit 0
  gcp_login
  case "$cmd" in
    minor|major)
      run_job "$cmd"; rc=$?
      send_mail "$cmd" || { warn "e-mail failed"; (( rc == 0 )) && rc=3; } ;;
    both)
      for j in minor major; do
        run_job "$j"; r=$?; (( r > rc )) && rc=$r
        send_mail "$j" || { warn "e-mail failed"; (( rc == 0 )) && rc=3; }
      done ;;
    email)
      send_mail "${2:-minor}"; rc=$? ;;
    *) err "unknown command '$cmd' (minor | major | both | email <minor|major> | check)"; exit 1 ;;
  esac
  echo
  local -a dirs=()
  case "$cmd" in minor) dirs=(reports/minor-patch) ;; major) dirs=(reports/major) ;; both) dirs=(reports/minor-patch reports/major) ;;
                 email) [[ "${2:-minor}" == major ]] && dirs=(reports/major) || dirs=(reports/minor-patch) ;; esac
  for d in "${dirs[@]}"; do
    [[ -d "$d" ]] || continue
    ok "reports: $ROOT/$d"
    ls -1 "$d" | grep -E '\.(xlsx|csv|zip|txt)$' | sed 's/^/        /'
    ls -1 "$d/repo-reports" 2>/dev/null | sed 's#^#        repo-reports/#'
  done
  [[ -d .gcloud ]] && rm -rf .gcloud
  case $rc in 0) ok "done" ;; 2) warn "done - some repositories failed (see TOTAL SUMMARY)" ;; 3) warn "done - e-mail could not be sent" ;; *) err "finished with exit code $rc" ;; esac
  exit $rc
}

main "$@"
