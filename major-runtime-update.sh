#!/usr/bin/env bash
# =============================================================================
#  major-runtime-update.sh
#  Runtime version update for DEPLOYMENT files  —  mode: MAJOR (LTS)
#
#  Policy : move to the latest supported LTS major (node 18 -> 24, java 17 -> 21, dotnet 6 -> 8; no LTS concept -> latest supported).
#
#  What it updates (per repo, in the deployment files it finds):
#    1. AWS Lambda runtimes   : SAM/CloudFormation, serverless.yml, Terraform
#                               (Runtime: nodejs18.x | runtime = "python3.9" ...)
#    2. Runtime version keys  : node-version / NODE_VERSION / python_version /
#                               java-version / go-version / dotnet-version /
#                               ruby-version / php-version  (YAML, HCL, JSON)
#                               incl. k8s env form:  - name: NODE_VERSION
#                                                      value: "18.17.1"
#    3. Runtime container images in K8s / Helm / Compose manifests
#                               image: node:18.17.1-alpine
#                               image: { repository: python, tag: "3.11-slim" }
#                               (node, python, golang, ruby, php, eclipse-temurin,
#                                amazoncorretto, mcr.microsoft.com/dotnet/*)
#
#    4. GCP Cloud Run / Cloud Run functions deploy commands (sh, Makefile, Jenkinsfile,
#       GitHub Actions, cloudbuild.yaml):  gcloud run deploy ... --base-image nodejs22
#       incl. values in variables ($RUNTIME, ${_RUNTIME}, ${RUNTIME:-nodejs22}).
#       + Cloud Run service YAML (run.googleapis.com/base-images) and Terraform base_image_uri.
#       Patch level: automatic base image updates (see GCP section below)
#
#  Version source of truth : https://endoflife.date (release + LTS + EOL data),
#                            .NET SDK index, `gcloud functions runtimes list` (Cloud Run GA/Preview)
#  Docker Hub tag check    : new image tags are verified before they are written
#  Output                  : console table per repo + TXT per repo + Excel +
#                            ZIP of TXT reports + TOTAL SUMMARY
#  One PR per repo on branch "runtime-update/major" (re-runs update the same PR).
#
#  Layout (automation repo):
#     config/repositories.xlsx | config/repositories.csv   <- repo list (xlsx wins if both)
#     runtime-minor-patch/minor-runtime-update.sh + Jenkinsfile
#     runtime-major/major-runtime-update.sh       + Jenkinsfile
#     repos/<reponame>/                    <- clones (created by the run)
#     reports/<mode>/repo-reports/<reponame>.txt, Excel, ZIP, TOTAL SUMMARY
#
#  Usage:
#     GITHUB_TOKEN=xxx ./major-runtime-update.sh                      # uses config/repositories.*
#     GITHUB_TOKEN=xxx ./major-runtime-update.sh config/team-a.csv    # explicit list
#
#  Columns (header names, any order; .xlsx: first sheet or REPO_SHEET):
#     repo,base_branch,poc_name,poc_email,poc_github,deploy_paths,enabled
#     my-org/orders-api,main,Ravi Shah,ravi@corp.com,ravi-shah,k8s/**/*.yaml;deploy/*.sh,Y
#   - repo: org/name or full GitHub URL      - base_branch empty -> default branch
#   - deploy_paths empty -> whole repo       - enabled N -> skipped
#
#  Requirements: bash 4.3+, git, curl, jq, awk, GNU sort (Git Bash OK)
#                python3/python + openpyxl (optional, for .xlsx; else CSV)
# =============================================================================
set -uo pipefail

# ----------------------------- fixed per script ------------------------------
UPDATE_MODE="major"                  # minor | major
MODE_LABEL="MAJOR (LTS)"
MODE_SLUG="major"
BRANCH="runtime-update/major"
SCRIPT_NAME="major-runtime-update.sh"

# ----------------------------- configuration (env) ---------------------------
# Automation repo root: folder that holds config/ (script may sit in a sub-folder)
_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${ROOT_DIR:-}" ]]; then
  if   [[ -d "$PWD/config" ]];             then ROOT_DIR="$PWD"
  elif [[ -d "$_SELF_DIR/../config" ]];    then ROOT_DIR="$(cd "$_SELF_DIR/.." && pwd)"
  else ROOT_DIR="$PWD"; fi
fi
REPO_LIST="${1:-${REPO_LIST:-${CSV_FILE:-}}}"   # empty -> config/repositories.xlsx, then config/repositories.csv
REPOS_DIR="${REPOS_DIR:-$ROOT_DIR/repos}"        # every repo is cloned to repos/<reponame>
CLEAN_REPOS="${CLEAN_REPOS:-false}"              # true = delete repos/<reponame> after it was processed
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
GITHUB_HOST="${GITHUB_HOST:-github.com}"
if [[ "$GITHUB_HOST" == "github.com" ]]; then
  GITHUB_API="${GITHUB_API:-https://api.github.com}"
else
  GITHUB_API="${GITHUB_API:-https://${GITHUB_HOST}/api/v3}"          # GitHub Enterprise
fi
CLONE_URL_FORCED="${CLONE_URL_TEMPLATE:+1}"     # set explicitly -> wins over Repo_Link
_DEF_CLONE="https://${GITHUB_HOST}/{repo}.git"
CLONE_URL_TEMPLATE="${CLONE_URL_TEMPLATE:-$_DEF_CLONE}"   # {repo} = org/name from CSV
MAX_PARALLEL="${MAX_PARALLEL:-5}"         # repos processed at the same time
DRY_RUN="${DRY_RUN:-false}"               # true = change + report, no push / PR
INCLUDE_CI_FILES="${INCLUDE_CI_FILES:-false}"   # true = also scan .github/, .gitlab-ci, azure-pipelines
VERIFY_IMAGE_TAGS="${VERIFY_IMAGE_TAGS:-true}"  # check new tags exist on Docker Hub
GCP_DEFAULT_REGION="${GCP_DEFAULT_REGION:-us-central1}"     # used when a gcloud command has no --region
ENSURE_AUTOMATIC_UPDATES="${ENSURE_AUTOMATIC_UPDATES:-true}" # add --automatic-updates to gcloud run deploy --base-image (Google patches runtime)
ADD_MISSING_BASE_IMAGE="${ADD_MISSING_BASE_IMAGE:-true}" # gcloud run deploy --source without --base-image: add one (from package.json/.nvmrc/pom.xml/csproj...)
PIN_RUNTIME_PATCH="${PIN_RUNTIME_PATCH:-false}"       # optional: also add GOOGLE_RUNTIME_VERSION=<exact> build env var (existing pins are always kept current)
PIN_LANGS="${PIN_LANGS:-nodejs python go dotnet}"      # languages where an exact pin is added (java/ruby/php: Google patches)
ALLOW_PREVIEW_RUNTIMES="${ALLOW_PREVIEW_RUNTIMES:-false}" # major script: allow Cloud Run Preview runtimes (e.g. nodejs26)
DOTNET_INDEX_URL="${DOTNET_INDEX_URL:-https://dotnetcli.blob.core.windows.net/dotnet/release-metadata/releases-index.json}"
MINOR_POLICY="${MINOR_POLICY:-latest-minor}"    # minor script only: latest-minor (3.11->3.15) | patch-only (3.11.4->3.11.14)
IMAGE_PREFIX_STRIP="${IMAGE_PREFIX_STRIP:-}"    # e.g. "myacr.azurecr.io/mirror/;nexus.corp:8443/" (Docker Hub mirrors)
PR_LABELS="${PR_LABELS:-dependencies,runtime-update}"
GIT_USER_NAME="${GIT_USER_NAME:-runtime-update-bot}"
GIT_USER_EMAIL="${GIT_USER_EMAIL:-runtime-update-bot@users.noreply.github.com}"
EOL_API="${EOL_API:-https://endoflife.date/api/v1/products}"
REPORT_DIR="${REPORT_DIR:-$ROOT_DIR/reports/$MODE_SLUG}"
WORK_DIR="${WORK_DIR:-$ROOT_DIR/.work-$MODE_SLUG}"
EOL_CACHE_DIR="${EOL_CACHE_DIR:-$WORK_DIR/eol-cache}"
BUILD_REF="${BUILD_URL:-local run on $(hostname 2>/dev/null || echo unknown)}"

RUN_TS="$(date '+%Y%m%d-%H%M')"
RUN_HUMAN="$(date '+%Y-%m-%d %H:%M:%S %Z')"
PRODUCTS=(nodejs python eclipse-temurin amazon-corretto go dotnet ruby php aws-lambda)

# ----------------------------- colours ---------------------------------------
if [[ -t 1 && "${NO_COLOR:-}" == "" ]]; then
  C_R=$'\e[31m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_B=$'\e[34m'; C_C=$'\e[36m'; C_BOLD=$'\e[1m'; C_0=$'\e[0m'
else
  C_R=""; C_G=""; C_Y=""; C_B=""; C_C=""; C_BOLD=""; C_0=""
fi
log()  { printf '%s[%s]%s %s\n' "$C_B" "$(date '+%H:%M:%S')" "$C_0" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
die()  { printf '%s[FATAL]%s %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }

# ----------------------------- version helpers -------------------------------
precision()   { local d="${1//[^.]/}"; echo $(( ${#d} + 1 )); }
truncate_ver(){ echo "$1" | cut -d. -f1-"$2"; }
ver_major()   { echo "${1%%.*}"; }
ver_gt()      { [[ "$1" != "$2" ]] && [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]; }
norm_ver()    { local v="${1#v}"; v="${v%%+*}"; echo "$v"; }

# ----------------------------- release data ----------------------------------
fetch_product() {
  local p="$1" out="$EOL_CACHE_DIR/$1.tsv" tmp
  [[ -s "$out" ]] && return 0
  tmp="$out.$$"
  if curl -fsSL --retry 3 --retry-delay 2 --max-time 30 "$EOL_API/$p" -o "$tmp.json" \
     && jq -r '.result.releases[] | [.name, (.isLts|tostring), (.isEol|tostring), (.latest.name // "")] | @tsv' "$tmp.json" > "$tmp" \
     && [[ -s "$tmp" ]]; then
    mv "$tmp" "$out"; rm -f "$tmp.json"; return 0
  fi
  rm -f "$tmp" "$tmp.json"; return 1
}

# cycle_is_eol <product> <version|lambda-id>  -> 0 when the release line in use is end-of-life
cycle_is_eol() {
  local tsv="$EOL_CACHE_DIR/$1.tsv" v="$2"
  [[ -s "$tsv" ]] || return 1
  awk -F'\t' -v a="$v" -v b="$(ver_major "$v")" -v c="$(truncate_ver "$v" 2)" \
      '($1==a || $1==b || $1==c) && $3=="true"{f=1} END{exit !f}' "$tsv"
}

# resolve_generic <product> <old_core>  ->  "new_core|STATUS|note"
resolve_generic() {
  local product="$1" old="$2" tsv="$EOL_CACHE_DIR/$1.tsv" p omaj best has_lts new
  [[ -s "$tsv" ]] || { echo "|MANUAL_REVIEW|no release data for $product"; return; }
  p=$(precision "$old"); omaj=$(ver_major "$old")

  if [[ "$UPDATE_MODE" == "minor" ]]; then
    (( p == 1 )) && { echo "|SKIPPED|major-only/floating pin - handled by major script"; return; }
    local omin; omin=$(echo "$old" | cut -d. -f2)
    if [[ "$MINOR_POLICY" == "patch-only" ]]; then
      (( p == 2 )) && { echo "|SKIPPED|major.minor pin - nothing to patch (MINOR_POLICY=patch-only)"; return; }
      if ! awk -F'\t' '$1 ~ /\./{f=1} END{exit !f}' "$tsv"; then
        echo "|SKIPPED|patch-only not possible for $product (release data is per major) - use MINOR_POLICY=latest-minor"; return
      fi
      best=$(awk -F'\t' -v M="$omaj" -v m="$omin" '{v=$4; if(v=="") v=$1; sub(/^v/,"",v); sub(/\+.*/,"",v);
               split(v,a,"."); if(a[1]==M && a[2]==m) print v}' "$tsv" | sort -V | tail -n1)
    else
      best=$(awk -F'\t' -v M="$omaj" '{v=$4; if(v=="") v=$1; sub(/^v/,"",v); sub(/\+.*/,"",v);
               split(v,a,"."); if(a[1]==M) print v}' "$tsv" | sort -V | tail -n1)
    fi
    [[ -z "$best" ]] && { echo "|MANUAL_REVIEW|no $product release found for major $omaj"; return; }
  else
    has_lts=$(awk -F'\t' '$2=="true"{print "1"; exit}' "$tsv")
    best=$(awk -F'\t' -v M="$omaj" -v L="$has_lts" '$3!="true" && (L=="" || $2=="true") {
             v=$4; if(v=="") v=$1; sub(/^v/,"",v); sub(/\+.*/,"",v);
             split(v,a,"."); if(a[1]+0 > M+0) print v}' "$tsv" | sort -V | tail -n1)
    if [[ -z "$best" ]]; then
      echo "|UP_TO_DATE|already on latest supported ${has_lts:+LTS }major"; return
    fi
  fi
  new=$(truncate_ver "$best" "$p")
  if ver_gt "$new" "$old"; then echo "$new|UPDATED|"; else echo "$old|UP_TO_DATE|"; fi
}

# resolve_lambda <runtime-id>  ->  "new_id|STATUS|note"
resolve_lambda() {
  local id="$1" tsv="$EOL_CACHE_DIR/aws-lambda.tsv" fam old sfx="" name v best="" omaj
  [[ -s "$tsv" ]] || { echo "|MANUAL_REVIEW|no AWS Lambda release data"; return; }
  if   [[ "$id" =~ ^nodejs([0-9]+)\.x$ ]];          then fam=nodejs; old="${BASH_REMATCH[1]}"
  elif [[ "$id" =~ ^python(3\.[0-9]+)$ ]];          then fam=python; old="${BASH_REMATCH[1]}"
  elif [[ "$id" =~ ^java([0-9]+)(\.al2(023)?)?$ ]];  then fam=java;   old="${BASH_REMATCH[1]}"; sfx="${BASH_REMATCH[2]}"
  elif [[ "$id" =~ ^ruby([0-9]+\.[0-9]+)$ ]];       then fam=ruby;   old="${BASH_REMATCH[1]}"
  elif [[ "$id" =~ ^dotnet([0-9]+)$ ]];             then fam=dotnet; old="${BASH_REMATCH[1]}"
  else echo "|MANUAL_REVIEW|unrecognised Lambda runtime"; return; fi
  omaj=$(ver_major "$old")

  if [[ "$UPDATE_MODE" == "minor" && "$fam" =~ ^(nodejs|java|dotnet)$ ]]; then
    echo "|SKIPPED|Lambda $fam runtimes are major-only - handled by major script"; return
  fi
  if [[ "$UPDATE_MODE" == "minor" && "$MINOR_POLICY" == "patch-only" ]]; then
    echo "|SKIPPED|Lambda runtimes have no patch level (MINOR_POLICY=patch-only)"; return
  fi
  while IFS=$'\t' read -r name _ iseol _; do
    [[ "$iseol" == "true" ]] && continue
    case "$fam" in
      nodejs) [[ "$name" =~ ^nodejs([0-9]+)\.x$ ]]   || continue ;;
      python) [[ "$name" =~ ^python(3\.[0-9]+)$ ]]   || continue ;;
      java)   [[ "$name" =~ ^java([0-9]+)(\.al2023)?$ ]] || continue ;;
      ruby)   [[ "$name" =~ ^ruby([0-9]+\.[0-9]+)$ ]] || continue ;;
      dotnet) [[ "$name" =~ ^dotnet([0-9]+)$ ]]      || continue ;;
    esac
    v="${BASH_REMATCH[1]}"
    if [[ "$UPDATE_MODE" == "minor" ]]; then [[ "$(ver_major "$v")" == "$omaj" ]] || continue
    else (( $(ver_major "$v") > omaj )) || continue; fi
    if [[ -z "$best" ]] || ver_gt "$v" "$best"; then best="$v"; fi
  done < "$tsv"

  if [[ -z "$best" ]] || ! ver_gt "$best" "$old"; then
    echo "$id|UP_TO_DATE|"; return
  fi
  case "$fam" in
    nodejs) echo "nodejs${best}.x|UPDATED|" ;;
    python) echo "python${best}|UPDATED|" ;;
    java)   echo "java${best}|UPDATED|${sfx:+was ${sfx#.} - java$best runs on AL2023}" ;;
    ruby)   echo "ruby${best}|UPDATED|" ;;
    dotnet) echo "dotnet${best}|UPDATED|" ;;
  esac
}

# map_image <image name> -> "product|dockerhub_repo"   (return 1 = not a runtime image)
map_image() {
  local n="$1" pre
  IFS=';' read -r -a _pfx <<< "$IMAGE_PREFIX_STRIP"
  for pre in "${_pfx[@]}"; do [[ -n "$pre" && "$n" == "$pre"* ]] && n="${n#"$pre"}"; done
  n="${n#docker.io/}"; n="${n#index.docker.io/}"; n="${n#registry-1.docker.io/}"; n="${n#library/}"
  case "$n" in
    node)            echo "nodejs|library/node" ;;
    python)          echo "python|library/python" ;;
    golang)          echo "go|library/golang" ;;
    ruby)            echo "ruby|library/ruby" ;;
    php)             echo "php|library/php" ;;
    eclipse-temurin) echo "eclipse-temurin|library/eclipse-temurin" ;;
    amazoncorretto)  echo "amazon-corretto|library/amazoncorretto" ;;
    mcr.microsoft.com/dotnet/aspnet|mcr.microsoft.com/dotnet/runtime|mcr.microsoft.com/dotnet/sdk|mcr.microsoft.com/dotnet/runtime-deps)
                     echo "dotnet|" ;;
    *) return 1 ;;
  esac
}

hub_tag_exists() {   # <library/repo> <tag>
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' --retry 2 --max-time 20 \
         "https://hub.docker.com/v2/repositories/$1/tags/$2")
  [[ "$code" == "200" ]]
}

key_to_product() {
  case "${1,,}" in
    node|nodejs)  echo nodejs ;;   python) echo python ;;
    java)         echo eclipse-temurin ;;
    go|golang)    echo go ;;       dotnet) echo dotnet ;;
    ruby)         echo ruby ;;     php)    echo php ;;
  esac
}
product_label() {
  case "$1" in eclipse-temurin) echo java ;; amazon-corretto) echo java-corretto ;; aws-lambda) echo lambda ;; *) echo "$1" ;; esac
}

# replace_on_line <file> <line> <old token> <new token>   (literal, first match on that line)
replace_on_line() {
  local f="$1" tmp="$1.rtu.tmp"
  awk -v n="$2" -v o="$3" -v r="$4" 'NR==n { i=index($0,o); if(i>0) $0=substr($0,1,i-1) r substr($0,i+length(o)) } { print }' "$f" > "$tmp" \
    && cat "$tmp" > "$f" && rm -f "$tmp"
}

# GitHub REST helper: gh_api METHOD PATH [JSON]  -> sets GH_BODY and GH_CODE (call WITHOUT $(...))
GH_BODY=""; GH_CODE=""
gh_api() {
  local method="$1" path="$2" data="${3:-}" resp
  local args=(-sS --retry 2 --max-time 60 -X "$method" -H "Accept: application/vnd.github+json"
              -H "X-GitHub-Api-Version: 2022-11-28" -H "Authorization: Bearer $GITHUB_TOKEN"
              -w $'\n%{http_code}')
  [[ -n "$data" ]] && args+=(-H "Content-Type: application/json" --data "$data")
  if ! resp=$(curl "${args[@]}" "$GITHUB_API$path" 2>/dev/null); then GH_CODE=000; GH_BODY=""; return 1; fi
  GH_CODE="${resp##*$'\n'}"; GH_BODY="${resp%$'\n'*}"
  [[ "$GH_CODE" =~ ^2 ]]
}

trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }

# ============================ GCP (Cloud Run / Functions) ======================
#  gcloud run deploy ... --base-image nodejs22        (also --runtime, functions deploy,
#  cloudbuild.yaml args, values held in variables: --base-image "$RUNTIME" / ${_RUNTIME})
#  * --base-image nodejs22 selects the line; the runtime + OS live in Google's base image.
#    Latest patch is guaranteed by AUTOMATIC BASE IMAGE UPDATES (--automatic-updates /
#    runtimeClassName linux-base-image-update), which the scripts add/verify.
#    Optional (PIN_RUNTIME_PATCH=true): exact pin via GOOGLE_RUNTIME_VERSION build env var.
#  * cloudrun.yml / service.yaml: annotation run.googleapis.com/base-images and Terraform
#    base_image_uri are updated too (stack google-22 -> google-24 resolved per region).
#  * minor script : keep runtime ID (nodejs22 / python312), ensure automatic updates
#  * major script : move to latest Cloud Run runtime ID (LTS for node/java/.NET) that is
#                   GA in the region (Preview only with ALLOW_PREVIEW_RUNTIMES=true) and
#                   re-pin to that line's latest patch; sync package.json engines, .nvmrc,
#                   .python-version, *.csproj TargetFramework, global.json.

gcp_id_parse() {   # <runtime id>  -> "product|line"   (python312 -> python|3.12)
  local id="$1"
  [[ "$id" =~ ^(nodejs|python|go|java|dotnet|ruby|php)([0-9]{1,3})$ ]] || return 1
  local fam="${BASH_REMATCH[1]}" d="${BASH_REMATCH[2]}"
  case "$fam" in
    nodejs) echo "nodejs|$d" ;;
    java)   echo "eclipse-temurin|$d" ;;
    dotnet) echo "dotnet|$d.0" ;;
    python|go|ruby|php) (( ${#d} >= 2 )) || return 1; echo "$fam|${d:0:1}.${d:1}" ;;
  esac
}
gcp_id_build() {   # <family> <line> -> runtime id   (python 3.15 -> python315)
  case "$1" in
    nodejs|eclipse-temurin) echo "${1/eclipse-temurin/java}${2%%.*}" ;;
    dotnet) echo "dotnet${2%%.*}" ;;
    *) echo "$1${2//./}" ;;
  esac
}

fetch_dotnet_index() {
  local out="$EOL_CACHE_DIR/dotnet-index.tsv" tmp="$EOL_CACHE_DIR/dotnet-index.tsv.$$"
  [[ -s "$out" ]] && return 0
  if curl -fsSL --retry 3 --max-time 30 "$DOTNET_INDEX_URL" -o "$tmp.json" \
     && jq -r '."releases-index"[] | [."channel-version", ."latest-runtime", ."latest-sdk", ."release-type", ."support-phase"] | @tsv' "$tmp.json" > "$tmp" \
     && [[ -s "$tmp" ]]; then mv "$tmp" "$out"; rm -f "$tmp.json"; return 0; fi
  rm -f "$tmp" "$tmp.json"; return 1
}

# Cloud Run runtime catalog for a region -> file with "<id>\t<stage>"
gcp_catalog() {
  local region="$1" out="$EOL_CACHE_DIR/gcp-runtimes-$1.tsv" tmp
  if [[ ! -s "$out" ]]; then
    tmp="$out.$$"
    if command -v gcloud >/dev/null 2>&1 && \
       gcloud functions runtimes list --region="$region" --format='value(name,stage)' 2>/dev/null \
         | awk 'NF>=2{print $1"\t"$2}' | sort -u > "$tmp" && [[ -s "$tmp" ]]; then
      mv "$tmp" "$out"
    else    # fallback: derive from endoflife (not region aware)
      rm -f "$tmp"
      {
        awk -F'\t' '$3!="true"{print "nodejs"$1"\tGA"}' "$EOL_CACHE_DIR/nodejs.tsv" 2>/dev/null
        awk -F'\t' '$3!="true"{v=$1; gsub(/\./,"",v); print "python"v"\tGA"}' "$EOL_CACHE_DIR/python.tsv" 2>/dev/null
        awk -F'\t' '$3!="true"{v=$1; gsub(/\./,"",v); print "go"v"\tGA"}' "$EOL_CACHE_DIR/go.tsv" 2>/dev/null
        awk -F'\t' '$3!="true" && $2=="true"{print "java"$1"\tGA"}' "$EOL_CACHE_DIR/eclipse-temurin.tsv" 2>/dev/null
        awk -F'\t' '$5!="eol"{split($1,a,"."); print "dotnet"a[1]"\tGA"}' "$EOL_CACHE_DIR/dotnet-index.tsv" 2>/dev/null
        awk -F'\t' '$3!="true"{v=$1; gsub(/\./,"",v); print "ruby"v"\tGA"}' "$EOL_CACHE_DIR/ruby.tsv" 2>/dev/null
        awk -F'\t' '$3!="true"{v=$1; gsub(/\./,"",v); print "php"v"\tGA"}' "$EOL_CACHE_DIR/php.tsv" 2>/dev/null
      } | sort -u > "$out.fallback.$$"
      mv "$out.fallback.$$" "$out"; touch "$out.is-fallback"
    fi
  fi
  echo "$out"
}

# latest_in_line <product> <line> [sdk] -> exact latest version of a release line
latest_in_line() {
  local product="$1" line="$2"
  if [[ "$product" == "dotnet" ]]; then
    awk -F'\t' -v c="$line" -v k="${3:-}" '$1==c{print (k=="sdk")?$3:$2; exit}' "$EOL_CACHE_DIR/dotnet-index.tsv" 2>/dev/null
  else
    awk -F'\t' -v c="$line" '$1==c{v=($4!="")?$4:$1; sub(/^v/,"",v); sub(/\+.*/,"",v); print v; exit}' "$EOL_CACHE_DIR/$product.tsv" 2>/dev/null
  fi
}
line_is_lts() {   # <product> <line>
  if [[ "$1" == "dotnet" ]]; then awk -F'\t' -v c="$2" '$1==c && $4=="lts"{f=1} END{exit !f}' "$EOL_CACHE_DIR/dotnet-index.tsv" 2>/dev/null
  else awk -F'\t' -v c="$2" '$1==c && $2=="true"{f=1} END{exit !f}' "$EOL_CACHE_DIR/$1.tsv" 2>/dev/null; fi
}
product_has_lts() { [[ "$1" == "nodejs" || "$1" == "eclipse-temurin" || "$1" == "dotnet" ]]; }

# gcp_target <product> <line> <region> -> "new_line|stage|note"
gcp_target() {
  local product="$1" line="$2" region="$3" cat fam id st l best="" best_st="" prev="" prev_st="" note=""
  cat=$(gcp_catalog "$region"); fam="$(gcp_id_build "$product" 1)"; fam="${fam%1}"
  local cur_id; cur_id=$(gcp_id_build "$product" "$line")
  local cur_st; cur_st=$(awk -F'\t' -v i="$cur_id" '$1==i{print $2; exit}' "$cat")
  [[ "$cur_st" =~ ^(DEPRECATED|DECOMMISSIONED)$ ]] && note="WARNING: $cur_id is $cur_st on Cloud Run"
  if [[ "$UPDATE_MODE" == "minor" ]]; then echo "$line|${cur_st:-?}|$note"; return; fi
  while IFS=$'\t' read -r id st; do
    [[ "$id" == "$fam"* ]] || continue
    l=$(gcp_id_parse "$id") || continue; l="${l#*|}"
    ver_gt "$l" "$line" || continue
    [[ "$st" =~ ^(DEPRECATED|DECOMMISSIONED|DEVELOPMENT)$ ]] && continue
    if product_has_lts "$product" && ! line_is_lts "$product" "$l"; then continue; fi
    if [[ "$st" != "GA" && "$ALLOW_PREVIEW_RUNTIMES" != "true" ]]; then
      if [[ -z "$prev" ]] || ver_gt "$l" "$prev"; then prev="$l"; prev_st="$st"; fi
      continue
    fi
    if [[ -z "$best" ]] || ver_gt "$l" "$best"; then best="$l"; best_st="$st"; fi
  done < "$cat"
  if [[ -n "$prev" ]] && { [[ -z "$best" ]] || ver_gt "$prev" "$best"; }; then
    note="${note:+$note; }$(gcp_id_build "$product" "$prev") is $prev_st (Preview) - set ALLOW_PREVIEW_RUNTIMES=true to use it"
  fi
  [[ -f "$cat.is-fallback" ]] && note="${note:+$note; }catalog from endoflife (gcloud unavailable) - verify Cloud Run support"
  echo "${best:-$line}|${best_st:-${cur_st:-?}}|$note"
}

# value of a variable reference: $X ${X} ${_X} ${env.X} ${{ env.X }} ${X:-default}
#  sets REF_NAME / REF_DEFAULT ; returns 1 when value is a literal
parse_ref() {
  local v="$1"; REF_NAME=""; REF_DEFAULT=""
  [[ "$v" == *'$'* ]] || return 1
  v="${v//\{\{/}"; v="${v//\}\}/}"; v="${v//[\$\{\} ]/}"
  v="${v#env.}"; v="${v#vars.}"; v="${v#params.}"
  if [[ "$v" == *':-'* ]]; then REF_DEFAULT="${v#*:-}"; v="${v%%:-*}"; fi
  REF_NAME="$v"; return 0
}

# gcp_stack_for <new id> <region> <old stack e.g. google-22-full>  -> stack that hosts the id
gcp_stack_for() {
  local id="$1" region="$2" old="$3" sfx="" st
  [[ "$old" == *-full ]] && sfx="-full"
  if command -v gcloud >/dev/null 2>&1; then
    for st in google-26 google-24 google-22; do
      if gcloud artifacts docker images describe "${region}-docker.pkg.dev/serverless-runtimes/${st}${sfx}/runtimes/${id}" --quiet >/dev/null 2>&1; then
        echo "${st}${sfx}"; return 0
      fi
    done
  fi
  echo "google-24${sfx}"; return 1          # heuristic: newer runtimes are on google-24
}
# gcp_new_ref <old ref> <new id> <region> -> new ref (keeps the form: id | stack/id | full URL); sets GCP_REF_NOTE
gcp_new_ref() {
  local ref="$1" nid="$2" region="$3" st
  GCP_REF_NOTE=""
  if [[ "$ref" =~ ^(.*serverless-runtimes/)([^/]+)(/runtimes/)([^/]+)$ ]]; then
    st=$(gcp_stack_for "$nid" "$region" "${BASH_REMATCH[2]}") || GCP_REF_NOTE="stack ${st} assumed - verify image exists"
    echo "${BASH_REMATCH[1]}${st}${BASH_REMATCH[3]}${nid}"
  elif [[ "$ref" =~ ^([^/]+)/([^/]+)$ ]]; then
    st=$(gcp_stack_for "$nid" "$region" "${BASH_REMATCH[1]}") || GCP_REF_NOTE="stack ${st} assumed - verify image exists"
    echo "${st}/${nid}"
  else
    echo "$nid"
  fi
}
# gcp_add_flag <flag line idx> <value line idx> <raw value> <shell flag text> <yaml list item text>
#   (dynamic scope: uses L / INS / l / RE_FLAG of scan_gcp_file)
gcp_add_flag() {
  local i="$1" vline="$2" raw="$3" ftxt="$4" ytxt="$5" cr="" ind cont
  [[ "${L[$i]}" == *$'\r' ]] && cr=$'\r'
  if [[ "${L[$i]%$'\r'}" =~ ^[[:space:]]*-[[:space:]] || "$vline" != "$i" ]]; then        # yaml list form
    [[ "$l" =~ $RE_FLAG && "$l" =~ \[ ]] && return 1                                   # inline array -> manual
    ind="${L[$i]%%-*}"
    INS[$vline]="${INS[$vline]:+${INS[$vline]}$'\n'}${ind}- '${ytxt}'$cr"
  elif [[ "${L[$i]%$'\r'}" =~ [\\\`^][[:space:]]*$ ]]; then                            # multi-line shell
    ind="${L[$i]%%[![:space:]]*}"
    cont="$(echo "${L[$i]%$'\r'}" | sed -E 's/.*([\\`^])[[:space:]]*$/\1/')"
    INS[$i]="${INS[$i]:+${INS[$i]}$'\n'}${ind}${ftxt} ${cont}$cr"
  else                                                                                   # single line: append at end
    L[$i]="${L[$i]%$'\r'} ${ftxt}${cr}"
  fi
  return 0
}

# detect_src_runtime <source dir>  -> "product|line|evidence"  or  "?|reason" ; "DOCKERFILE|" when a Dockerfile builds it
detect_src_runtime() {
  local d="${1%/}" v l
  [[ -z "$d" ]] && d="."
  [[ -d "$d" ]] || { echo "?|source dir '$d' not in repo"; return; }
  [[ -f "$d/Dockerfile" ]] && { echo "DOCKERFILE|"; return; }
  if [[ -f "$d/package.json" ]]; then
    v=$(tr -d '\r' < "$d/package.json" | awk '/"engines"/{e=1} e && /"node"[[:space:]]*:/{print; exit}' | sed -E 's/.*"node"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/')
    if [[ "$v" =~ ([0-9]+) ]]; then echo "nodejs|${BASH_REMATCH[1]}|package.json engines.node=$v"; return; fi
    for f in "$d/.nvmrc" "$d/.node-version"; do
      [[ -f "$f" ]] && { v=$(tr -d '\r v' < "$f" | head -n1); [[ "$v" =~ ^([0-9]+) ]] && { echo "nodejs|${BASH_REMATCH[1]}|${f##*/}=$v"; return; }; }
    done
    echo "?|Node app without engines.node/.nvmrc - buildpack uses latest LTS; add --base-image nodejsXX"; return
  fi
  if [[ -f "$d/requirements.txt" || -f "$d/pyproject.toml" || -f "$d/main.py" ]]; then
    for f in "$d/.python-version" "$d/runtime.txt"; do
      [[ -f "$f" ]] && { v=$(tr -d '\r' < "$f" | head -n1); [[ "$v" =~ ([0-9]+\.[0-9]+) ]] && { echo "python|${BASH_REMATCH[1]}|${f##*/}=$v"; return; }; }
    done
    echo "?|Python app without .python-version/runtime.txt - add --base-image pythonXYZ"; return
  fi
  if [[ -f "$d/pom.xml" || -f "$d/build.gradle" || -f "$d/build.gradle.kts" ]]; then
    v=$(cat "$d"/pom.xml "$d"/build.gradle* 2>/dev/null | tr -d '\r' | grep -oE '<(java\.version|maven\.compiler\.release)>[0-9]+|JavaLanguageVersion\.of\(([0-9]+)\)' | grep -oE '[0-9]+' | head -n1)
    [[ -n "$v" ]] && { [[ "$v" == 1 ]] && v=8; echo "eclipse-temurin|$v|java version $v"; return; }
    echo "?|Java app without java.version - add --base-image javaNN"; return
  fi
  l=$(ls "$d"/*.csproj "$d"/*.fsproj 2>/dev/null | head -n1)
  if [[ -n "$l" ]]; then
    v=$(tr -d '\r' < "$l" | grep -oE '<TargetFramework>net[0-9]+\.0' | grep -oE '[0-9]+' | head -n1)
    [[ -n "$v" ]] && { echo "dotnet|$v.0|${l##*/} net$v.0"; return; }
    echo "?|.NET project without single TargetFramework - add --base-image dotnetN"; return
  fi
  if [[ -f "$d/go.mod" ]]; then
    v=$(tr -d '\r' < "$d/go.mod" | awk '$1=="go"{print $2; exit}')
    [[ "$v" =~ ^([0-9]+\.[0-9]+) ]] && { echo "go|${BASH_REMATCH[1]}|go.mod go $v"; return; }
  fi
  echo "?|language not detected in '$d'"
}

# scan_gcp_file <file>   (uses record(), CONSUMED, GCP_FAMILY_CHANGES from process_repo)
scan_gcp_file() {
  local f="$1" i n
  local -a L=(); mapfile -t L < "$f"
  n=${#L[@]}
  grep -qE -- '--(base-image|runtime)|run\.googleapis\.com/base-images|base_image_uri|run[[:space:]]+deploy|^[[:space:]]*-[[:space:]]+["'"'"']?deploy' "$f" 2>/dev/null || return 0
  local -A VAR_LINE=() VAR_VAL=() INS=()
  local RE_ASSIGN='^[[:space:]]*(export[[:space:]]+|-[[:space:]]+)?["'"'"']?([A-Za-z_][A-Za-z0-9_]*)["'"'"']?[[:space:]]*(=|:)[[:space:]]*["'"'"']?([^"'"'"'[:space:]#,]+)'
  local RE_FLAG='--(base-image|runtime)["'"'"']?(=|[[:space:]]+|[[:space:]]*,[[:space:]]*)["'"'"']?([A-Za-z0-9_${}.:/@-]+)'
  local RE_FLAG_ALONE='^[[:space:]]*-[[:space:]]*["'"'"']?--(base-image|runtime)["'"'"']?[[:space:]]*$'
  local RE_LISTVAL='^[[:space:]]*-[[:space:]]*["'"'"']?([^"'"'"'[:space:]]+)'
  local RE_PIN='GOOGLE_RUNTIME_VERSION=["'"'"']?([^"'"'"'[:space:],\\]+)'
  local RE_REGION='--region["'"'"']?(=|[[:space:]]+|[[:space:]]*,[[:space:]]*)["'"'"']?([A-Za-z0-9_${}.-]+)'
  local changed=0 l

  for (( i=0; i<n; i++ )); do        # pass 1: variable assignments (first wins)
    l="${L[$i]%$'\r'}"
    if [[ "$l" =~ $RE_ASSIGN ]]; then
      local nm="${BASH_REMATCH[2]}"
      [[ -z "${VAR_LINE[$nm]:-}" ]] && { VAR_LINE[$nm]=$i; VAR_VAL[$nm]="${BASH_REMATCH[4]}"; }
    fi
  done

  # pass 2: each --base-image / --runtime occurrence
  for (( i=0; i<n; i++ )); do
    l="${L[$i]%$'\r'}"
    [[ "$l" =~ ^[[:space:]]*(#|//) ]] && continue
    local raw="" vline=$i flagline=$i

    # ---- Cloud Run service YAML (cloudrun.yml / service.yaml) & Terraform ----
    local RE_ANNOT='run\.googleapis\.com/base-images["'"'"']?[[:space:]]*:[[:space:]]*(.*)$'
    local RE_TF='base_image_uri[[:space:]]*=[[:space:]]*"([^"]+)"'
    if [[ "$l" =~ $RE_ANNOT || "$l" =~ $RE_TF ]]; then
      local rest="${BASH_REMATCH[1]}" kindtype="gcp-yaml-base"; local -a vals=()
      [[ "$l" =~ $RE_TF ]] && { kindtype="gcp-tf-base"; vals=("$rest"); }
      if [[ "$kindtype" == "gcp-yaml-base" ]]; then
        rest="${rest//\\/}"
        while [[ "$rest" =~ \"[^\"]*\"[[:space:]]*:[[:space:]]*\"([^\"]+)\"(.*)$ ]]; do vals+=("${BASH_REMATCH[1]}"); rest="${BASH_REMATCH[2]}"; done
      fi
      local v; for v in "${vals[@]}"; do
        local vid="${v##*/}" vpl vprod vline_ vlabel vregion="$GCP_DEFAULT_REGION" vt vnl vst vnote
        vpl=$(gcp_id_parse "$vid") || continue
        vprod="${vpl%%|*}"; vline_="${vpl#*|}"; vlabel=$(product_label "$vprod")
        [[ "$v" =~ ^([a-z0-9-]+)-docker\.pkg\.dev/ ]] && vregion="${BASH_REMATCH[1]}"
        vt=$(gcp_target "$vprod" "$vline_" "$vregion"); IFS='|' read -r vnl vst vnote <<< "$vt"
        local vnid; vnid=$(gcp_id_build "$vprod" "$vnl")
        local rc_note=""
        if [[ "$kindtype" == "gcp-yaml-base" ]] && ! grep -q 'linux-base-image-update' "$f"; then
          rc_note="WARNING: runtimeClassName run.googleapis.com/linux-base-image-update missing - automatic updates are OFF"
        fi
        if [[ "$vnid" != "$vid" ]]; then
          local nref; nref=$(gcp_new_ref "$v" "$vnid" "$vregion")
          L[$i]="${L[$i]/"$v"/"$nref"}"; changed=1
          local pv_note=""; [[ "$vst" != "GA" && "$vst" != "?" ]] && pv_note="; $vnid is $vst - add annotation run.googleapis.com/launch-stage: BETA"
          record "$f" "$((i+1))" "$kindtype" "$vlabel" "$v" "$nref" "UPDATED" "rebuild the app image with --base-image $vnid before deploying${pv_note}${GCP_REF_NOTE:+; $GCP_REF_NOTE}${vnote:+; $vnote}${rc_note:+; $rc_note}"
          GCP_FAMILY_CHANGES["$vprod"]="$vline_|$vnl"
        else
          local lat_; lat_=$(latest_in_line "$vprod" "$vline_" "")
          local ok_note="patch: automatic base image updates - latest $vlabel $vline_ = ${lat_:-?}"
          record "$f" "$((i+1))" "$kindtype" "$vlabel" "$v" "$v" "UP_TO_DATE" "${rc_note:-$ok_note}${vnote:+; $vnote}"
        fi
      done
      CONSUMED["$f:$((i+1))"]=1
      continue
    fi

    # ---- gcloud run deploy --source WITHOUT --base-image ----
    local RE_GDEPLOY='gcloud[[:space:]]+(alpha[[:space:]]+|beta[[:space:]]+)?run[[:space:]]+deploy'
    if [[ "$l" =~ $RE_GDEPLOY && "$l" != *"jobs deploy"* ]]; then
      local ms=$i me=$i
      while (( me+1 < n )) && [[ "${L[$me]%$'\r'}" =~ [\\\`^][[:space:]]*$ ]]; do me=$((me+1)); done
      local mblock="" mk; for (( mk=ms; mk<=me; mk++ )); do mblock+="${L[$mk]%$'\r'}"$'\n'; done
      if [[ "$mblock" != *--base-image* && "$mblock" != *--image* && "$mblock" != *--runtime* ]]; then
        local src="." srcline=$i
        local RE_SRC='--source(=|[[:space:]]+)["'"'"']?([^"'"'"'[:space:]\\]+)'
        for (( mk=ms; mk<=me; mk++ )); do [[ "${L[$mk]}" =~ $RE_SRC ]] && { src="${BASH_REMATCH[2]}"; srcline=$mk; break; }; done
        local sdet dprod dline dev; sdet=$(detect_src_runtime "$src"); IFS="|" read -r dprod dline dev <<< "$sdet"
        if [[ "$dprod" == "DOCKERFILE" ]]; then
          :   # built from the Dockerfile - covered by the Dockerfile automation
        elif [[ "$dprod" == "?" ]]; then
          record "$f" "$((i+1))" "gcp-no-base-image" "?" "(no --base-image)" "-" "MANUAL_REVIEW" "$dline - without it there are no automatic runtime updates"
        else
          local mregion="$GCP_DEFAULT_REGION" RE_REG2='--region(=|[[:space:]]+)["'"'"']?([a-z0-9-]+)'
          [[ "$mblock" =~ $RE_REG2 ]] && mregion="${BASH_REMATCH[2]}"
          local mt mnl mst mnote; mt=$(gcp_target "$dprod" "$dline" "$mregion"); IFS='|' read -r mnl mst mnote <<< "$mt"
          local mid; mid=$(gcp_id_build "$dprod" "$mnl"); local mlabel; mlabel=$(product_label "$dprod")
          local mcat; mcat=$(gcp_catalog "$mregion")
          local mcst; mcst=$(awk -F'\t' -v i="$mid" '$1==i{print $2; exit}' "$mcat")
          if [[ -z "$mcst" || "$mcst" == "DECOMMISSIONED" ]]; then
            record "$f" "$((i+1))" "gcp-no-base-image" "$mlabel" "(no --base-image)" "$mid" "MANUAL_REVIEW" "$dev -> $mid not available on Cloud Run (${mcst:-unknown}) - pick a supported runtime"
          elif [[ "$ADD_MISSING_BASE_IMAGE" != "true" ]]; then
            record "$f" "$((i+1))" "gcp-no-base-image" "$mlabel" "(no --base-image)" "--base-image $mid" "SKIPPED" "ADD_MISSING_BASE_IMAGE=false ($dev)"
          else
            l="${L[$srcline]%$'\r'}"
            gcp_add_flag "$srcline" "$srcline" "" "--base-image $mid" "--base-image=$mid"
            local madd="--base-image $mid"
            [[ "$mblock" != *automatic-updates* ]] && { l="${L[$srcline]%$'\r'}"; gcp_add_flag "$srcline" "$srcline" "" "--automatic-updates" "--automatic-updates"; madd="$madd --automatic-updates"; }
            changed=1
            local mnote2="detected from $dev; app is now built on Google base image $mid with automatic updates - test the build"
            [[ "$mid" != "$(gcp_id_build "$dprod" "$dline")" ]] && { mnote2="$mnote2; major move from $(gcp_id_build "$dprod" "$dline")"; GCP_FAMILY_CHANGES["$dprod"]="$dline|$mnl"; }
            [[ "$mcst" == "DEPRECATED" ]] && mnote2="$mnote2; WARNING: $mid is DEPRECATED - run the major script"
            [[ "$mcst" != "GA" && "$mcst" != "DEPRECATED" ]] && mnote2="$mnote2; $mid is $mcst - needs gcloud beta"
            record "$f" "$((srcline+1))" "gcp-no-base-image" "$mlabel" "(no --base-image)" "$madd" "UPDATED" "$mnote2${mnote:+; $mnote}"
          fi
        fi
        continue
      fi
    fi

    if [[ "$l" =~ $RE_FLAG ]]; then raw="${BASH_REMATCH[3]}"
    elif [[ "$l" =~ $RE_FLAG_ALONE ]] && (( i+1 < n )) && [[ "${L[$((i+1))]%$'\r'}" =~ $RE_LISTVAL ]]; then
      raw="${BASH_REMATCH[1]}"; vline=$((i+1))
    else continue; fi
    raw="${raw%\\}"
    if [[ "$raw" == '${{'* && "${L[$vline]}" =~ (\$\{\{[^}]*\}\}) ]]; then raw="${BASH_REMATCH[1]}"; fi   # GitHub Actions expression

    # ---- command block (shell continuation \ ` ^, or yaml list until blank/new step) ----
    local s=$i e=$i
    while (( s > 0 )); do
      local pl="${L[$((s-1))]%$'\r'}"
      [[ "$pl" =~ [\\\`^][[:space:]]*$ || "$pl" =~ ^[[:space:]]*-[[:space:]] || "$pl" =~ args: ]] || break
      [[ "$pl" =~ ^[[:space:]]*-[[:space:]]+(name|id): ]] && break
      s=$((s-1))
    done
    while (( e+1 < n )); do
      local cl="${L[$e]%$'\r'}" nl="${L[$((e+1))]%$'\r'}"
      if [[ "$cl" =~ [\\\`^][[:space:]]*$ ]] || { [[ "$nl" =~ ^[[:space:]]*-[[:space:]] ]] && ! [[ "$nl" =~ ^[[:space:]]*-[[:space:]]+(name|id): ]]; }; then e=$((e+1)); else break; fi
    done
    local block="" k; for (( k=s; k<=e; k++ )); do block+="${L[$k]%$'\r'}"$'\n'; done

    # ---- resolve runtime id (literal or variable) ----
    local id="$raw" id_line=$vline id_src="literal" stack=""
    if parse_ref "$raw"; then
      if [[ -n "${VAR_LINE[$REF_NAME]:-}" ]]; then id="${VAR_VAL[$REF_NAME]}"; id_line="${VAR_LINE[$REF_NAME]}"; id_src="var:$REF_NAME"
      elif [[ -n "$REF_DEFAULT" ]]; then id="$REF_DEFAULT"; id_src="default:$REF_NAME"
      else
        record "$f" "$((i+1))" "gcp-base-image" "?" "$raw" "-" "MANUAL_REVIEW" "runtime comes from \$$REF_NAME defined outside this repo (CI/Jenkins variable) - update it there"
        CONSUMED["$f:$((i+1))"]=1; continue
      fi
    fi
    if [[ "$id" == */* ]]; then stack="${id%/*}/"; id="${id##*/}"; fi
    local pl_; pl_=$(gcp_id_parse "$id") || continue          # not a runtime id (e.g. a container image)
    local product="${pl_%%|*}" line="${pl_#*|}" label; label=$(product_label "$product")

    # ---- region ----
    local region="$GCP_DEFAULT_REGION"
    if [[ "$block" =~ $RE_REGION ]]; then
      region="${BASH_REMATCH[2]}"
      if parse_ref "$region"; then region="${VAR_VAL[$REF_NAME]:-${REF_DEFAULT:-$GCP_DEFAULT_REGION}}"; fi
    fi

    # ---- target line ----
    local tgt new_line t_stage t_note
    tgt=$(gcp_target "$product" "$line" "$region"); IFS='|' read -r new_line t_stage t_note <<< "$tgt"
    local new_id; new_id=$(gcp_id_build "$product" "$new_line")
    local where=""; [[ "$id_src" != "literal" ]] && where=" (value from ${id_src#*:})"
    if [[ "$new_id" != "$id" ]]; then
      local old_ref="$stack$id" new_ref; GCP_REF_NOTE=""
      new_ref=$(gcp_new_ref "$old_ref" "$new_id" "$region")
      if [[ "$new_ref" != "$new_id" ]]; then
        L[$id_line]="${L[$id_line]/"$old_ref"/"$new_ref"}"; changed=1
        record "$f" "$((id_line+1))" "gcp-base-image" "$label" "$old_ref" "$new_ref" "UPDATED" "Cloud Run stage: $t_stage${GCP_REF_NOTE:+; $GCP_REF_NOTE}${t_note:+; $t_note}$where"
        GCP_FAMILY_CHANGES["$product"]="$line|$new_line"; CONSUMED["$f:$((id_line+1))"]=1
        new_id="$id"   # skip the plain-id rewrite below
      fi
      if [[ "$new_id" != "$id" ]]; then
      L[$id_line]="${L[$id_line]/"$id"/"$new_id"}"; changed=1
      local beta_note=""
      if [[ "$t_stage" != "GA" && "$t_stage" != "?" ]]; then
        local gk; for (( gk=s; gk<=e; gk++ )); do
          if [[ "${L[$gk]}" =~ gcloud[[:space:]]+run[[:space:]]+deploy ]]; then L[$gk]="${L[$gk]/gcloud run deploy/gcloud beta run deploy}"; beta_note="; switched to 'gcloud beta run deploy'"; break; fi
        done
      fi
      record "$f" "$((id_line+1))" "gcp-base-image" "$label" "$id" "$new_id" "UPDATED" "Cloud Run stage: $t_stage$beta_note${t_note:+; $t_note}$where"
      GCP_FAMILY_CHANGES["$product"]="$line|$new_line"
      fi
    else
      record "$f" "$((id_line+1))" "gcp-base-image" "$label" "$id" "$id" "UP_TO_DATE" "${t_note:-same line - patch handled below}$where"
    fi
    CONSUMED["$f:$((id_line+1))"]=1

    local want kind=""; [[ "$product" == "dotnet" ]] && kind="sdk"
    want=$(latest_in_line "$product" "$new_line" "$kind")

    # ---- automatic base image updates (Google applies runtime + OS patches) ----
    local RE_RUNW='(^|[^A-Za-z-])run([^A-Za-z-]|$)' RE_DEPW='(^|[^A-Za-z-])deploy([^A-Za-z-]|$)'
    if [[ "$block" =~ run[[:space:]]+deploy || ( "$block" =~ $RE_RUNW && "$block" =~ $RE_DEPW && "$block" != *functions* ) ]]; then
      if [[ "$block" == *--no-automatic-updates* ]]; then
        record "$f" "$((i+1))" "gcp-auto-update" "$label" "--no-automatic-updates" "-" "MANUAL_REVIEW" "automatic updates disabled - runtime patches only on redeploy (latest $label $new_line = ${want:-?})"
      elif [[ "$block" == *--automatic-updates* ]]; then
        record "$f" "$((i+1))" "gcp-auto-update" "$label" "--automatic-updates" "--automatic-updates" "UP_TO_DATE" "Google keeps $label $new_line patched (latest = ${want:-?})"
      elif [[ "$ENSURE_AUTOMATIC_UPDATES" == "true" ]]; then
        if gcp_add_flag "$i" "$vline" "$raw" "--automatic-updates" "--automatic-updates"; then
          changed=1
          record "$f" "$((i+1))" "gcp-auto-update" "$label" "(not set)" "--automatic-updates" "UPDATED" "Google applies $label $new_line patches automatically (latest = ${want:-?})"
        else
          record "$f" "$((i+1))" "gcp-auto-update" "$label" "(not set)" "--automatic-updates" "MANUAL_REVIEW" "inline args array - add '--automatic-updates'"
        fi
      else
        record "$f" "$((i+1))" "gcp-auto-update" "$label" "(not set)" "-" "SKIPPED" "ENSURE_AUTOMATIC_UPDATES=false"
      fi
    fi

    # ---- optional exact patch pin: GOOGLE_RUNTIME_VERSION ----
    if [[ -z "$want" ]]; then
      record "$f" "$((i+1))" "gcp-runtime-pin" "$label" "-" "-" "MANUAL_REVIEW" "no release data for $label $new_line"; continue
    fi
    if [[ "$block" =~ $RE_PIN ]]; then                     # existing pin -> update it
      local pv="${BASH_REMATCH[1]}" pin_line=-1
      for (( k=s; k<=e; k++ )); do [[ "${L[$k]}" == *GOOGLE_RUNTIME_VERSION=* ]] && { pin_line=$k; break; }; done
      if parse_ref "$pv"; then
        if [[ -n "${VAR_LINE[$REF_NAME]:-}" ]]; then pin_line="${VAR_LINE[$REF_NAME]}"; pv="${VAR_VAL[$REF_NAME]}"
        else record "$f" "$((pin_line+1))" "gcp-runtime-pin" "$label" "\$$REF_NAME" "$want" "MANUAL_REVIEW" "pin comes from \$$REF_NAME outside this repo - set it to $want"; continue; fi
      fi
      [[ "$product" == "eclipse-temurin" && "$pv" =~ ^[0-9]+$ ]] && want="${new_line}"
      if [[ "$pv" == "$want" ]]; then record "$f" "$((pin_line+1))" "gcp-runtime-pin" "$label" "$pv" "$want" "UP_TO_DATE" ""
      else L[$pin_line]="${L[$pin_line]/"$pv"/"$want"}"; changed=1
           record "$f" "$((pin_line+1))" "gcp-runtime-pin" "$label" "GOOGLE_RUNTIME_VERSION=$pv" "GOOGLE_RUNTIME_VERSION=$want" "UPDATED" "exact runtime pinned"; fi
      CONSUMED["$f:$((pin_line+1))"]=1
      continue
    fi
    if [[ "$PIN_RUNTIME_PATCH" != "true" || " $PIN_LANGS " != *" $product "* ]]; then continue; fi   # not pinned: Google patches
    # add a new pin
    local bl=$i added=0 RE_BENV='--(set|update)-build-env-vars(=|[[:space:]]+)(["'"'"']?)'
    for (( k=s; k<=e; k++ )); do
      if [[ "${L[$k]}" =~ $RE_BENV ]]; then
        local m="${BASH_REMATCH[0]}"
        if [[ "${L[$k]}" == *"$m^"* ]]; then break; fi        # custom delimiter -> manual
        L[$k]="${L[$k]/"$m"/"${m}GOOGLE_RUNTIME_VERSION=$want,"}"; added=1; bl=$k; break
      fi
    done
    if (( ! added )) && [[ "$block" == *--build-env-vars-file* ]]; then
      record "$f" "$((i+1))" "gcp-runtime-pin" "$label" "(not pinned)" "GOOGLE_RUNTIME_VERSION=$want" "MANUAL_REVIEW" "uses --build-env-vars-file - add the pin to that file"; continue
    fi
    if (( ! added )); then
      if ! gcp_add_flag "$i" "$vline" "$raw" "--set-build-env-vars GOOGLE_RUNTIME_VERSION=$want" "--set-build-env-vars=GOOGLE_RUNTIME_VERSION=$want"; then
        record "$f" "$((i+1))" "gcp-runtime-pin" "$label" "(not pinned)" "GOOGLE_RUNTIME_VERSION=$want" "MANUAL_REVIEW" "inline args array - add '--set-build-env-vars=GOOGLE_RUNTIME_VERSION=$want'"; continue
      fi
    fi
    changed=1
    record "$f" "$((bl+1))" "gcp-runtime-pin" "$label" "(not pinned)" "GOOGLE_RUNTIME_VERSION=$want" "UPDATED" "exact runtime pinned (build env var)"
  done

  if (( changed )); then
    local tmp="$f.rtu.tmp"
    : > "$tmp"
    for (( i=0; i<n; i++ )); do
      printf '%s\n' "${L[$i]}" >> "$tmp"
      [[ -n "${INS[$i]:-}" ]] && printf '%s\n' "${INS[$i]}" >> "$tmp"
    done
    cat "$tmp" > "$f"; rm -f "$tmp"
  fi
}

# app files that must follow a major runtime change (major script)
sync_app_files() {
  local product line new_line old_maj new_maj latest f ln l v nv
  for product in "${!GCP_FAMILY_CHANGES[@]}"; do
    IFS='|' read -r line new_line <<< "${GCP_FAMILY_CHANGES[$product]}"
    old_maj="${line%%.*}"; new_maj="${new_line%%.*}"
    latest=$(latest_in_line "$product" "$new_line" "")
    shopt -s globstar nullglob
    case "$product" in
      nodejs)
        for f in **/package.json **/.nvmrc **/.node-version; do
          [[ "$f" =~ (^|/)node_modules/ ]] && continue
          ln=0
          while IFS= read -r l || [[ -n "$l" ]]; do
            ln=$((ln+1)); l="${l%$'\r'}"
            if [[ "$f" == *package.json ]]; then
              [[ "$l" =~ \"node\"[[:space:]]*:[[:space:]]*\"([^\"]+)\" ]] || continue
            else
              [[ "$l" =~ ^[[:space:]]*(v?[0-9][0-9.x]*)[[:space:]]*$ ]] || continue
            fi
            v="${BASH_REMATCH[1]}"
            [[ "$v" =~ ^([~^>=<v ]*)$old_maj((\.[0-9x*]+)*)(.*)$ ]] || continue
            local op="${BASH_REMATCH[1]}" rest="${BASH_REMATCH[2]}" tail="${BASH_REMATCH[4]}"
            if [[ "$rest" =~ ^(\.[x*])+$ || -z "$rest" ]]; then nv="${op}${new_maj}${rest}${tail}"
            else nv="${op}$(truncate_ver "$latest" "$(precision "${new_maj}${rest}")")${tail}"; fi
            replace_on_line "$f" "$ln" "$v" "$nv"
            record "$f" "$ln" "app-sync" "nodejs" "$v" "$nv" "UPDATED" "kept in sync with nodejs$new_maj base image"
          done < "$f"
        done ;;
      python)
        for f in **/.python-version **/runtime.txt; do
          ln=0
          while IFS= read -r l || [[ -n "$l" ]]; do
            ln=$((ln+1)); l="${l%$'\r'}"
            [[ "$l" =~ ^[[:space:]]*(python-)?(${line//./\\.}(\.[0-9]+)?)[[:space:]]*$ ]] || continue
            v="${BASH_REMATCH[2]}"; nv=$(truncate_ver "$latest" "$(precision "$v")")
            replace_on_line "$f" "$ln" "$v" "$nv"
            record "$f" "$ln" "app-sync" "python" "$v" "$nv" "UPDATED" "kept in sync with python${new_line//./} base image"
          done < "$f"
        done ;;
      dotnet)
        local sdk; sdk=$(latest_in_line dotnet "$new_line" sdk)
        for f in **/*.csproj **/*.fsproj **/global.json; do
          ln=0
          while IFS= read -r l || [[ -n "$l" ]]; do
            ln=$((ln+1)); l="${l%$'\r'}"
            if [[ "$l" =~ \<TargetFramework\>(net${old_maj}\.0[^<]*)\</TargetFramework\> ]]; then
              v="${BASH_REMATCH[1]}"; nv="${v/net${old_maj}.0/net${new_maj}.0}"
              replace_on_line "$f" "$ln" "$v" "$nv"
              record "$f" "$ln" "app-sync" "dotnet" "$v" "$nv" "UPDATED" "required for dotnet$new_maj runtime - review breaking changes"
            elif [[ "$l" =~ \<TargetFrameworks\>([^<]*net${old_maj}\.0[^<]*)\</TargetFrameworks\> ]]; then
              record "$f" "$ln" "app-sync" "dotnet" "${BASH_REMATCH[1]}" "-" "MANUAL_REVIEW" "multi-target project - add net${new_maj}.0"
            elif [[ "$f" == *global.json && "$l" =~ \"version\"[[:space:]]*:[[:space:]]*\"(${old_maj}\.0\.[0-9]+)\" && -n "$sdk" ]]; then
              v="${BASH_REMATCH[1]}"; replace_on_line "$f" "$ln" "$v" "$sdk"
              record "$f" "$ln" "app-sync" "dotnet" "$v" "$sdk" "UPDATED" "global.json SDK for .NET $new_line"
            fi
          done < "$f"
        done ;;
      eclipse-temurin)
        for f in **/pom.xml **/build.gradle **/build.gradle.kts; do
          ln=0
          while IFS= read -r l || [[ -n "$l" ]]; do
            ln=$((ln+1)); l="${l%$'\r'}"
            if [[ "$l" =~ \<(java\.version|maven\.compiler\.(release|source|target))\>([0-9.]+)\< || "$l" =~ (JavaLanguageVersion\.of|VERSION_)\(?([0-9_]+)\)? ]]; then
              record "$f" "$ln" "app-sync" "java" "$(echo "$l" | sed -E 's/^[[:space:]]+//')" "-" "SKIPPED" "compile target left as is - runs on java$new_maj; bump when code is ready"
            fi
          done < "$f"
        done ;;
    esac
    shopt -u globstar nullglob
  done
}

# ============================== per-repo worker ==============================
#  Writes:  $DATA_DIR/<safe>.details.tsv   $DATA_DIR/<safe>.repo.tsv   $TXT_DIR/<safe>.txt
process_repo() {
  local idx="$1" total="$2" repo="$3" base="$4" poc_name="$5" poc_email="$6" poc_gh="$7" paths="$8" rname="$9" clone_url="${10}" tok_name="${11}"
  local safe="${repo//\//__}" t0=$SECONDS
  local dir="$REPOS_DIR/$rname" det="$DATA_DIR/$safe.details.tsv" sum="$DATA_DIR/$safe.repo.tsv"
  local txt="$TXT_DIR/$rname.txt" ph='{repo}' url
  url="${CLONE_URL_TEMPLATE//"$ph"/$repo}"
  [[ -n "$clone_url" && -z "$CLONE_URL_FORCED" ]] && url="$clone_url"
  local files_scanned=0 found=0 updated=0 uptodate=0 skipped=0 review=0
  local repo_status="" pr_url="-" message=""
  : > "$det"

  finish() {   # writes repo summary + txt report + console progress
    local secs=$(( SECONDS - t0 ))
    printf '%s\t%s\t%s\t%s\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%s\t%s\t%ss\n' \
      "$repo" "$poc_name" "$poc_email" "${base:--}" "$BRANCH" "$files_scanned" "$found" "$updated" \
      "$uptodate" "$skipped" "$review" "$repo_status" "$pr_url" "${message:--}" "$secs" > "$sum"
    write_repo_txt "$repo" "$poc_name" "$poc_email" "${base:--}" "$files_scanned" "$found" "$updated" \
      "$uptodate" "$skipped" "$review" "$repo_status" "$pr_url" "$message" "$secs" "$det" > "$txt"
    local col="$C_G"; [[ "$repo_status" =~ FAILED ]] && col="$C_R"; [[ "$repo_status" =~ ^(NO_CHANGES|NO_RUNTIME_FOUND)$ ]] && col="$C_C"
    printf '  [%3d/%d] %-45s %s%-17s%s updated=%-3d review=%-3d %s\n' "$idx" "$total" "$repo" \
      "$col" "$repo_status" "$C_0" "$updated" "$review" "$([[ "$pr_url" != "-" ]] && echo "$pr_url")" >&3
    [[ "$CLEAN_REPOS" == "true" ]] && { cd "$ROOT_DIR" 2>/dev/null; rm -rf "$dir"; }
  }

  # ---------- token: Token_Name column -> that environment variable, else GITHUB_TOKEN ----------
  if [[ -n "$tok_name" ]]; then
    if [[ -n "${!tok_name:-}" ]]; then GITHUB_TOKEN="${!tok_name}"
    else repo_status="CLONE_FAILED"; message="token variable $tok_name is not set (map the Jenkins credential to $tok_name)"; finish; return; fi
  fi
  if [[ -z "$GITHUB_TOKEN" && "$DRY_RUN" != "true" ]]; then
    repo_status="CLONE_FAILED"; message="no GitHub token (set GITHUB_TOKEN or Token_Name)"; finish; return
  fi

  # ---------- clone ----------
  rm -rf "$dir"
  local auth_b64; auth_b64=$(printf 'x-access-token:%s' "$GITHUB_TOKEN" | base64 | tr -d '\n')
  export GIT_TERMINAL_PROMPT=0
  if [[ -n "$GITHUB_TOKEN" && "$url" == https://* ]]; then
    export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.extraHeader" GIT_CONFIG_VALUE_0="Authorization: Basic $auth_b64"
  fi
  if ! git clone --quiet --depth 1 ${base:+--branch "$base"} "$url" "$dir" 2>"$dir.clone.err"; then
    repo_status="CLONE_FAILED"; message="$(grep -m1 -iE 'fatal|error|denied|not found' "$dir.clone.err" 2>/dev/null | tr '\t' ' ')"
    rm -f "$dir.clone.err"; finish; return
  fi
  rm -f "$dir.clone.err"
  cd "$dir" || { repo_status="CLONE_FAILED"; message="cd failed"; finish; return; }
  [[ -z "$base" ]] && base="$(git rev-parse --abbrev-ref HEAD)"
  git checkout -q -b "$BRANCH"

  # ---------- discover deployment files ----------
  local -a files=() gcp_files=() globs=()
  shopt -s globstar nullglob dotglob
  if [[ -n "$paths" ]]; then IFS=';' read -r -a globs <<< "$paths"
  else globs=('**/*.yaml' '**/*.yml' '**/*.tf' '**/*.json' '**/*.sh' '**/*.bash' '**/*.ps1' '**/*.cmd' '**/*.bat'
              '**/Makefile' '**/*.mk' '**/Jenkinsfile*' '**/*.groovy' '**/*.env' '**/.env*' '**/*.toml'); fi
  local g f
  declare -A seen=()
  for g in "${globs[@]}"; do
    g="${g#./}"; [[ -z "$g" ]] && continue
    for f in $g; do
      [[ -f "$f" ]] || continue
      [[ "$f" =~ (^|/)(\.git|node_modules|vendor|\.terraform|dist|build|target)/ ]] && continue
      [[ "$f" =~ (package-lock|package|composer|tsconfig|yarn|\.eslintrc|renovate)\.json$ && -z "$paths" ]] && continue
      [[ -n "${seen[$f]:-}" ]] && continue
      seen[$f]=1; gcp_files+=("$f")   # gcloud deploy commands are scanned everywhere (CI files included)
      if [[ "$INCLUDE_CI_FILES" != "true" && -z "$paths" ]]; then
        [[ "$f" =~ (^|/)(\.github|\.gitlab|\.circleci|\.azure-pipelines)/ || "$f" =~ (\.gitlab-ci|azure-pipelines|bitbucket-pipelines)\.ya?ml$ ]] && continue
      fi
      files+=("$f")
    done
  done
  shopt -u globstar nullglob dotglob

  # ---------- scan + update ----------
  local Q="[\"']"
  local RE_COMMENT='^[[:space:]]*(#|//)'
  local RE_LAMBDA="^[[:space:]]*-?[[:space:]]*${Q}?runtime${Q}?[[:space:]]*[:=][[:space:]]*${Q}?(nodejs[0-9]+\.x|python3\.[0-9]+|java[0-9]+(\.al2(023)?)?|ruby[0-9]+\.[0-9]+|dotnet[0-9]+)${Q}?[[:space:],]*$"
  local RE_KEY="^[[:space:]]*-?[[:space:]]*${Q}?(nodejs|node|python|java|golang|go|dotnet|ruby|php)[-_]?version${Q}?[[:space:]]*[:=][[:space:]]*${Q}?([0-9][0-9A-Za-z._-]*)"
  local RE_ENVNAME="^[[:space:]]*-?[[:space:]]*name:[[:space:]]*${Q}?(NODEJS|NODE|PYTHON|JAVA|GOLANG|GO|DOTNET|RUBY|PHP)_VERSION${Q}?[[:space:]]*$"
  local RE_ENVVAL="^[[:space:]]*value:[[:space:]]*${Q}?([0-9][0-9A-Za-z._-]*)"
  local RE_IMAGE="^[[:space:]]*-?[[:space:]]*${Q}?image${Q}?[[:space:]]*[:=][[:space:]]*${Q}?([^\"'[:space:],]+)"
  local RE_REPO="^[[:space:]]*${Q}?repository${Q}?[[:space:]]*:[[:space:]]*${Q}?([^\"'[:space:]]+)"
  local RE_TAG="^[[:space:]]*${Q}?tag${Q}?[[:space:]]*:[[:space:]]*${Q}?([^\"'[:space:]]+)"

  # record <file> <line> <type> <runtime> <old token> <new token> <status> <note>
  record() {
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "${6:--}" "$7" "${8:--}" >> "$det"
    found=$((found+1))
    case "$7" in UPDATED) updated=$((updated+1)) ;; UP_TO_DATE) uptodate=$((uptodate+1)) ;;
                 SKIPPED) skipped=$((skipped+1)) ;; *) review=$((review+1)) ;; esac
  }

  # handle_version <file> <line> <type> <product> <value> [hub_repo] [image_name]
  handle_version() {
    local file="$1" ln="$2" type="$3" product="$4" value="$5" hub="${6:-}" iname="${7:-}"
    local core sfx res new st note label old_tok new_tok
    label=$(product_label "$product")
    if [[ ! "$value" =~ ^([0-9]+(\.[0-9]+)*)(.*)$ ]]; then
      record "$file" "$ln" "$type" "$label" "${iname:+$iname:}$value" "-" "SKIPPED" "non-numeric tag"; return
    fi
    core="${BASH_REMATCH[1]}"; sfx="${BASH_REMATCH[3]}"
    if [[ "$sfx" =~ ^[_+] ]]; then
      record "$file" "$ln" "$type" "$label" "${iname:+$iname:}$value" "-" "MANUAL_REVIEW" "build-number style tag"; return
    fi
    res=$(resolve_generic "$product" "$core")
    IFS='|' read -r new st note <<< "$res"
    old_tok="$value"; new_tok="${new}${sfx}"
    if [[ "$st" == "UPDATED" && "$type" == image* && -n "$hub" && "$VERIFY_IMAGE_TAGS" == "true" ]]; then
      if ! hub_tag_exists "$hub" "$new_tok"; then
        record "$file" "$ln" "$type" "$label" "${iname:+$iname:}$old_tok" "${iname:+$iname:}$new_tok" "TAG_NOT_FOUND" "tag not on Docker Hub - not changed"; return
      fi
    fi
    if [[ "$st" == "UPDATED" ]]; then
      if [[ -n "$iname" && "$type" == "image" ]]; then replace_on_line "$file" "$ln" "$iname:$old_tok" "$iname:$new_tok"
      else replace_on_line "$file" "$ln" "$old_tok" "$new_tok"; fi
      record "$file" "$ln" "$type" "$label" "${iname:+$iname:}$old_tok" "${iname:+$iname:}$new_tok" "UPDATED" "$note"
    else
      cycle_is_eol "$product" "$core" && note="${note:+$note; }WARNING: current $label release line is END-OF-LIFE"
      record "$file" "$ln" "$type" "$label" "${iname:+$iname:}$old_tok" "${new:+${iname:+$iname:}$new$sfx}" "$st" "$note"
    fi
  }

  # ---- GCP gcloud deploy commands (pass 1) ----
  declare -A CONSUMED=() GCP_FAMILY_CHANGES=()
  local gfiles_hit=0
  for f in "${gcp_files[@]}"; do
    local before=$found
    scan_gcp_file "$f"
    (( found > before )) && gfiles_hit=$((gfiles_hit+1))
  done
  [[ "$UPDATE_MODE" == "major" && ${#GCP_FAMILY_CHANGES[@]} -gt 0 ]] && sync_app_files

  local line l n env_fam pend_repo pend_until ref iname itag map product hub res new st note
  for f in "${files[@]}"; do
    grep -qiE 'runtime|version|image|repository' "$f" 2>/dev/null || continue
    files_scanned=$((files_scanned+1))
    grep -qE -- '--(base-image|runtime)|run\.googleapis\.com/base-images|base_image_uri' "$f" 2>/dev/null && continue   # handled by GCP pass
    n=0; env_fam=""; pend_repo=""; pend_until=0
    shopt -s nocasematch
    while IFS= read -r line || [[ -n "$line" ]]; do
      n=$((n+1)); l="${line%$'\r'}"
      [[ "$l" =~ $RE_COMMENT ]] && continue
      [[ -n "${CONSUMED[$f:$n]:-}" ]] && continue

      if [[ "$l" =~ $RE_LAMBDA ]]; then
        local id="${BASH_REMATCH[1],,}"
        res=$(resolve_lambda "$id"); IFS='|' read -r new st note <<< "$res"
        if [[ "$st" == "UPDATED" ]]; then replace_on_line "$f" "$n" "${BASH_REMATCH[1]}" "$new"
        elif cycle_is_eol aws-lambda "$id"; then note="${note:+$note; }WARNING: Lambda $id is DEPRECATED/EOL"; fi
        record "$f" "$n" "lambda" "lambda-${id%%[0-9]*}" "$id" "${new:-}" "$st" "$note"
        continue
      fi
      if [[ "$l" =~ $RE_KEY ]]; then
        handle_version "$f" "$n" "version-key" "$(key_to_product "${BASH_REMATCH[1]}")" "${BASH_REMATCH[2]}"
        continue
      fi
      if [[ "$l" =~ $RE_ENVNAME ]]; then env_fam="${BASH_REMATCH[1]}"; continue; fi
      if [[ -n "$env_fam" ]]; then
        if [[ "$l" =~ $RE_ENVVAL ]]; then
          handle_version "$f" "$n" "env-var" "$(key_to_product "$env_fam")" "${BASH_REMATCH[1]}"
        fi
        env_fam=""; continue
      fi
      if [[ "$l" =~ $RE_IMAGE ]]; then
        ref="${BASH_REMATCH[1]}"
        [[ "$ref" == *'$'* || "$ref" == *'{{'* || "$ref" == *'@sha256:'* ]] && continue
        local last="${ref##*/}"
        [[ "$last" == *:* ]] || continue
        itag="${last##*:}"; iname="${ref%:*}"
        map=$(map_image "$iname") || continue
        IFS='|' read -r product hub <<< "$map"
        handle_version "$f" "$n" "image" "$product" "$itag" "$hub" "$iname"
        continue
      fi
      if [[ "$l" =~ $RE_REPO ]]; then
        pend_repo="${BASH_REMATCH[1]}"; pend_until=$((n+6)); continue
      fi
      if [[ -n "$pend_repo" && "$l" =~ $RE_TAG ]]; then
        if (( n <= pend_until )) && map=$(map_image "$pend_repo"); then
          IFS='|' read -r product hub <<< "$map"
          handle_version "$f" "$n" "image-tag" "$product" "${BASH_REMATCH[1]}" "$hub" "$pend_repo"
        fi
        pend_repo=""; continue
      fi
    done < "$f"
    shopt -u nocasematch
  done

  # ---------- commit / push / PR ----------
  files_scanned=$(( files_scanned + gfiles_hit ))
  if (( found == 0 )); then repo_status="NO_RUNTIME_FOUND"; finish; return; fi
  if (( updated == 0 )) || git diff --quiet; then repo_status="NO_CHANGES"; finish; return; fi

  git diff > "$TXT_DIR/$rname.diff" 2>/dev/null || true
  git -c user.name="$GIT_USER_NAME" -c user.email="$GIT_USER_EMAIL" commit -qam \
      "chore(runtime): ${MODE_LABEL,,} runtime version updates in deployment files" \
      -m "Automated by $SCRIPT_NAME ($updated change(s))."

  if [[ "$DRY_RUN" == "true" ]]; then repo_status="DRY_RUN"; message="diff saved: $rname.diff"; finish; return; fi

  if ! git push -q -f origin "$BRANCH" 2>"$WORK_DIR/$safe.push.err"; then
    repo_status="PUSH_FAILED"; message="$(grep -m1 -iE 'fatal|error|denied|rejected|protected' "$WORK_DIR/$safe.push.err" | tr '\t' ' ')"; finish; return
  fi

  local body title owner="${repo%%/*}" num
  title="chore(runtime): ${MODE_LABEL} runtime version update ($updated change(s))"
  body=$(build_pr_body "$det" "$poc_name" "$poc_gh")
  gh_api GET "/repos/$repo/pulls?state=open&head=$owner:$BRANCH&base=$base" || true
  num=""; [[ "$GH_CODE" =~ ^2 ]] && num=$(jq -r '.[0].number // empty' <<< "$GH_BODY" 2>/dev/null)
  if [[ -n "$num" ]]; then
    if gh_api PATCH "/repos/$repo/pulls/$num" "$(jq -n --arg t "$title" --arg b "$body" '{title:$t, body:$b}')"; then
      repo_status="PR_UPDATED"; pr_url=$(jq -r '.html_url' <<< "$GH_BODY")
    else repo_status="PR_FAILED"; message="update PR #$num HTTP $GH_CODE"; fi
  else
    if gh_api POST "/repos/$repo/pulls" "$(jq -n --arg t "$title" --arg b "$body" --arg h "$BRANCH" --arg base "$base" \
            '{title:$t, body:$b, head:$h, base:$base, maintainer_can_modify:true}')"; then
      repo_status="PR_CREATED"; pr_url=$(jq -r '.html_url' <<< "$GH_BODY"); num=$(jq -r '.number' <<< "$GH_BODY")
    else
      repo_status="PR_FAILED"; message="create PR HTTP $GH_CODE: $(jq -r '.errors[0].message // .message // empty' <<< "$GH_BODY" 2>/dev/null | tr '\t' ' ')"
    fi
  fi
  if [[ -n "$num" && "$repo_status" =~ ^PR_(CREATED|UPDATED)$ ]]; then
    [[ -n "$PR_LABELS" ]] && gh_api POST "/repos/$repo/issues/$num/labels" \
        "$(jq -n --arg l "$PR_LABELS" '{labels: ($l|split(",")|map(gsub("^ +| +$";""))|map(select(length>0)))}')" >/dev/null || true
    [[ -n "$poc_gh" ]] && { gh_api POST "/repos/$repo/pulls/$num/requested_reviewers" \
        "$(jq -n --arg r "$poc_gh" '{reviewers: ($r|split(",")|map(select(length>0)))}')" >/dev/null || message="reviewer '$poc_gh' not added (HTTP $GH_CODE)"; }
  fi
  finish
}

build_pr_body() {
  local det="$1" poc="$2" gh="$3"
  echo "## Runtime version update — ${MODE_LABEL}"
  echo
  echo "Automated by \`$SCRIPT_NAME\` · ${BUILD_REF}"
  echo
  echo "### Updated"
  echo "| File | Line | Type | Runtime | Old | New |"
  echo "|---|---:|---|---|---|---|"
  awk -F'\t' '$7=="UPDATED"{printf "| `%s` | %s | %s | %s | `%s` | `%s` |\n",$1,$2,$3,$4,$5,$6}' "$det"
  if awk -F'\t' '$7!="UPDATED" && $7!="UP_TO_DATE"{f=1} END{exit !f}' "$det"; then
    echo
    echo "### Not changed — please check"
    echo "| File | Line | Runtime | Current | Status | Note |"
    echo "|---|---:|---|---|---|---|"
    awk -F'\t' '$7!="UPDATED" && $7!="UP_TO_DATE"{printf "| `%s` | %s | %s | `%s` | %s | %s |\n",$1,$2,$4,$5,$7,$8}' "$det"
  fi
  echo
  echo "### Checklist"
  echo "- [ ] CI pipeline green"
  echo "- [ ] Deployed to dev/staging and smoke tested"
  [[ "$UPDATE_MODE" == "major" ]] && echo "- [ ] Breaking changes of the new major version reviewed (release notes / migration guide)"
  echo
  echo "POC: ${poc:-n/a}${gh:+ (@$gh)}"
  echo
  echo "_Re-running the job updates this PR (branch \`$BRANCH\`)._"
}

# ------------------------------- report writers ------------------------------
HR="=================================================================================================================================="
SR="----------------------------------------------------------------------------------------------------------------------------------"
# file_counts <details.tsv> <repo result>  -> "discovered updated skipped failed"
#   per deployment FILE: Updated = >=1 change | Failed = review/tag-missing and no change
#   (or changes that could not be pushed / PR'd) | Skipped = all up to date / skipped
file_counts() {
  local det="$1" st="$2"
  [[ -s "$det" ]] || { echo "0 0 0 0"; return; }
  awk -F'\t' -v st="$st" '
    { f=$1; seen[f]=1
      if ($7=="UPDATED") upd[f]=1
      else if ($7!="UP_TO_DATE" && $7!="SKIPPED") bad[f]=1 }
    END { for (f in seen) { d++
            if (f in upd) { if (st ~ /FAILED/) x++; else u++ }
            else if (f in bad) x++; else k++ }
          printf "%d %d %d %d\n", d, u, k, x }' "$det"
}

write_repo_txt() {
  local repo="$1" pn="$2" pe="$3" base="$4" fs="$5" fo="$6" up="$7" ut="$8" sk="$9" rv="${10}" st="${11}" pr="${12}" msg="${13}" secs="${14}" det="${15}"
  echo "$HR"
  printf ' REPOSITORY : %s\n POC        : %s <%s>\n BASE       : %s   ->   BRANCH: %s\n MODE       : %s\n' "$repo" "${pn:--}" "${pe:--}" "$base" "$BRANCH" "$MODE_LABEL"
  echo "$HR"
  if [[ -s "$det" ]]; then
    printf ' %-40s %5s  %-17s %-14s %-36s %-36s %-14s %s\n' "DEPLOYMENT FILE" "LINE" "TYPE" "RUNTIME" "OLD VERSION" "NEW VERSION" "STATUS" "NOTE"
    echo "$SR"
    awk -F'\t' '{ printf " %-40s %5s  %-17s %-14s %-36s %-36s %-14s %s\n",$1,$2,$3,$4,$5,$6,$7,($8=="-"?"":$8) }' "$det"
  else
    echo " (no runtime versions found in deployment files)"
  fi
  echo "$SR"
  local fc; fc=$(file_counts "$det" "$st"); local fd fu fk fx; read -r fd fu fk fx <<< "$fc"
  printf ' DEPLOYMENT FILES : discovered=%s | updated=%s | skipped (up to date)=%s | failed / needs review=%s\n' "$fd" "$fu" "$fk" "$fx"
  printf ' REPO SUMMARY : files scanned=%s | runtimes found=%s | updated=%s | up-to-date=%s | skipped=%s | needs review=%s\n' "$fs" "$fo" "$up" "$ut" "$sk" "$rv"
  printf ' RESULT       : %s%s\n' "$st" "$([[ -n "$msg" && "$msg" != "-" ]] && echo "  ($msg)")"
  printf ' PULL REQUEST : %s\n' "$pr"
  printf ' DURATION     : %ss\n' "$secs"
  echo "$HR"
  echo
}

write_total_summary() {
  local all_det="$1" all_sum="$2" rfs="${3:-}"
  local repos ok_pr upd_pr nochg norun dry failed refs r_upd r_utd r_skip r_rev
  repos=$(wc -l < "$all_sum" | tr -d ' ')
  ok_pr=$(awk -F'\t' '$12=="PR_CREATED"' "$all_sum" | wc -l | tr -d ' ')
  upd_pr=$(awk -F'\t' '$12=="PR_UPDATED"' "$all_sum" | wc -l | tr -d ' ')
  nochg=$(awk -F'\t' '$12=="NO_CHANGES"' "$all_sum" | wc -l | tr -d ' ')
  norun=$(awk -F'\t' '$12=="NO_RUNTIME_FOUND"' "$all_sum" | wc -l | tr -d ' ')
  dry=$(awk -F'\t' '$12=="DRY_RUN"' "$all_sum" | wc -l | tr -d ' ')
  failed=$(awk -F'\t' '$12 ~ /FAILED/' "$all_sum" | wc -l | tr -d ' ')
  refs=$(wc -l < "$all_det" | tr -d ' ')
  r_upd=$(awk -F'\t' '$7=="UPDATED"' "$all_det" | wc -l | tr -d ' ')
  r_utd=$(awk -F'\t' '$7=="UP_TO_DATE"' "$all_det" | wc -l | tr -d ' ')
  r_skip=$(awk -F'\t' '$7=="SKIPPED"' "$all_det" | wc -l | tr -d ' ')
  r_rev=$(( refs - r_upd - r_utd - r_skip ))
  local W="##################################################################################################################################"
  echo "$W"
  printf '  TOTAL SUMMARY — RUNTIME VERSION UPDATE (%s)%s\n' "$MODE_LABEL" "$([[ "$DRY_RUN" == "true" ]] && echo "   [DRY RUN]")"
  printf '  Run: %s   |   Duration: %ss   |   Parallel: %s   |   CSV: %s\n' "$RUN_HUMAN" "$(( SECONDS - RUN_T0 ))" "$MAX_PARALLEL" "$(basename "$REPO_LIST")"
  echo "$W"
  echo "  REPOSITORIES"
  printf '    %-34s : %s\n' "Total processed" "$repos" "PRs created" "$ok_pr" "PRs updated (already open)" "$upd_pr" \
        "Dry-run (changes, no PR)" "$dry" "Already up to date" "$nochg" "No runtime in deploy files" "$norun" "Failed" "$failed"
  echo
  if [[ -s "$rfs" ]]; then
    echo "  DEPLOYMENT FILES (all repos)"
    awk -F'\t' '{d+=$6;u+=$7;k+=$8;x+=$9} END{printf "    %-34s : %d\n    %-34s : %d\n    %-34s : %d\n    %-34s : %d\n","Discovered",d,"Updated",u,"Skipped (up to date)",k,"Failed / needs review",x}' "$rfs"
    echo
  fi
  echo "  RUNTIME REFERENCES (all repos)"
  printf '    %-34s : %s\n' "Found" "$refs" "Updated" "$r_upd" "Up to date" "$r_utd" "Skipped" "$r_skip" "Needs manual review / tag missing" "$r_rev"
  echo
  echo "  UPDATES BY RUNTIME"
  printf '    %-16s %8s %10s %10s %10s\n' "RUNTIME" "FOUND" "UPDATED" "UP-TO-DATE" "REVIEW"
  awk -F'\t' '{f[$4]++; if($7=="UPDATED")u[$4]++; else if($7=="UP_TO_DATE")d[$4]++; else if($7!="SKIPPED")r[$4]++}
       END{for(k in f) printf "    %-16s %8d %10d %10d %10d\n",k,f[k],u[k]+0,d[k]+0,r[k]+0}' "$all_det" | sort
  echo
  echo "  VERSION CHANGES (old -> new : count)"
  awk -F'\t' '$7=="UPDATED"{c[$4": "$5"  ->  "$6]++} END{for(k in c) printf "    %-70s : %d\n",k,c[k]}' "$all_det" | sort
  echo
  if [[ -s "$rfs" ]]; then
    echo "  DEPLOYMENT FILES PER REPOSITORY"
    printf '    %-36s %10s %8s %8s %7s  %-8s %s\n' "REPOSITORY" "DISCOVERED" "UPDATED" "SKIPPED" "FAILED" "PR" "POC EMAIL"
    echo "    ${SR:0:124}"
    awk -F'\t' '{printf "    %-36s %10s %8s %8s %7s  %-8s %s\n",$1,$6,$7,$8,$9,$10,($4==""?"-":$4)}' "$rfs"
    echo
  fi
  echo "  PER-REPOSITORY RESULT"
  printf '    %-40s %-22s %6s %8s %7s  %-17s %s\n' "REPOSITORY" "POC" "FOUND" "UPDATED" "REVIEW" "RESULT" "PULL REQUEST / MESSAGE"
  echo "    ${SR:0:124}"
  awk -F'\t' '{m=($13!="-")?$13:$14; printf "    %-40s %-22s %6s %8s %7s  %-17s %s\n",$1,substr($2,1,22),$7,$8,$11,$12,m}' "$all_sum"
  if (( failed > 0 )); then
    echo; echo "  FAILED REPOSITORIES"
    awk -F'\t' '$12 ~ /FAILED/ {printf "    %-40s %-14s %s\n",$1,$12,$14}' "$all_sum"
  fi
  echo "$W"
}

write_excel() {   # <xlsx> <details.tsv> <repos.tsv> <summary.txt>
  local py=""
  for c in python3 python py; do
    if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import openpyxl' >/dev/null 2>&1; then py="$c"; break; fi
  done
  [[ -z "$py" ]] && return 1
  ( cd "$REPORT_DIR" && "$py" - "$(basename "$1")" "data/$(basename "$2")" "data/$(basename "$3")" "$(basename "$4")" "$MODE_LABEL" "data/$(basename "$5")" <<'PY'
import sys
from openpyxl import Workbook
from openpyxl.styles import Font, PatternFill, Alignment
from openpyxl.utils import get_column_letter
out, det, rep, summ, mode, rfs = sys.argv[1:7]
wb = Workbook()
HDR = PatternFill("solid", fgColor="1F3864"); HF = Font(bold=True, color="FFFFFF")
COL = {"UPDATED":"C6EFCE","UP_TO_DATE":"DDEBF7","SKIPPED":"EDEDED","MANUAL_REVIEW":"FFEB9C","TAG_NOT_FOUND":"FFC7CE",
       "PR_CREATED":"C6EFCE","PR_UPDATED":"C6EFCE","DRY_RUN":"FFF2CC","NO_CHANGES":"DDEBF7","NO_RUNTIME_FOUND":"EDEDED"}
def sheet(ws, header, rows, status_col):
    ws.append(header)
    for c in ws[1]: c.fill, c.font = HDR, HF
    for r in rows:
        ws.append(r)
        st = str(r[status_col]) if status_col is not None else ""
        color = COL.get(st, "FFC7CE" if "FAILED" in st else None)
        if color: ws.cell(ws.max_row, status_col+1).fill = PatternFill("solid", fgColor=color)
    ws.freeze_panes = "A2"; ws.auto_filter.ref = ws.dimensions
    for i, _ in enumerate(header, 1):
        w = max(len(str(ws.cell(r, i).value or "")) for r in range(1, ws.max_row+1))
        ws.column_dimensions[get_column_letter(i)].width = min(max(10, w+2), 70)
def tsv(p):
    with open(p, encoding="utf-8") as f: return [l.rstrip("\n").split("\t") for l in f if l.strip()]
# ---- sheet 1: Summary Report (one row per repository) ----
sr = wb.active; sr.title = "Summary Report"
srows = []
for r in tsv(rfs):
    srows.append([r[0], int(r[5]), int(r[6]), int(r[7]), int(r[8]), r[9], r[3].replace(",", ", ") or "-", r[11], r[10] if r[10] != "-" else ""])
tot = [sum(x[i] for x in srows) for i in (1, 2, 3, 4)]
sheet(sr, ["Repository name", "Total Deployment files Discovered", "Total Deployment files Updated",
           "Total Deployment files Skipped", "Total Deployment files Failed", "PR ID", "POC Email", "Result", "PR URL"], srows, 7)
sr.append(["TOTAL", *tot, "", "", "", ""])
for c in sr[sr.max_row]: c.font = Font(bold=True)
for i, row in enumerate(srows, 2):
    if row[8]:
        cell = sr.cell(i, 6); cell.hyperlink = row[8]; cell.font = Font(color="0563C1", underline="single")
ws = wb.create_sheet("Overall Summary")
ws["A1"] = f"Runtime version update — {mode}"; ws["A1"].font = Font(bold=True, size=14)
with open(summ, encoding="utf-8") as f:
    for i, line in enumerate(f, 3): ws.cell(i, 1, line.rstrip("\n")).font = Font(name="Consolas", size=10)
ws.column_dimensions["A"].width = 150
rrows = []
for r in tsv(rep):
    for i in (5,6,7,8,9,10): r[i] = int(r[i])
    rrows.append(r)
sheet(wb.create_sheet("Repo Summary"), ["Repository","POC","POC Email","Base Branch","PR Branch","Files Scanned","Runtimes Found",
      "Updated","Up To Date","Skipped","Needs Review","Result","Pull Request","Message","Duration"], rrows, 11)
drows = []
for r in tsv(det):
    r[2] = int(r[2]) if r[2].isdigit() else r[2]; drows.append(r)
sheet(wb.create_sheet("Details"), ["Repository","Deployment File","Line","Type","Runtime","Old Version","New Version","Status","Note"], drows, 7)
wb.save(out)
PY
  )
}

make_zip() {   # <zip> <dir>
  local z="$1" d="$2"
  if command -v zip >/dev/null 2>&1; then (cd "$d" && zip -qr "$z" .) && return 0; fi
  for c in python3 python py; do
    if command -v "$c" >/dev/null 2>&1; then (cd "$d" && "$c" -c "import shutil,sys; shutil.make_archive(sys.argv[1][:-4],'zip','.')" "$z") && return 0; fi
  done
  if command -v powershell.exe >/dev/null 2>&1; then
    powershell.exe -NoProfile -Command "Compress-Archive -Path '$(cygpath -w "$d")\\*' -DestinationPath '$(cygpath -w "$z")' -Force" && return 0
  fi
  return 1
}

# ==================================== main ===================================
main() {
  RUN_T0=$SECONDS
  (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 3) )) || die "bash 4.3+ required (found $BASH_VERSION)"
  local t; for t in git curl jq awk sort base64; do command -v "$t" >/dev/null 2>&1 || die "missing tool: $t"; done
  printf '1.10\n1.9\n' | sort -V >/dev/null 2>&1 || die "GNU sort with -V required"
  if [[ -z "$REPO_LIST" ]]; then
    if   [[ -f "$ROOT_DIR/config/repositories.xlsx" ]]; then REPO_LIST="$ROOT_DIR/config/repositories.xlsx"
    elif [[ -f "$ROOT_DIR/config/repositories.csv"  ]]; then REPO_LIST="$ROOT_DIR/config/repositories.csv"
    else die "no repository list: create config/repositories.xlsx or config/repositories.csv (or pass a file)"; fi
  fi
  [[ -f "$REPO_LIST" ]] || die "repository list not found: $REPO_LIST"
  [[ -z "$GITHUB_TOKEN" && "$DRY_RUN" != "true" ]] && warn "GITHUB_TOKEN not set - only repos with a Token_Name variable can be pushed"
  [[ "$MAX_PARALLEL" =~ ^[1-9][0-9]*$ ]] || die "MAX_PARALLEL must be a positive integer"

  rm -rf "$REPORT_DIR"
  mkdir -p "$REPORT_DIR/repo-reports" "$REPORT_DIR/data" "$REPOS_DIR" "$WORK_DIR" "$EOL_CACHE_DIR"
  REPORT_DIR="$(cd "$REPORT_DIR" && pwd)"; TXT_DIR="$REPORT_DIR/repo-reports"; DATA_DIR="$REPORT_DIR/data"
  WORK_DIR="$(cd "$WORK_DIR" && pwd)"; EOL_CACHE_DIR="$(cd "$EOL_CACHE_DIR" && pwd)"; REPOS_DIR="$(cd "$REPOS_DIR" && pwd)"

  # ---- repository list (.xlsx / .csv) -> normalized list (python: quotes, header names, e-mail clean-up) ----
  local NORM="$DATA_DIR/repositories.normalized"      # fields separated by \x1f (unit separator)
  local py=""; for c in python3 python py; do command -v "$c" >/dev/null 2>&1 && { py="$c"; break; }; done
  [[ -n "$py" ]] || die "python3 is required to read $REPO_LIST"
  if [[ "${REPO_LIST,,}" == *.xls[xm] ]] && ! "$py" -c 'import openpyxl' >/dev/null 2>&1; then
    die "reading $REPO_LIST needs openpyxl (pip install openpyxl) - or use config/repositories.csv"
  fi
  ( cd "$(dirname "$REPO_LIST")" && "$py" - "$(basename "$REPO_LIST")" "${REPO_SHEET:-}" "$GITHUB_HOST" "${REPOSITORIES:-}" ) > "$NORM" <<'PY' || die "could not read $REPO_LIST"
import sys, csv, re, io
src, sheet, host, only = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
def rows():
    if src.lower().endswith((".xlsx", ".xlsm")):
        import openpyxl
        wb = openpyxl.load_workbook(src, read_only=True, data_only=True)
        ws = wb[sheet] if sheet else wb.worksheets[0]
        for r in ws.iter_rows(values_only=True):
            yield ["" if v is None else str(v).strip() for v in r]
    else:
        with open(src, newline="", encoding="utf-8-sig") as f:
            for r in csv.reader(f):
                yield [c.strip() for c in r]
ALIASES = {
  "link":  ["repo_link", "repo_url", "link", "url", "clone_url", "repository_url", "git_url"],
  "repo":  ["repo", "repository", "github_repo", "repo_slug"],
  "name":  ["repo_name", "name", "repository_name"],
  "base":  ["base_branch", "branch", "base", "target_branch"],
  "poc":   ["poc", "poc_name", "owner", "owner_name"],
  "to":    ["email", "emails", "poc_email", "to", "to_email", "owner_email"],
  "cc":    ["cc_email", "cc", "cc_emails", "developers", "dev_email", "developer_email"],
  "gh":    ["poc_github", "github", "github_user", "github_username", "reviewer", "reviewers"],
  "paths": ["deploy_paths", "paths", "deploy_files", "files"],
  "token": ["token_name", "token", "token_var"],
  "en":    ["enabled", "active", "run", "include"],
}
EMAIL = re.compile(r"^[A-Za-z0-9._%+'-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$")
def split_list(v): return [x for x in re.split(r"[,;\s]+", v or "") if x]
def emails(v, seen, who):
    out = []
    for a in split_list(v):
        k = a.lower()
        if not EMAIL.match(a):
            print(f"WARN {who}: invalid e-mail dropped: {a}", file=sys.stderr); continue
        if k in seen: continue
        seen.add(k); out.append(a)
    return out
it = rows(); col = {}; header = None
for r in it:
    if not any(r) or r[0].startswith("#"): continue
    header = r; break
if header is None: sys.exit(0)
norm = [re.sub(r"[^a-z0-9]+", "_", h.lower()).strip("_") for h in header]
for key, al in ALIASES.items():
    for i, h in enumerate(norm):
        if h in al and key not in col: col[key] = i
data = list(it)
if "link" not in col and "repo" not in col and "name" not in col:     # no header -> positional (old format)
    data = [header] + data
    col = {"repo": 0, "base": 1, "poc": 2, "to": 3, "gh": 4, "paths": 5, "en": 6}
wanted = {x.lower() for x in split_list(only)}
seen_dirs = {}; out = []
for r in data:
    if not any(r) or r[0].startswith("#"): continue
    g = lambda k: (r[col[k]] if k in col and col[k] < len(r) else "").strip()
    link, repo, name = g("link"), g("repo"), g("name")
    ref = link or repo
    if not ref and name and "/" in name: ref = name
    if not ref:
        print(f"WARN row without Repo_Link/repo skipped: {r}", file=sys.stderr); continue
    m = re.match(r"^(?:https?://[^/]+/|git@[^:]+:|ssh://git@[^/]+/)?([^/\s]+)/([^/\s]+?)(?:\.git)?/?$", ref)
    if m: slug = f"{m.group(1)}/{m.group(2)}"
    else: slug = ref.rstrip("/").split("/")[-2] + "/" + re.sub(r"\.git$", "", ref.rstrip("/").split("/")[-1]) if ref.count("/") >= 1 else ref
    clone = link if re.match(r"^(https?://|file://|/|\.)", link or "") else ""
    dirname = re.sub(r"[^A-Za-z0-9._-]+", "-", name or slug.split("/")[-1])
    if g("en").lower() in ("n", "no", "false", "0", "disabled", "skip"):
        print(f"INFO skip (disabled) {slug}", file=sys.stderr); continue
    if wanted and dirname.lower() not in wanted and slug.lower() not in wanted and slug.split("/")[-1].lower() not in wanted: continue
    seen = set()
    to = emails(g("to"), seen, slug)
    cc = emails(g("cc"), seen, slug)              # an address already in To is dropped from CC
    gh = ",".join(dict.fromkeys(x.lstrip("@") for x in split_list(g("gh"))))
    tok = g("token")
    if tok and not re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", tok):
        print(f"WARN {slug}: Token_Name '{tok}' is not a valid variable name - ignored", file=sys.stderr); tok = ""
    out.append([slug, clone, dirname, g("base"), g("poc"), ",".join(to), ",".join(cc), gh, g("paths").replace(",", ";"), tok])
    seen_dirs[dirname] = seen_dirs.get(dirname, 0) + 1
for o in out:
    if seen_dirs[o[2]] > 1: o[2] = o[0].replace("/", "__")
    print("\x1f".join(o))
PY
  local -a R_REPO=() R_URL=() R_DIR=() R_BASE=() R_PN=() R_TO=() R_CC=() R_GH=() R_PATHS=() R_TOK=()
  local f_slug f_url f_dir f_base f_pn f_to f_cc f_gh f_paths f_tok
  while IFS=$'\x1f' read -r f_slug f_url f_dir f_base f_pn f_to f_cc f_gh f_paths f_tok || [[ -n "$f_slug" ]]; do
    [[ -z "$f_slug" ]] && continue
    R_REPO+=("$f_slug"); R_URL+=("$f_url"); R_DIR+=("$f_dir"); R_BASE+=("$f_base"); R_PN+=("$f_pn")
    R_TO+=("$f_to"); R_CC+=("$f_cc"); R_GH+=("$f_gh"); R_PATHS+=("$f_paths"); R_TOK+=("$f_tok")
  done < "$NORM"
  local -a R_PE=("${R_TO[@]}")
  local total=${#R_REPO[@]}
  (( total > 0 )) || die "no repositories in $REPO_LIST"
  log "Repository list : $REPO_LIST ($total enabled)"
  log "Clone folder    : $REPOS_DIR/<reponame>"
  log "Reports folder  : $REPORT_DIR"
  log "Processing $total repositories ($MAX_PARALLEL in parallel) ..."
  echo

  # ---- run workers in parallel ----
  exec 3>&1
  local i running=0
  for (( i=0; i<total; i++ )); do
    ( process_repo "$((i+1))" "$total" "${R_REPO[$i]}" "${R_BASE[$i]}" "${R_PN[$i]}" "${R_PE[$i]}" "${R_GH[$i]}" "${R_PATHS[$i]}" "${R_DIR[$i]}" "${R_URL[$i]}" "${R_TOK[$i]}" ) \
        > "$WORK_DIR/${R_REPO[$i]//\//__}.log" 2>&1 &
    running=$((running+1))
    if (( running >= MAX_PARALLEL )); then wait -n; running=$((running-1)); fi
  done
  wait
  echo

  # ---- aggregate (CSV order) ----
  local all_det="$DATA_DIR/all-details.tsv" all_sum="$DATA_DIR/all-repos.tsv" safe
  : > "$all_det"; : > "$all_sum"
  for (( i=0; i<total; i++ )); do
    safe="${R_REPO[$i]//\//__}"
    if [[ ! -s "$DATA_DIR/$safe.repo.tsv" ]]; then   # worker crashed
      printf '%s\t%s\t%s\t-\t%s\t0\t0\t0\t0\t0\t0\tSCRIPT_FAILED\t-\tsee %s.log\t0s\n' "${R_REPO[$i]}" "${R_PN[$i]}" "${R_PE[$i]}" "$BRANCH" "$safe" > "$DATA_DIR/$safe.repo.tsv"
      write_repo_txt "${R_REPO[$i]}" "${R_PN[$i]}" "${R_PE[$i]}" "-" 0 0 0 0 0 0 "SCRIPT_FAILED" "-" "see log" 0 /dev/null > "$TXT_DIR/${R_DIR[$i]}.txt"
    fi
    cat "$DATA_DIR/$safe.repo.tsv" >> "$all_sum"
    [[ -s "$DATA_DIR/$safe.details.tsv" ]] && awk -v r="${R_REPO[$i]}" -F'\t' -v OFS='\t' '{print r,$0}' "$DATA_DIR/$safe.details.tsv" >> "$all_det"
    cat "$TXT_DIR/${R_DIR[$i]}.txt"
  done
  # ---- per-repo deployment-file summary (Excel "Summary Report", e-mail body) ----
  local rfs="$DATA_DIR/repo-file-summary.tsv"; : > "$rfs"
  for (( i=0; i<total; i++ )); do
    safe="${R_REPO[$i]//\//__}"
    local rres rpr fc2 pr_id
    rres=$(cut -f12 "$DATA_DIR/$safe.repo.tsv"); rpr=$(cut -f13 "$DATA_DIR/$safe.repo.tsv")
    fc2=$(file_counts "$DATA_DIR/$safe.details.tsv" "$rres")
    pr_id="-"; [[ "$rpr" =~ /pull/([0-9]+)$ ]] && pr_id="#${BASH_REMATCH[1]}"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${R_REPO[$i]}" "${R_DIR[$i]}" "${R_PN[$i]}" "${R_TO[$i]}" "${R_CC[$i]}" \
      $fc2 "$pr_id" "$rpr" "$rres" >> "$rfs"
  done
  cp "$NORM" "$DATA_DIR/repositories.normalized" 2>/dev/null || true

  # details for summary math need the per-repo column layout (file..note) -> strip repo col
  local det_noprefix="$DATA_DIR/.det.tmp"; cut -f2- "$all_det" > "$det_noprefix"

  local summary_txt="$REPORT_DIR/runtime-${MODE_SLUG}-total-summary-${RUN_TS}.txt"
  write_total_summary "$det_noprefix" "$all_sum" "$rfs" | tee "$summary_txt"
  cp "$summary_txt" "$TXT_DIR/00-TOTAL-SUMMARY.txt"
  rm -f "$det_noprefix"

  # ---- CSV + Excel + ZIP ----
  { echo -e "repository\tdeployment_file\tline\ttype\truntime\told_version\tnew_version\tstatus\tnote"; cat "$all_det"; } \
      | sed 's/"/""/g; s/\t/","/g; s/^/"/; s/$/"/' > "$REPORT_DIR/runtime-${MODE_SLUG}-details-${RUN_TS}.csv"
  { echo -e "repository\tpoc\tpoc_email\tbase\tbranch\tfiles_scanned\tfound\tupdated\tup_to_date\tskipped\treview\tresult\tpr\tmessage\tduration"; cat "$all_sum"; } \
      | sed 's/"/""/g; s/\t/","/g; s/^/"/; s/$/"/' > "$REPORT_DIR/runtime-${MODE_SLUG}-repos-${RUN_TS}.csv"

  { echo '"Repository name","Total Deployment files Discovered","Total Deployment files Updated","Total Deployment files Skipped","Total Deployment files Failed","PR ID","POC Email","Result","PR URL"'
    awk -F'\t' -v OFS=',' '{d+=$6;u+=$7;k+=$8;x+=$9; gsub(/"/,"\"\"");
          printf "\"%s\",%s,%s,%s,%s,\"%s\",\"%s\",\"%s\",\"%s\"\n",$1,$6,$7,$8,$9,$10,$4,$12,($11=="-"?"":$11)}
          END{printf "\"TOTAL\",%d,%d,%d,%d,,,,\n",d,u,k,x}' "$rfs"
  } > "$REPORT_DIR/runtime-${MODE_SLUG}-summary-report-${RUN_TS}.csv"
  log "Summary CSV  : $REPORT_DIR/runtime-${MODE_SLUG}-summary-report-${RUN_TS}.csv"

  local xlsx="$REPORT_DIR/runtime-${MODE_SLUG}-report-${RUN_TS}.xlsx"
  if write_excel "$xlsx" "$all_det" "$all_sum" "$summary_txt" "$rfs"; then log "Excel report : $xlsx"
  else warn "python+openpyxl not found - Excel skipped, CSV reports written instead (pip install openpyxl)"; fi
  local zipf="$REPORT_DIR/runtime-${MODE_SLUG}-txt-reports-${RUN_TS}.zip"
  if make_zip "$zipf" "$TXT_DIR"; then log "TXT reports  : $zipf"; else warn "could not create zip (no zip/python/powershell)"; fi
  # ---- for Jenkins: key numbers + POC mail list ----
  {
    echo "MODE=$MODE_LABEL"
    echo "REPOS=$(wc -l < "$all_sum" | tr -d ' ')"
    echo "PR_CREATED=$(awk -F'\t' '$12=="PR_CREATED"' "$all_sum" | wc -l | tr -d ' ')"
    echo "PR_UPDATED=$(awk -F'\t' '$12=="PR_UPDATED"' "$all_sum" | wc -l | tr -d ' ')"
    echo "DRY_RUN_CHANGES=$(awk -F'\t' '$12=="DRY_RUN"' "$all_sum" | wc -l | tr -d ' ')"
    echo "UP_TO_DATE=$(awk -F'\t' '$12=="NO_CHANGES"' "$all_sum" | wc -l | tr -d ' ')"
    echo "FAILED=$(awk -F'\t' '$12 ~ /FAILED/' "$all_sum" | wc -l | tr -d ' ')"
    echo "REFS_UPDATED=$(awk -F'\t' '$8=="UPDATED"' "$all_det" | wc -l | tr -d ' ')"
    echo "REFS_REVIEW=$(awk -F'\t' '$8!="UPDATED" && $8!="UP_TO_DATE" && $8!="SKIPPED"' "$all_det" | wc -l | tr -d ' ')"
    awk -F'\t' '{d+=$6;u+=$7;k+=$8;x+=$9} END{printf "FILES_DISCOVERED=%d\nFILES_UPDATED=%d\nFILES_SKIPPED=%d\nFILES_FAILED=%d\n",d,u,k,x}' "$rfs"
    echo "NO_RUNTIME=$(awk -F'\t' '$12=="NO_RUNTIME_FOUND"' "$all_sum" | wc -l | tr -d ' ')"
    echo "DRY_RUN=$DRY_RUN"
    echo "RUN_TS=$RUN_TS"
  } > "$REPORT_DIR/summary.properties"
  log "All reports  : $REPORT_DIR"

  # exit 2 when any repo failed (Jenkins -> UNSTABLE)
  if awk -F'\t' '$12 ~ /FAILED/{f=1} END{exit !f}' "$all_sum"; then exit 2; fi
  exit 0
}

main "$@"
