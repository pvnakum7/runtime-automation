# Jenkins setup: runtime version update (minor+patch and major)

## 1. Repository layout (commit this to your automation repo)

```
runtime-update-automation/
├── config/
│   ├── repositories.xlsx        ← repo list + POC (used if present)
│   └── repositories.csv         ← used when there is no .xlsx
├── runtime-minor-patch/
│   ├── minor-runtime-update.sh
│   └── Jenkinsfile              ← Jenkins job 1
├── runtime-major/
│   ├── major-runtime-update.sh
│   └── Jenkinsfile              ← Jenkins job 2
├── acs-email-sender.py          ← e-mail via Azure Communication Services (shared by both jobs, Python stdlib only)
├── docs/JENKINS-SETUP.md
└── .gitignore                   ← ignores repos/, reports/, .work-*, .gcloud
```

Created by every run, inside the Jenkins workspace:

```
repos/<Repo_Name>/                                  ← each repo is cloned here
reports/minor-patch/  or  reports/major/
├── repo-reports/<Repo_Name>.txt                    ← one report per repo (+ <Repo_Name>.diff on dry run)
├── repo-reports/00-TOTAL-SUMMARY.txt
├── runtime-<mode>-report-<timestamp>.xlsx          ← e-mail attachment 1
├── runtime-<mode>-txt-reports-<timestamp>.zip      ← e-mail attachment 2 (all repo TXT reports)
├── runtime-<mode>-total-summary-<timestamp>.txt
├── runtime-<mode>-details-*.csv / -repos-*.csv
├── summary.properties                              ← totals used by the e-mail
└── data/repo-file-summary.tsv, repositories.normalized   ← input for acs-email-sender.py
```

## 2. Repository list columns (same format as the Dockerfile automation)

| Column | Required | Example | Meaning |
|---|---|---|---|
| `Repo_Name` | yes | `orders-api` | unique name, used for `repos/<Repo_Name>` and `repo-reports/<Repo_Name>.txt` |
| `Repo_Link` | yes | `https://github.com/my-org/orders-api.git` | clone URL; `org/name` for the GitHub API is taken from it |
| `POC` | no | `Ravi Shah` | contact name (PR body, mail greeting) |
| `Email` | no | `ravi@company.com; lead@company.com` | **To** addresses (comma, semicolon or space separated) |
| `CC_Email` | no | `"dev1@company.com, dev2@company.com"` | **CC** addresses (same format) |
| `Token_Name` | no | `GIT_TOKEN2` | NAME of the env variable holding the GitHub token for this repo. Empty = `GITHUB_TOKEN` |
| `Base_Branch` | no | `main` | PR target branch; empty = repo default branch |
| `POC_GitHub` | no | `ravi-shah,neha-rao` | GitHub users requested as PR reviewers |
| `Deploy_Paths` | no | `deploy/*.sh;cloudrun.yml` | files to scan, separated by `;` (empty = whole repo) |
| `Enabled` | no | `Y` / `N` | `N` skips the repo |

**E-mail clean-up:**
- Addresses are split on `,` `;` and spaces.
- Invalid addresses are dropped, with a warning in the console.
- Duplicates are removed (case-insensitive).
- An address that appears in `Email` is removed from `CC_Email`.
- In the summary mail with `MAIL_POCS=true`, the same rule applies across all repos: each address appears once, and To wins over CC.

Quote a CSV cell that contains commas: `"a@x.com, b@x.com"`. Header names are case-insensitive. The older `repo,base_branch,poc_name,poc_email,…` headers still work. Lines starting with `#` are ignored. `REPOSITORIES=orders-api,web-portal` limits a run to those rows.

## Deployment-file counts (Excel "Summary Report" sheet, e-mail body)

Counted per **file** that holds at least one runtime reference:

| Column | A file counts here when |
|---|---|
| Total Deployment files Discovered | it has ≥ 1 runtime reference |
| Total Deployment files Updated | ≥ 1 reference in it was changed **and** delivered (PR created / updated, or dry run) |
| Total Deployment files Skipped | everything in it is already up to date, or skipped by policy |
| Total Deployment files Failed | it needs manual review / the new tag is missing and nothing in it was changed, **or** it was changed but the push / PR failed |
| PR ID | `#123`, linked to the PR (`-` on dry run or without changes) |
| POC Email | the repo's `Email` addresses |

The Excel file has four sheets: **Summary Report** (the columns above plus Result, PR URL and a TOTAL row), *Overall Summary*, *Repo Summary* and *Details* (one row per runtime reference).

## 3. Jenkins plugins

| Plugin | Why |
|---|---|
| Pipeline (workflow-aggregator) | declarative pipeline |
| Git | `checkout scm` |
| Credentials Binding | `withCredentials` for the GitHub token / GCP key |
| Timestamper | `timestamps()` |

## 4. Credentials (Manage Jenkins → Credentials → System → Global)

| Credential ID (default) | Kind | Exposed as | Required |
|---|---|---|---|
| `github-pr-bot-token` | Secret text | `GITHUB_TOKEN` | yes (default token for every repo) |
| `github-token-org2` … | Secret text | `GIT_TOKEN2` … (the name in `Token_Name`) | only if some repos use another token |
| `acs-email-endpoint` | Secret text | `ACS_ENDPOINT` | yes (to send mail) |
| `acs-email-access-key` | Secret text | `ACS_ACCESS_KEY` | yes (to send mail) |
| `acs-email-sender` | Secret text | `ACS_SENDER` | yes (to send mail) |
| `gcp-runtime-reader` | Secret file | `GCP_SA_KEY` | optional |

The mapping of credential ID to variable lives at the top of each Jenkinsfile:

```groovy
def GIT_TOKEN_CREDENTIALS = [
  GITHUB_TOKEN: 'github-pr-bot-token',
  GIT_TOKEN2:   'github-token-org2',      // add one line per Token_Name used in the repo list
]
def ACS_CREDENTIALS = [
  ACS_ENDPOINT:   'acs-email-endpoint',
  ACS_ACCESS_KEY: 'acs-email-access-key',
  ACS_SENDER:     'acs-email-sender',
]
```

Jenkins masks all of these in the console. The scripts never print a token or key, and tokens go to git as an HTTP header, not in the clone URL.

**GitHub token permissions**

*Fine-grained token* (recommended), with the resource owner set to your org and access to the target repositories:

| Permission | Access |
|---|---|
| Contents | Read and write (clone + push branch) |
| Pull requests | Read and write (create / update PR, reviewers) |
| Issues | Read and write (PR labels) |
| Workflows | Read and write (**needed when a PR changes `.github/workflows/*.yml`**) |
| Metadata | Read (automatic) |

*Classic PAT:* scopes `repo` + `workflow`. If your org uses SAML SSO, authorise the token for the org (**Configure SSO**). For GitHub Enterprise, set `GITHUB_HOST=github.company.com`.

**Azure Communication Services values** (Azure portal)

| Value | Where |
|---|---|
| `ACS_ENDPOINT` | Communication Services resource → *Keys* → **Endpoint**, e.g. `https://acs-devops.india.communication.azure.com` |
| `ACS_ACCESS_KEY` | same blade → **Primary key** (or secondary, so you can rotate without downtime) |
| `ACS_SENDER` | Email Communication Services → *Domains* → your connected domain → *MailFrom addresses*, e.g. `DoNotReply@devops.company.com` |

The email domain must be **verified and connected** to the Communication Services resource. Otherwise the send is rejected.

**GCP service account (optional)**
- No IAM role is needed to list runtimes. The project in `GCP_PROJECT` must have the **Cloud Functions API** enabled.
- Without it, the runtime list falls back to endoflife data.

## 5. E-mail (Azure Communication Services)

`acs-email-sender.py` runs in `post { always }`, after every repo has been processed and the reports are archived. It calls the ACS REST API directly: `POST {ACS_ENDPOINT}/emails:send?api-version=2023-03-31`, signed with HMAC-SHA256. It then polls the `Operation-Location` URL until the status is `Succeeded` or `Failed`. Retries on 429/5xx follow the `retry-after` header.

| `EMAIL_MODE` | To | CC | Body | Attachments |
|---|---|---|---|---|
| `summary` (default) | `TEAM_EMAIL` (+ all repo `Email` with `MAIL_POCS=true`) | `TEAM_CC` (+ all repo `CC_Email` with `MAIL_POCS=true`) | totals (repos, PRs, files discovered / updated / skipped / failed, repos failed) + one row per repo (name, counts, PR ID link, POC Email, result) + TOTAL SUMMARY text | Excel report + ZIP of all repo TXT reports |
| `per-repo` | repo `Email` | repo `CC_Email` | that repo's report | `<Repo_Name>.txt` (+ `.diff`) |
| `both` | both of the above | | | |

**Limits handled:**
- **Recipients:** ACS allows max **50 recipients** per message. Larger lists are split into several mails, with To kept in each.
- **Size:** max **10 MB** per request, including base64 attachments. If the attachments don't fit, the biggest ones are left out and the body says to download them from the build artifacts.

`EMAIL_TEST_MODE=true` prints recipients, subject and attachments and sends nothing; no ACS credentials are needed for that. A mail failure marks the build **UNSTABLE** and never FAILED; the reports stay in the artifacts.

Local test:
```bash
EMAIL_TEST_MODE=true TEAM_EMAIL=devops@company.com python3 acs-email-sender.py --report-dir reports/minor-patch --mode both --include-pocs
ACS_ENDPOINT=https://... ACS_ACCESS_KEY=... ACS_SENDER=DoNotReply@... TEAM_EMAIL=devops@company.com \
  python3 acs-email-sender.py --report-dir reports/minor-patch
```

## 6. Create the two jobs

New Item → **Pipeline** → name `runtime-update-minor-patch`:
- *Pipeline script from SCM* → Git → your automation repo → branch `main`
- *Script Path*: `runtime-minor-patch/Jenkinsfile`
- Credentials: a Git credential that can read the automation repo

Repeat for `runtime-update-major` with *Script Path* `runtime-major/Jenkinsfile`.

**First build:** Jenkins only reads the `parameters {}` block on the first run, so the first build runs with the defaults (`DRY_RUN=true`, so nothing is pushed). From the second build on, use **Build with Parameters**.

## 7. Pipeline parameters

| Parameter | Default | Purpose |
|---|---|---|
| `AGENT_LABEL` | `linux` | agent with git, curl, jq, python3 (+openpyxl), optional gcloud |
| `REPO_LIST` | *(empty)* | empty = `config/repositories.xlsx`, then `.csv`; or a path like `config/team-a.csv` |
| `REPO_SHEET` | *(empty)* | Excel sheet name |
| `MAX_PARALLEL` | `8` | repos processed at the same time |
| `DRY_RUN` | `true` | **start with true**: changes + reports, no push / PR |
| `CLEAN_REPOS` | `false` | delete `repos/<reponame>` after processing |
| `GITHUB_HOST` | `github.com` | or GHE host |
| `PR_LABELS` | `dependencies,runtime-update` | PR labels (labels must exist, otherwise GitHub creates them) |
| `GIT_USER_NAME` / `GIT_USER_EMAIL` | bot | commit author |
| `MINOR_POLICY` *(minor job)* | `latest-minor` | or `patch-only` |
| `ALLOW_PREVIEW_RUNTIMES` *(major job)* | `false` | allow Cloud Run Preview runtimes, e.g. nodejs26 |
| `VERIFY_IMAGE_TAGS` | `true` | check new Docker Hub tags exist |
| `INCLUDE_CI_FILES` | `false` | also scan CI files for image/version keys |
| `ENSURE_AUTOMATIC_UPDATES` | `true` | add `--automatic-updates` |
| `ADD_MISSING_BASE_IMAGE` | `true` | add `--base-image` to source deploys without one |
| `PIN_RUNTIME_PATCH` | `false` | optional `GOOGLE_RUNTIME_VERSION` pin |
| `GCP_DEFAULT_REGION` | `asia-south1` | region when a command has none |
| `GCP_PROJECT` | *(empty)* | project used to read the runtime list |
| `GCP_CREDENTIAL_ID` | *(empty)* | Secret-file credential id, e.g. `gcp-runtime-reader` |
| `REPOSITORIES` | *(empty)* | only these `Repo_Name`s (comma separated) |
| `SEND_EMAIL` | `true` | send the ACS mail at the end |
| `EMAIL_TEST_MODE` | `false` | print the mail(s) only |
| `EMAIL_MODE` | `summary` | `summary`, `per-repo` or `both` |
| `TEAM_EMAIL` / `TEAM_CC` | `devops-team@company.com` / – | summary mail recipients |
| `MAIL_POCS` | `false` | add every repo's Email (To) and CC_Email (CC) to the summary mail |

Every parameter is also exported as an environment variable, which is how the script reads it.

**Optional agent-level variables** (Manage Jenkins → System → Global properties, or the agent's environment):

| Variable | When |
|---|---|
| `HTTPS_PROXY` / `HTTP_PROXY` / `NO_PROXY` | corporate proxy (needed for github.com, endoflife.date, hub.docker.com, dotnetcli.blob.core.windows.net) |
| `CLONE_URL_TEMPLATE` | non-standard clone URL, e.g. `https://git.company.com/{repo}.git` |
| `IMAGE_PREFIX_STRIP` | Docker Hub mirror prefix, e.g. `myacr.azurecr.io/mirror/` |

Outbound hosts to allow: `github.com` / `api.github.com` (or GHE), `endoflife.date`, `hub.docker.com`, `dotnetcli.blob.core.windows.net`, **`<your-acs>.communication.azure.com`**, and `*.googleapis.com` / `*-docker.pkg.dev` (only with gcloud).

## 8. Exit codes → build result

| Script exit | Build |
|---|---|
| 0 | SUCCESS |
| 2 | UNSTABLE: some repos failed (clone / push / PR / token missing). See *FAILED REPOSITORIES* in the summary |
| mailer ≠ 0 | UNSTABLE: e-mail not sent (bad key, unverified sender, network). Reports are still archived |
| other | FAILURE: e.g. no repository list, missing tool, no release data |

## 9. Run locally (Linux / Git Bash)

```bash
cd runtime-update-automation
export GITHUB_TOKEN=ghp_xxx
DRY_RUN=true ./runtime-minor-patch/minor-runtime-update.sh            # uses config/repositories.*
DRY_RUN=true ./runtime-major/major-runtime-update.sh config/team-a.csv
EMAIL_TEST_MODE=true TEAM_EMAIL=me@company.com python3 acs-email-sender.py --report-dir reports/minor-patch
```

## 10. Troubleshooting

| Symptom | Fix |
|---|---|
| `token variable GIT_TOKEN2 is not set` | add `GIT_TOKEN2: '<credential id>'` to `GIT_TOKEN_CREDENTIALS` in the Jenkinsfile |
| `CLONE_FAILED ... Authentication failed / not found` | the token has no access to that repo (or SSO not authorised) |
| `PUSH_FAILED ... refusing to allow ... workflow` | token lacks the **Workflows** permission / `workflow` scope |
| mail `HTTP 401` | wrong `ACS_ACCESS_KEY` or `ACS_ENDPOINT` |
| mail `HTTP 400 ... sender` | `ACS_SENDER` is not a MailFrom address of a domain connected to the resource |
| mail `operation ... Failed` | check the ACS resource *Logs* / Email Insights for the operation id |
| `invalid e-mail dropped` in console | fix the address in the repo list |
