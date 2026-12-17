#!/usr/bin/env python3
"""
acs-email-sender.py - send the runtime-update reports with Azure Communication Services (ACS) Email.

Standard library only. Signs requests with HMAC-SHA256 (no SDK needed).

  Summary mail (default): To = TEAM_EMAIL (+ POC e-mails with --include-pocs), CC = repos' CC_Email (with --include-pocs)
                          body   = totals + one row per repository + TOTAL SUMMARY text
                          attach = Excel report + ZIP of all TXT reports
  Per-repo mail (--mode per-repo): To = repo POC Email, CC = repo CC_Email, body + attachment = that repo's TXT report

Secrets come from the environment only (Jenkins withCredentials):
  ACS_ENDPOINT     https://<resource>.<region>.communication.azure.com
  ACS_ACCESS_KEY   primary/secondary key of the ACS resource (base64)
  ACS_SENDER       DoNotReply@<verified-domain>   (MailFrom address of a connected domain)
  or ACS_CONNECTION_STRING "endpoint=https://...;accesskey=..."  instead of ENDPOINT + KEY
Optional: ACS_API_VERSION (2023-03-31), ACS_SENDER_NAME, ACS_REPLY_TO, BUILD_URL, JOB_NAME, BUILD_NUMBER

Exit codes: 0 sent (or dry run), 1 at least one mail failed, 2 configuration error.
"""
import argparse, base64, datetime, glob, hashlib, hmac, html, json, os, re, sys, time
import urllib.error, urllib.parse, urllib.request

API_VERSION = os.environ.get("ACS_API_VERSION", "2023-03-31")
MAX_RECIPIENTS = 50                      # ACS limit per message (To + CC + BCC)
MAX_REQUEST_BYTES = 9_500_000            # ACS limit is 10 MB per request incl. base64 attachments
EMAIL_RE = re.compile(r"^[A-Za-z0-9._%+'-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$")
MIME = {".xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        ".zip": "application/zip", ".txt": "text/plain", ".csv": "text/csv", ".diff": "text/plain"}


def log(msg):
    print(f"[mail] {msg}", flush=True)


# ------------------------------------------------------------------ recipients
def clean_list(values, seen=None, label=""):
    """split on , ; whitespace - validate - drop duplicates (case-insensitive) and anything already in `seen`"""
    seen = set() if seen is None else seen
    out = []
    for v in values:
        for a in re.split(r"[,;\s]+", v or ""):
            if not a:
                continue
            if not EMAIL_RE.match(a):
                log(f"WARN invalid address dropped{(' (' + label + ')') if label else ''}: {a}")
                continue
            k = a.lower()
            if k in seen:
                continue
            seen.add(k)
            out.append(a)
    return out


def build_recipients(to_in, cc_in):
    seen = set()
    to = clean_list(to_in, seen, "To")
    cc = clean_list(cc_in, seen, "CC")      # an address in To is never repeated in CC
    return to, cc


def chunk_recipients(to, cc):
    """ACS allows 50 recipients per message: keep To in every mail, spread CC over several mails"""
    if len(to) + len(cc) <= MAX_RECIPIENTS:
        return [(to, cc)]
    if len(to) >= MAX_RECIPIENTS:
        to_chunks = [to[i:i + MAX_RECIPIENTS] for i in range(0, len(to), MAX_RECIPIENTS)]
        return [(t, []) for t in to_chunks] + ([([], cc[i:i + MAX_RECIPIENTS]) for i in range(0, len(cc), MAX_RECIPIENTS)] if cc else [])
    room = MAX_RECIPIENTS - len(to)
    return [(to, cc[i:i + room]) for i in range(0, len(cc), room)]


# ------------------------------------------------------------------ ACS client
class AcsEmail:
    def __init__(self, endpoint, key, sender, sender_name=None, reply_to=None):
        self.endpoint = endpoint.rstrip("/")
        self.host = urllib.parse.urlparse(self.endpoint).netloc
        self.key = base64.b64decode(key)
        self.sender = sender
        self.reply_to = reply_to

    @staticmethod
    def _rfc1123(now=None):
        now = now or datetime.datetime.now(datetime.timezone.utc)
        days = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        return f"{days[now.weekday()]}, {now.day:02d} {months[now.month - 1]} {now.year:04d} {now:%H:%M:%S} GMT"

    def _signed_headers(self, method, path_and_query, body: bytes):
        date = self._rfc1123()
        content_hash = base64.b64encode(hashlib.sha256(body).digest()).decode()
        to_sign = f"{method}\n{path_and_query}\n{date};{self.host};{content_hash}"
        sig = base64.b64encode(hmac.new(self.key, to_sign.encode("utf-8"), hashlib.sha256).digest()).decode()
        return {
            "x-ms-date": date,
            "x-ms-content-sha256": content_hash,
            "Authorization": f"HMAC-SHA256 SignedHeaders=x-ms-date;host;x-ms-content-sha256&Signature={sig}",
            "Content-Type": "application/json",
        }

    def _request(self, method, url, body: bytes = b"", retries=4):
        u = urllib.parse.urlparse(url)
        pq = u.path + (("?" + u.query) if u.query else "")
        for attempt in range(1, retries + 1):
            req = urllib.request.Request(url, data=body if method == "POST" else None, method=method,
                                         headers=self._signed_headers(method, pq, body))
            try:
                with urllib.request.urlopen(req, timeout=60) as r:
                    return r.status, dict(r.headers), r.read()
            except urllib.error.HTTPError as e:
                txt = e.read()
                if e.code in (429, 500, 502, 503, 504) and attempt < retries:
                    wait = int(e.headers.get("retry-after") or 5 * attempt)
                    log(f"HTTP {e.code} - retry in {wait}s ({attempt}/{retries})")
                    time.sleep(wait)
                    continue
                return e.code, dict(e.headers), txt
            except urllib.error.URLError as e:
                if attempt < retries:
                    log(f"network error {e.reason} - retry ({attempt}/{retries})")
                    time.sleep(5 * attempt)
                    continue
                raise
        return 0, {}, b""

    def send(self, subject, text, html_body, to, cc, attachments, timeout=300):
        msg = {
            "senderAddress": self.sender,
            "content": {"subject": subject, "plainText": text, "html": html_body},
            "recipients": {"to": [{"address": a} for a in to], "cc": [{"address": a} for a in cc]},
            "attachments": attachments,
            "userEngagementTrackingDisabled": True,
        }
        if self.reply_to:
            msg["replyTo"] = [{"address": self.reply_to}]
        body = json.dumps(msg).encode("utf-8")
        url = f"{self.endpoint}/emails:send?api-version={API_VERSION}"
        code, headers, resp = self._request("POST", url, body)
        if code != 202:
            raise RuntimeError(f"send rejected: HTTP {code} {resp[:500].decode('utf-8', 'replace')}")
        op = headers.get("Operation-Location") or headers.get("operation-location")
        op_id = json.loads(resp or b"{}").get("id", "?")
        if not op:
            return op_id, "Accepted"
        deadline = time.time() + timeout
        status = "Running"
        while time.time() < deadline:
            time.sleep(int(headers.get("retry-after") or headers.get("Retry-After") or 5))
            code, headers, resp = self._request("GET", op)
            data = json.loads(resp or b"{}")
            status = data.get("status", "?")
            if status in ("Succeeded", "Failed", "Canceled"):
                if status != "Succeeded":
                    raise RuntimeError(f"operation {op_id} {status}: {json.dumps(data.get('error'))}")
                return op_id, status
        return op_id, f"{status} (still running after {timeout}s - check ACS logs)"


# ------------------------------------------------------------------ report data
def read_props(path):
    props = {}
    if os.path.exists(path):
        for line in open(path, encoding="utf-8"):
            if "=" in line:
                k, v = line.rstrip("\n").split("=", 1)
                props[k] = v
    return props


def read_rows(path):
    """repo-file-summary.tsv: repo dir poc to cc discovered updated skipped failed pr_id pr_url result"""
    rows = []
    if os.path.exists(path):
        for line in open(path, encoding="utf-8"):
            p = line.rstrip("\n").split("\t")
            if len(p) >= 12:
                rows.append(dict(repo=p[0], dir=p[1], poc=p[2], to=p[3], cc=p[4], disc=int(p[5]), upd=int(p[6]),
                                 skip=int(p[7]), fail=int(p[8]), pr_id=p[9], pr_url=p[10], result=p[11]))
    return rows


def attachment(path):
    raw = open(path, "rb").read()
    return {"name": os.path.basename(path), "contentType": MIME.get(os.path.splitext(path)[1].lower(), "application/octet-stream"),
            "contentInBase64": base64.b64encode(raw).decode()}


def fit_attachments(paths, body_len, notes):
    """keep attachments while the request stays below ACS 10 MB; drop the largest ones otherwise"""
    atts, size = [], body_len
    for p in sorted(paths, key=os.path.getsize):
        a = attachment(p)
        s = len(a["contentInBase64"]) + 300
        if size + s > MAX_REQUEST_BYTES:
            notes.append(f"{os.path.basename(p)} ({os.path.getsize(p) // 1024} KB) not attached - ACS 10 MB limit; download it from the build artifacts")
            continue
        atts.append(a)
        size += s
    return atts


RESULT_COLOR = {"PR_CREATED": "#C6EFCE", "PR_UPDATED": "#C6EFCE", "NO_CHANGES": "#DDEBF7", "DRY_RUN": "#FFF2CC",
                "NO_RUNTIME_FOUND": "#EDEDED"}


def summary_html(props, rows, summary_txt, notes, build_url):
    e = html.escape
    tot = lambda k: sum(r[k] for r in rows)
    prs = int(props.get("PR_CREATED", 0)) + int(props.get("PR_UPDATED", 0))
    cards = [("Repositories", props.get("REPOS", len(rows))), ("Pull requests", f"{prs} ({props.get('PR_CREATED', 0)} new, {props.get('PR_UPDATED', 0)} updated)"),
             ("Deployment files discovered", props.get("FILES_DISCOVERED", tot("disc"))), ("Deployment files updated", props.get("FILES_UPDATED", tot("upd"))),
             ("Deployment files skipped (up to date)", props.get("FILES_SKIPPED", tot("skip"))), ("Deployment files failed / review", props.get("FILES_FAILED", tot("fail"))),
             ("Repositories up to date", props.get("UP_TO_DATE", 0)), ("Repositories failed", props.get("FAILED", 0))]
    if props.get("DRY_RUN") == "true":
        cards.insert(2, ("Dry run - repos with changes (no PR)", props.get("DRY_RUN_CHANGES", 0)))
    th = "style='background:#1F3864;color:#fff;padding:6px 8px;text-align:left;border:1px solid #ccc'"
    td = "style='padding:5px 8px;border:1px solid #ccc'"
    tdr = "style='padding:5px 8px;border:1px solid #ccc;text-align:right'"
    h = [f"<div style='font-family:Segoe UI,Arial,sans-serif;font-size:13px;color:#222'>",
         f"<h2 style='margin:0 0 6px'>Runtime version update - {e(props.get('MODE', ''))}{' (DRY RUN)' if props.get('DRY_RUN') == 'true' else ''}</h2>"]
    if build_url:
        h.append(f"<p>Build: <a href='{e(build_url)}'>{e(build_url)}</a> &middot; <a href='{e(build_url)}artifact/'>all reports</a></p>")
    h.append("<table style='border-collapse:collapse;margin:8px 0 16px'>")
    for k, v in cards:
        h.append(f"<tr><td {td}><b>{e(str(k))}</b></td><td {tdr}>{e(str(v))}</td></tr>")
    h.append("</table><h3 style='margin:8px 0'>Per repository</h3><table style='border-collapse:collapse'>")
    h.append("<tr>" + "".join(f"<th {th}>{c}</th>" for c in ["Repository name", "Discovered", "Updated", "Skipped", "Failed", "PR ID", "POC Email", "Result"]) + "</tr>")
    for r in rows:
        pr = f"<a href='{e(r['pr_url'])}'>{e(r['pr_id'])}</a>" if r["pr_url"] not in ("", "-") else e(r["pr_id"])
        col = RESULT_COLOR.get(r["result"], "#FFC7CE" if "FAILED" in r["result"] else "#FFFFFF")
        h.append(f"<tr><td {td}>{e(r['repo'])}</td><td {tdr}>{r['disc']}</td><td {tdr}>{r['upd']}</td><td {tdr}>{r['skip']}</td>"
                 f"<td {tdr}>{r['fail']}</td><td {td}>{pr}</td><td {td}>{e(r['to'].replace(',', ', ') or '-')}</td>"
                 f"<td style='padding:5px 8px;border:1px solid #ccc;background:{col}'>{e(r['result'])}</td></tr>")
    h.append(f"<tr><td {td}><b>TOTAL</b></td><td {tdr}><b>{tot('disc')}</b></td><td {tdr}><b>{tot('upd')}</b></td>"
             f"<td {tdr}><b>{tot('skip')}</b></td><td {tdr}><b>{tot('fail')}</b></td><td {td}></td><td {td}></td><td {td}></td></tr></table>")
    for n in notes:
        h.append(f"<p style='color:#9C5700'>&#9888; {e(n)}</p>")
    h.append("<p>Attached: Excel report (sheet <i>Summary Report</i>) and a ZIP with every repository's TXT report.</p>")
    if summary_txt:
        h.append(f"<details><summary>TOTAL SUMMARY (text)</summary><pre style='font-family:Consolas,monospace;font-size:11px'>{e(summary_txt)}</pre></details>")
    h.append("</div>")
    return "".join(h)


def summary_text(props, rows, notes, build_url):
    lines = [f"Runtime version update - {props.get('MODE', '')}{' (DRY RUN)' if props.get('DRY_RUN') == 'true' else ''}", build_url or "", "",
             f"Repositories            : {props.get('REPOS', len(rows))}",
             f"Pull requests           : {int(props.get('PR_CREATED', 0)) + int(props.get('PR_UPDATED', 0))}",
             f"Files discovered        : {props.get('FILES_DISCOVERED', 0)}",
             f"Files updated           : {props.get('FILES_UPDATED', 0)}",
             f"Files skipped (current) : {props.get('FILES_SKIPPED', 0)}",
             f"Files failed / review   : {props.get('FILES_FAILED', 0)}",
             f"Repositories failed     : {props.get('FAILED', 0)}", "",
             f"{'REPOSITORY':40} {'DISC':>5} {'UPD':>5} {'SKIP':>5} {'FAIL':>5}  {'PR':8} POC EMAIL"]
    for r in rows:
        lines.append(f"{r['repo'][:40]:40} {r['disc']:>5} {r['upd']:>5} {r['skip']:>5} {r['fail']:>5}  {r['pr_id']:8} {r['to'] or '-'}")
    lines += [""] + notes
    return "\n".join(lines)


# ------------------------------------------------------------------ main
def main():
    ap = argparse.ArgumentParser(description="Send runtime-update reports via Azure Communication Services Email")
    ap.add_argument("--report-dir", required=True, help="e.g. reports/minor-patch")
    ap.add_argument("--mode", choices=["summary", "per-repo", "both"], default=os.environ.get("EMAIL_MODE", "summary"))
    ap.add_argument("--to", default=os.environ.get("TEAM_EMAIL", ""), help="summary mail recipients (comma separated)")
    ap.add_argument("--cc", default=os.environ.get("TEAM_CC", ""), help="extra CC for the summary mail")
    ap.add_argument("--include-pocs", action="store_true", default=os.environ.get("MAIL_POCS", "false") == "true",
                    help="summary mail: add every repo's Email (To) and CC_Email (CC)")
    ap.add_argument("--subject-prefix", default=os.environ.get("EMAIL_SUBJECT_PREFIX", "[Runtime update]"))
    ap.add_argument("--dry-run", action="store_true", default=os.environ.get("EMAIL_TEST_MODE", "false") == "true",
                    help="print recipients/subject/attachments, send nothing")
    a = ap.parse_args()

    rd = a.report_dir.rstrip("/")
    props = read_props(os.path.join(rd, "summary.properties"))
    rows = read_rows(os.path.join(rd, "data", "repo-file-summary.tsv"))
    if not props and not rows:
        log(f"no report data in {rd} - nothing to send"); return 2
    summary_file = os.path.join(rd, "repo-reports", "00-TOTAL-SUMMARY.txt")
    summary_txt = open(summary_file, encoding="utf-8").read() if os.path.exists(summary_file) else ""
    build_url = os.environ.get("BUILD_URL", "")
    build_tag = f" - build #{os.environ['BUILD_NUMBER']}" if os.environ.get("BUILD_NUMBER") else ""

    client = None
    if not a.dry_run:
        endpoint, key = os.environ.get("ACS_ENDPOINT", ""), os.environ.get("ACS_ACCESS_KEY", "")
        cs = os.environ.get("ACS_CONNECTION_STRING", "")
        if cs:
            parts = dict(p.split("=", 1) for p in cs.split(";") if "=" in p)
            endpoint = endpoint or parts.get("endpoint", "")
            key = key or parts.get("accesskey", "")
        sender = os.environ.get("ACS_SENDER", "")
        missing = [n for n, v in (("ACS_ENDPOINT", endpoint), ("ACS_ACCESS_KEY", key), ("ACS_SENDER", sender)) if not v]
        if missing:
            log(f"missing configuration: {', '.join(missing)}"); return 2
        try:
            client = AcsEmail(endpoint, key, sender, os.environ.get("ACS_SENDER_NAME"), os.environ.get("ACS_REPLY_TO"))
        except Exception as ex:                      # bad base64 key etc. - never print the key
            log(f"invalid ACS configuration: {type(ex).__name__}"); return 2

    failures = 0

    def deliver(subject, text, html_body, to, cc, att_paths):
        nonlocal failures
        if not to and not cc:
            log(f"SKIP '{subject}' - no valid recipients"); return
        notes = []
        atts = fit_attachments(att_paths, len(html_body) + len(text), notes)
        if notes:
            html_body = html_body.replace("</div>", "".join(f"<p style='color:#9C5700'>&#9888; {html.escape(n)}</p>" for n in notes) + "</div>", 1)
            text += "\n" + "\n".join(notes)
        for n, (t, c) in enumerate(chunk_recipients(to, cc), 1):
            tag = f" (part {n})" if len(to) + len(cc) > MAX_RECIPIENTS else ""
            log(f"{'DRY-RUN ' if a.dry_run else ''}'{subject}'{tag} To={t} CC={c} attachments={[x['name'] for x in atts]}")
            if a.dry_run:
                continue
            try:
                op, st = client.send(subject, text, html_body, t, c, atts)
                log(f"  sent: operation {op} -> {st}")
            except Exception as ex:
                failures += 1
                log(f"  FAILED: {ex}")

    # ---------- summary mail ----------
    if a.mode in ("summary", "both"):
        to_in, cc_in = [a.to], [a.cc]
        if a.include_pocs:
            to_in += [r["to"] for r in rows]
            cc_in += [r["cc"] for r in rows]
        to, cc = build_recipients(to_in, cc_in)
        prs = int(props.get("PR_CREATED", 0)) + int(props.get("PR_UPDATED", 0))
        subject = (f"{a.subject_prefix} {props.get('MODE', '')}{' [DRY RUN]' if props.get('DRY_RUN') == 'true' else ''} - "
                   f"{props.get('REPOS', len(rows))} repos, {prs} PRs, {props.get('FILES_UPDATED', 0)} files updated, "
                   f"{props.get('FILES_FAILED', 0)} failed, {props.get('FILES_SKIPPED', 0)} up to date"
                   f"{(', ' + props['FAILED'] + ' repo(s) failed') if props.get('FAILED', '0') != '0' else ''}{build_tag}")
        atts = sorted(glob.glob(os.path.join(rd, "*.xlsx"))) + sorted(glob.glob(os.path.join(rd, "*-txt-reports-*.zip")))
        if not glob.glob(os.path.join(rd, "*.xlsx")):
            atts = sorted(glob.glob(os.path.join(rd, "*-summary-report-*.csv")))  # no Excel (openpyxl missing) -> CSV
            atts += sorted(glob.glob(os.path.join(rd, "*-txt-reports-*.zip")))
        deliver(subject, summary_text(props, rows, [], build_url), summary_html(props, rows, summary_txt, [], build_url), to, cc, atts)

    # ---------- one mail per repository ----------
    if a.mode in ("per-repo", "both"):
        for r in rows:
            rep = os.path.join(rd, "repo-reports", f"{r['dir']}.txt")
            if not os.path.exists(rep):
                log(f"SKIP {r['repo']} - report not found"); continue
            to, cc = build_recipients([r["to"]], [r["cc"]])
            if not to:
                log(f"SKIP {r['repo']} - no POC Email"); continue
            body_txt = open(rep, encoding="utf-8").read()
            subject = f"{a.subject_prefix} {props.get('MODE', '')} - {r['repo']}: {r['result']} ({r['upd']} file(s) updated){build_tag}"
            pr_line = f"<p>Pull request: <a href='{html.escape(r['pr_url'])}'>{html.escape(r['pr_id'])}</a></p>" if r["pr_url"] not in ("", "-") else ""
            greet = f"<p>Hello {html.escape(r['poc'] or 'team')},</p>"
            h = (f"<div style='font-family:Segoe UI,Arial,sans-serif;font-size:13px'>{greet}{pr_line}"
                 f"<pre style='font-family:Consolas,monospace;font-size:11px'>{html.escape(body_txt)}</pre></div>")
            atts = [rep] + ([os.path.join(rd, "repo-reports", f"{r['dir']}.diff")] if os.path.exists(os.path.join(rd, "repo-reports", f"{r['dir']}.diff")) else [])
            deliver(subject, f"Hello {r['poc'] or 'team'},\n\n{body_txt}", h, to, cc, atts)

    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
