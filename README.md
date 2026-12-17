# Runtime Version Update Automation

Jenkins jobs that update the runtime versions in deployment files across many GitHub repos. Each job raises **one PR per repo** and e-mails a summary through **Azure Communication Services**.

| Job | Jenkinsfile | Policy | PR branch |
|---|---|---|---|
| Minor + patch | `runtime-minor-patch/Jenkinsfile` | latest minor/patch on the current line | `runtime-update/minor-patch` |
| Major (LTS) | `runtime-major/Jenkinsfile` | latest supported LTS line | `runtime-update/major` |

## What gets updated
- **GCP Cloud Run** – `gcloud run deploy --base-image nodejs22 / python312 / java21 / dotnet8` (also values held in variables). The scripts:
  - add `--automatic-updates`
  - add a missing `--base-image`
  - update `cloudrun.yml` (`run.googleapis.com/base-images`) and Terraform `base_image_uri`
- **App files on a major change** – `package.json` engines, `.nvmrc`, `.python-version`, `*.csproj` TargetFramework, `global.json`
- **AWS Lambda** runtimes (SAM, serverless, Terraform)
- **K8s / Helm** runtime images
- **Version keys** such as `NODE_VERSION`

## Structure
```
config/repositories.xlsx | .csv     repo list (xlsx is used if present)
runtime-minor-patch/                minor-runtime-update.sh + Jenkinsfile
runtime-major/                      major-runtime-update.sh + Jenkinsfile
acs-email-sender.py                 ACS e-mail (Python stdlib only)
docs/JENKINS-SETUP.md               full setup guide
repos/<Repo_Name>/                  clones        (created at run time, git-ignored)
reports/<mode>/                     reports       (created at run time, git-ignored)
```

## Repository list
```csv
Repo_Name,Repo_Link,POC,Email,CC_Email,Token_Name,Base_Branch,POC_GitHub,Deploy_Paths,Enabled
orders-api,https://github.com/my-org/orders-api.git,Ravi Shah,ravi@company.com,"dev1@company.com, dev2@company.com",,main,ravi-shah,,Y
```
- **E-mail columns:** duplicates and invalid addresses are dropped, and an address in `Email` is removed from `CC_Email`.
- **`Token_Name`:** names the env variable that holds this repo's GitHub token. Leave it empty to use `GITHUB_TOKEN`.
- **`Enabled`:** set `N` to skip a repo.

## Jenkins credentials (Secret text)
| ID | Variable |
|---|---|
| `github-pr-bot-token` | `GITHUB_TOKEN` (fine-grained: Contents, Pull requests, Issues, Workflows = read/write) |
| `acs-email-endpoint` | `ACS_ENDPOINT` |
| `acs-email-access-key` | `ACS_ACCESS_KEY` |
| `acs-email-sender` | `ACS_SENDER` (MailFrom of a verified domain) |
| *optional* `gcp-runtime-reader` (Secret file) | read the Cloud Run runtime list |

Extra tokens (`GIT_TOKEN2` …) and other credential IDs are mapped at the top of each Jenkinsfile.

## Run
**Jenkins:** New Item → *Pipeline* → *Pipeline script from SCM* → Script Path `runtime-minor-patch/Jenkinsfile`. Create a second job with `runtime-major/Jenkinsfile`.

The first build uses `DRY_RUN=true`, so it pushes nothing. Turn it off once the reports look right.

**Local (Linux / Git Bash):**
```bash
export GITHUB_TOKEN=ghp_xxx
DRY_RUN=true ./runtime-minor-patch/minor-runtime-update.sh
EMAIL_TEST_MODE=true TEAM_EMAIL=me@company.com python3 acs-email-sender.py --report-dir reports/minor-patch
```

**Requirements:** bash 4.3+, git, curl, jq, python3 + openpyxl; gcloud is optional.

## Output
- **Per repo:** `reports/<mode>/repo-reports/<Repo_Name>.txt`, with the file, old version, new version and status for each change.
- **Excel:** `reports/<mode>/runtime-<mode>-report-<ts>.xlsx`. The **Summary Report** sheet has repository, files discovered / updated / skipped / failed, PR ID and POC Email.
- **ZIP** of all TXT reports, plus a **TOTAL SUMMARY**.
- **E-mail** after all repos are done: the all-repo summary in the body, with the Excel report and the ZIP attached.

Exit codes: `0` ok · `2` some repos failed → build **UNSTABLE**. Details: [docs/JENKINS-SETUP.md](docs/JENKINS-SETUP.md).
