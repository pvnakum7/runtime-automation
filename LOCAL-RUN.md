# Local run (Linux / macOS / Windows Git Bash)

Run the runtime update jobs from your own machine, without Jenkins.

## 1. Prerequisites

| Tool | Required | Note |
|---|---|---|
| bash 4.3+ | yes | Git Bash on Windows is fine. On macOS use `brew install bash` |
| git, curl, jq, awk, sed, sort | yes | Git Bash: `jq` must be downloaded separately (`jq.exe` on PATH) |
| python 3.8+ | yes | standard library only: repo list + ACS e-mail |
| openpyxl | optional | `pip install openpyxl` - `.xlsx` repo list + Excel report. Without it you get CSV reports |
| gcloud | optional | reads the Cloud Run runtime list (GA / Preview). Without it, endoflife data is used |
| zip | optional | falls back to python / PowerShell |

## 2. Setup

```bash
unzip runtime-update-automation.zip && cd runtime-update-automation
chmod +x run-local.sh runtime-*/*.sh
cp .env.example .env                 # .env is git-ignored
```

Edit `config/repositories.csv` (or `config/repositories.xlsx`):

```csv
Repo_Name,Repo_Link,POC,Email,CC_Email,Token_Name,Base_Branch,POC_GitHub,Deploy_Paths,Enabled
orders-api,https://github.com/my-org/orders-api.git,Ravi Shah,ravi@company.com,"dev1@company.com, dev2@company.com",,main,ravi-shah,,Y
```

## 3. `.env`: what you must fill in

| Variable | Example | Needed for |
|---|---|---|
| `GITHUB_TOKEN` | `ghp_…` | cloning private repos and creating PRs |
| `GIT_TOKEN2` … | `ghp_…` | only repos whose `Token_Name` column names it |
| `ACS_ENDPOINT` | `https://acs-x.india.communication.azure.com` | sending mail |
| `ACS_ACCESS_KEY` | primary key from the ACS *Keys* blade | sending mail |
| `ACS_SENDER` | `DoNotReply@devops.company.com` | sending mail (verified domain) |
| `TEAM_EMAIL` | `devops-team@company.com` | summary mail recipients |

Safety switches (the defaults are safe):

| Variable | Default | Meaning |
|---|---|---|
| `DRY_RUN` | `true` | change files and write reports only. **No push, no PR** |
| `EMAIL_TEST_MODE` | `true` | print the mail (To / CC / subject / attachments). **Nothing is sent** |
| `SEND_EMAIL` | `true` | `false` = no mail step at all |

Everything else in `.env.example` is optional and commented: `MAX_PARALLEL`, `EMAIL_MODE`, `MAIL_POCS`, `REPOSITORIES`, `GCP_DEFAULT_REGION`, `ALLOW_PREVIEW_RUNTIMES`, proxy settings and so on.
A variable exported in the shell **overrides** `.env`.

## 4. Run

```bash
./run-local.sh check          # check tools + settings, run nothing
./run-local.sh minor          # minor+patch job  -> e-mail
./run-local.sh major          # major job        -> e-mail
./run-local.sh both           # minor, then major (two PRs per repo), e-mail after each
./run-local.sh email minor    # only re-send the e-mail of the last minor run
```

Recommended order:

```bash
./run-local.sh both                                              # 1. dry run, mail printed only
EMAIL_TEST_MODE=false ./run-local.sh minor                       # 2. real mail, still no PR
DRY_RUN=false EMAIL_TEST_MODE=false REPOSITORIES=orders-api ./run-local.sh minor   # 3. one repo for real
DRY_RUN=false EMAIL_TEST_MODE=false ./run-local.sh both          # 4. all repos
```

## 5. Output

```
repos/<Repo_Name>/                                   clones
reports/minor-patch/   or   reports/major/
├── repo-reports/<Repo_Name>.txt                     per-repo report (+ .diff on dry run)
├── repo-reports/00-TOTAL-SUMMARY.txt
├── runtime-<mode>-summary-report-<ts>.csv           Repository, Discovered, Updated, Skipped, Failed, PR ID, POC Email
├── runtime-<mode>-report-<ts>.xlsx                  same + details (only with openpyxl)
├── runtime-<mode>-repos-<ts>.csv / -details-<ts>.csv
└── runtime-<mode>-txt-reports-<ts>.zip              all TXT reports
```

The mail carries the all-repo summary in the body, with `.xlsx` + `.zip` attached, or `summary-report.csv` + `.zip` when openpyxl is not installed.

## 6. Run a script directly (without run-local.sh)

```bash
export GITHUB_TOKEN=ghp_xxx DRY_RUN=true
./runtime-minor-patch/minor-runtime-update.sh                     # uses config/repositories.*
./runtime-major/major-runtime-update.sh config/team-a.csv         # explicit list
EMAIL_TEST_MODE=true TEAM_EMAIL=me@company.com python3 acs-email-sender.py --report-dir reports/minor-patch
```

## 7. Exit codes

| Code | Meaning |
|---|---|
| 0 | done |
| 2 | some repositories failed: see *FAILED REPOSITORIES* in the TOTAL SUMMARY |
| 3 | jobs done, e-mail could not be sent |

## 8. Common problems

| Message | Fix |
|---|---|
| `ACS_… missing (or still a placeholder)` | fill it in `.env`, or set `EMAIL_TEST_MODE=true` |
| `reading … .xlsx needs openpyxl` | `pip install openpyxl`, or use `config/repositories.csv` |
| `token variable GIT_TOKEN2 is not set` | add `GIT_TOKEN2=…` to `.env` |
| `CLONE_FAILED … Authentication failed` | the token has no access to the repo (or SSO not authorised) |
| `PUSH_FAILED … workflow` | the token needs the **Workflows** permission / `workflow` scope |
| mail `HTTP 401` | wrong `ACS_ACCESS_KEY` / `ACS_ENDPOINT` |
| mail `HTTP 400 … sender` | `ACS_SENDER` is not a MailFrom address of a domain connected to the ACS resource |
| behind a proxy | set `HTTPS_PROXY` in `.env` |
