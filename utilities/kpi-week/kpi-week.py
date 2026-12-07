#!/usr/bin/env python3
"""Weekly M&E figures for Fala Cidadao, laid out in the order of the tracking workbook.

Columns the platform cannot produce yet print as "-".

usage: kpi-week.py <week-start YYYY-MM-DD> <week-end YYYY-MM-DD> [authToken] [baseUrl] [tenantId]

Flags: --csv [file]  also write a CSV (default kpi-<start>_<end>.csv); --raw

Config resolution order (env wins, then a `kpi.env` file beside this script):
    AUTH_TOKEN     PGR service authToken (may also be passed as arg 3)
    PGR_USERNAME   service account used to mint a token when AUTH_TOKEN is unset (cron)
    PGR_PASSWORD   its password (keep in kpi.env, chmod 600)
    BASE_URL       PGR base URL           (default https://uat.falacidadao.gov.mz)
    TENANT_ID      PGR tenant             (default mz)
    PG_CONTAINER   platform Postgres container (auth/notification columns; skipped if unset)
    PG_USER/PG_DB  its user and database  (default postgres)
    NGINX_ACCESS_GLOB nginx access logs   (default /var/log/nginx/access.log*)

Web-usage figures come from the nginx access logs. Session length, form starts and
abandonment need page-level analytics: they print "-" with source "not configured".

Put the secrets in kpi.env (chmod 600, never committed) so a run is just:
    python3 kpi-week.py 2026-09-07 2026-09-13
"""
import base64, csv, datetime, glob, gzip, json, os, re, subprocess, sys, urllib.parse, urllib.request, zoneinfo

# ================================================================== globals
# ---- constants
NA = "-"                                          # printed for any figure the platform can't produce
W1_START = datetime.date(2026, 8, 31)             # W1 of the tracking sheet
ZONE = zoneinfo.ZoneInfo("Africa/Maputo")         # weeks start and end at Maputo midnight
ENV_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "kpi.env")
# novu-bridge dispatch rows that are OTP messages
OTP_MATCH = "(lower(event_name) LIKE '%otp%' OR lower(coalesce(template_key, '')) LIKE '%otp%')"
UI = "/digit-ui"                                  # digit-ui context path in nginx URLs
# nginx combined log line: ip, time, method, url, status, referer, user agent
LOG_LINE = re.compile(r'^(\S+) \S+ \S+ \[([^\]]+)\] "(\S+) (\S+)[^"]*" (\d{3}) \S+ "([^"]*)" "([^"]*)"')

# ---- settings (load_settings fills them from args, env and kpi.env)
start = end = None                                # week bounds, "YYYY-MM-DD"
token = None                                      # PGR authToken, given or minted
base = None                                       # PGR/Kong base URL
tenant = None                                     # PGR tenant
HOST_HEADER = None                                # Host header when calling Kong by internal address
PGR_USERNAME = PGR_PASSWORD = None                # service account for minting a token (cron)
PGR_USER_TYPE = OAUTH_CLIENT_ID = OAUTH_CLIENT_SECRET = None
PG_CONTAINER = PG_USER = PG_DB = None             # platform Postgres, via docker exec
NGINX_GLOB = None                                 # nginx access log files

# ---- week window (set_week fills them)
d_start = d_end = None                            # week bounds as dates
FROM = TO = None                                  # week as epoch ms, [FROM, TO)
week_no = None                                    # "W14"
QUERIES = {}                                      # PGR analytics queries for the week

# ---- fetched data and results
res = {}                                          # PGR analytics answer
PGR_MISS = NA                                     # 0 when PGR answered, "-" when it didn't
figures = {}                                      # every computed figure, by name

# ---- where each figure comes from (CSV "source" column)
SOURCES = {
    ("Period", "Week No."): "computed", ("Period", "Week Start"): "input", ("Period", "Week End"): "input",
    ("Unique Visits", "Landing Page Visitors"): "nginx access logs",
    ("Unique Visits", "Tutorial Page Visitors"): "nginx access logs",
    ("Authentication", "Successful Authentications"): "nginx access logs",
    ("Authentication", "Failed Authentications"): "Postgres (egov-user)",
    ("Authentication", "OTP SMS Sent"): "Postgres (novu-bridge dispatch log)",
    ("Authentication", "New Registrations"): "Postgres (egov-user)",
    ("Citizen Journey", "Avg Session Duration (min)"): "not configured",
    ("Citizen Journey", "Complaint Form Started"): "not configured",
    ("Citizen Journey", "Complaints Filed Online"): "PGR API",
    ("Citizen Journey", "Form Abandonment Rate"): "not configured",
    ("Citizen Journey", "Citizen Satisfaction / 5"): "PGR API",
    ("Citizen Journey", "Survey Responses"): "PGR API",
    ("Notifications", "Other SMS Notifications"): "Postgres (novu-bridge)",
    ("Notifications", "WhatsApp Notifications"): "Postgres (novu-bridge)",
    ("Notifications", "Email Notifications"): "Postgres (novu-bridge)",
    ("Reliability", "Error Pages Displayed"): "nginx access logs",
    ("Reliability", "Citizen Facing Downtime (min)"): "gatus/Prometheus (n/a)",
    ("Reliability", "Employee Facing Downtime (min)"): "gatus/Prometheus (n/a)",
    ("Reliability", "Email Notifications"): "Postgres (novu-bridge)",
    ("Reliability", "Notes"): "manual",
    ("Employee Usage", "Successful Logins"): "nginx access logs",
    ("Employee Usage", "Failed Logins"): "Postgres (egov-user)",
    ("Employee Usage", "Unique Employee Visitors"): "nginx access logs",
    ("Employee Usage", "Dashboard Accesses"): "nginx access logs",
    ("Employee Usage", "Avg Session Duration (min)"): "not configured",
    ("Reception", "Complaint Form Started"): "not configured",
    ("Reception", "Complaints Filed by Reception"): "PGR API",
    ("Reception", "Form Abandonment Rate"): "not configured",
    ("Case Processing", "Complaints Solved"): "PGR API",
    ("Case Processing", "Complaints Rejected"): "PGR API",
    ("Case Processing", "Complaints Under Processing"): "PGR API",
    ("Case Processing", "Resolved Within SLA"): "PGR API",
    ("Case Processing", "Active Cases Beyond SLA"): "PGR API",
    ("Case Processing", "Total Active Cases"): "PGR API",
    ("Case Processing", "Avg Resolution Time (h)"): "PGR API",
    ("Case Processing", "Avg Time to First Action (h)"): "PGR API",
    ("Case Processing", "Reopened Complaints"): "PGR API",
    ("Experience & Quality", "Staff Satisfaction / 5"): "none",
    ("Experience & Quality", "Survey Responses"): "none",
    ("Experience & Quality", "Open P1 Defects"): "none",
}


# ================================================================== settings and login
def load_env_file():
    """KEY=value lines from kpi.env beside the script; never overrides real env vars."""
    if not os.path.exists(ENV_FILE):
        return
    for raw in open(ENV_FILE):
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        os.environ.setdefault(key.strip(), value.strip().strip('"').strip("'"))


def positional_args(argv):
    """positional args only: drop flags and the optional filename after --csv."""
    pos, i = [], 0
    while i < len(argv):
        a = argv[i]
        if a == "--csv" and i + 1 < len(argv) and not argv[i + 1].startswith("-"):
            i += 2                                   # skip --csv and its filename
            continue
        if not a.startswith("-"):
            pos.append(a)
        i += 1
    return pos


def load_settings():
    """Week, URLs, credentials and options from the args and the environment."""
    global start, end, token, base, tenant, HOST_HEADER, PGR_USERNAME, PGR_PASSWORD, PGR_USER_TYPE
    global OAUTH_CLIENT_ID, OAUTH_CLIENT_SECRET
    global PG_CONTAINER, PG_USER, PG_DB, NGINX_GLOB
    pos = positional_args(sys.argv[1:])
    start, end = pos[0], pos[1]
    token = pos[2] if len(pos) > 2 else os.environ.get("AUTH_TOKEN")
    base = pos[3] if len(pos) > 3 else os.environ.get("BASE_URL", "https://uat.falacidadao.gov.mz")
    tenant = pos[4] if len(pos) > 4 else os.environ.get("TENANT_ID", "mz")
    # Air-gapped host: point BASE_URL at kong or a container, and set
    # HTTP_HOST_HEADER so kong still matches the public route (e.g. falacidadao.gov.mz).
    HOST_HEADER = os.environ.get("HTTP_HOST_HEADER")
    # Unattended runs (cron): mint a token from service-account credentials instead of
    # pasting a short-lived AUTH_TOKEN. An explicit AUTH_TOKEN still wins if supplied.
    PGR_USERNAME = os.environ.get("PGR_USERNAME")
    PGR_PASSWORD = os.environ.get("PGR_PASSWORD")
    PGR_USER_TYPE = os.environ.get("PGR_USER_TYPE", "EMPLOYEE")
    OAUTH_CLIENT_ID = os.environ.get("OAUTH_CLIENT_ID", "egov-user-client")
    OAUTH_CLIENT_SECRET = os.environ.get("OAUTH_CLIENT_SECRET", "")
    # Postgres queries run via `docker exec psql`; unset -> auth/OTP columns stay "-".
    PG_CONTAINER = os.environ.get("PG_CONTAINER")
    PG_USER = os.environ.get("PG_USER", "postgres")
    PG_DB = os.environ.get("PG_DB", "postgres")
    NGINX_GLOB = os.environ.get("NGINX_ACCESS_GLOB", "/var/log/nginx/access.log*")


def mint_token():
    """Fetch a fresh authToken with the service-account credentials."""
    data = urllib.parse.urlencode({"username": PGR_USERNAME, "password": PGR_PASSWORD,
                                   "grant_type": "password", "scope": "read",
                                   "tenantId": tenant, "userType": PGR_USER_TYPE}).encode()
    basic = base64.b64encode(f"{OAUTH_CLIENT_ID}:{OAUTH_CLIENT_SECRET}".encode()).decode()
    req = urllib.request.Request(f"{base}/user/oauth/token", data=data,
                                 headers={"Authorization": f"Basic {basic}",
                                          "Content-Type": "application/x-www-form-urlencoded"})
    if HOST_HEADER:
        req.add_header("Host", HOST_HEADER)
    return json.loads(urllib.request.urlopen(req, timeout=60).read())["access_token"]


def login():
    """Keep a given AUTH_TOKEN, or mint one; stop the whole run if login fails."""
    global token
    if token:
        return
    if not (PGR_USERNAME and PGR_PASSWORD):
        sys.exit("no PGR authToken: set AUTH_TOKEN, or PGR_USERNAME/PGR_PASSWORD to mint one")
    try:
        token = mint_token()
    except Exception as exc:                            # never echo the password
        sys.exit(f"could not mint authToken for {PGR_USERNAME}: {exc}")


def set_week():
    """Week window in Maputo time, the sheet's week number and the PGR queries."""
    global d_start, d_end, FROM, TO, week_no, QUERIES
    d_start = datetime.date.fromisoformat(start)
    d_end = datetime.date.fromisoformat(end)
    FROM = int(datetime.datetime.combine(d_start, datetime.time()).replace(tzinfo=ZONE).timestamp() * 1000)
    TO = int(datetime.datetime.combine(d_end + datetime.timedelta(days=1), datetime.time())
             .replace(tzinfo=ZONE).timestamp() * 1000)
    week_no = f"W{(d_start - W1_START).days // 7 + 1}"
    QUERIES = build_queries()


def build_queries():
    """PGR analytics queries for the week window."""
    filed = {"created_at": {"gte": FROM, "lt": TO}}
    resolved = {"resolved_at": {"gte": FROM, "lt": TO}, "is_resolved": True}
    return {
        "filed_by_source":  {"grain": "facts", "dimensions": ["source"],
                             "measures": [{"name": "n", "agg": "count"}], "filters": filed},
        "solved":           {"grain": "facts", "measures": [{"name": "n", "agg": "count"}], "filters": resolved},
        # event-dated: the transition happened inside the week (facts has no rejection timestamp)
        "rejected_in_week": {"grain": "events", "measures": [{"name": "n", "agg": "count_distinct",
                                                              "column": "service_request_id"}],
                             "filters": {"entered_at": {"gte": FROM, "lt": TO}, "action": "REJECT"}},
        # backlog at week end, reconstructed from facts: created before TO, minus those already closed
        "backlog":          {"grain": "facts",
                             "measures": [{"name": "created_before", "agg": "count",
                                           "filter": {"created_at": {"lt": TO}}},
                                          {"name": "resolved_before", "agg": "count",
                                           "filter": {"resolved_at": {"lt": TO}}}]},
        "rejected_before":  {"grain": "events", "measures": [{"name": "n", "agg": "count_distinct",
                                                              "column": "service_request_id"}],
                             "filters": {"entered_at": {"lt": TO}, "action": "REJECT"}},
        "open_now":         {"grain": "facts", "measures": [{"name": "n", "agg": "count"}],
                             "filters": {"is_open": True}},
        "filed_still_open": {"grain": "facts", "measures": [{"name": "n", "agg": "count"}],
                             "filters": {**filed, "is_open": True}},
        "filed_total":      {"grain": "facts", "measures": [{"name": "n", "agg": "count"}], "filters": filed},
        "filed_assigned":   {"grain": "facts", "measures": [{"name": "n", "agg": "count"}],
                             "filters": {**filed, "assignment_count": {"gte": 1}}},
        "beyond_sla":       {"grain": "facts", "measures": [{"name": "n", "agg": "count"}],
                             "filters": {"is_open": True, "sla_breached": True}},
        "sla":              {"grain": "facts",
                             "measures": [{"name": "on_time", "agg": "count", "filter": {"sla_breached": False}}],
                             "filters": resolved},
        "avg_resolution":   {"grain": "facts", "measures": [{"name": "ms", "agg": "avg", "column": "resolution_ms"}],
                             "filters": resolved},
        "first_action":     {"grain": "events",
                             "measures": [{"name": "n", "agg": "count_distinct", "column": "service_request_id"},
                                          {"name": "ms", "agg": "avg", "column": "complaint_age_at_event_ms"}],
                             "filters": {"entered_at": {"gte": FROM, "lt": TO}, "is_assignment": True}},
        "reopened_in_week": {"grain": "events", "measures": [{"name": "n", "agg": "count_distinct",
                                                              "column": "service_request_id"}],
                             "filters": {"entered_at": {"gte": FROM, "lt": TO}, "is_reopen": True}},
        "csat":             {"grain": "facts",
                             "measures": [{"name": "avg_rating", "agg": "avg", "column": "rating"},
                                          {"name": "responses", "agg": "count"}],
                             "filters": {**resolved, "has_rating": True}},
    }


# ================================================================== PGR analytics
def fetch_pgr():
    """All analytics queries in one call; {} when PGR refuses or is unreachable."""
    body = {"RequestInfo": {"apiId": "Rainmaker", "ver": ".01", "action": "", "authToken": token},
            "tenantId": tenant, "queries": QUERIES}
    headers = {"Content-Type": "application/json"}
    if HOST_HEADER:
        headers["Host"] = HOST_HEADER
    req = urllib.request.Request(f"{base}/pgr-services/v2/analytics/_query",
                                 data=json.dumps(body).encode(), headers=headers)
    try:
        answer = json.loads(urllib.request.urlopen(req, timeout=60).read())
    except Exception as exc:                                    # unreachable PGR -> "-" columns, not a crash
        print(f"# PGR unavailable: {exc}", file=sys.stderr)
        answer = {}
    if "--raw" in sys.argv:
        print(json.dumps(answer, indent=1, ensure_ascii=False), file=sys.stderr)
    return answer


def rows(key):
    block = (res.get("results") or res).get(key) or {}
    return block.get("rows") or block.get("data") or []


def val(key, col, default=None):
    default = PGR_MISS if default is None else default
    r = rows(key)
    if not r:
        return default
    row = r[0]
    return (row.get(col) if isinstance(row, dict) else row[0]) or default


def hours(ms):
    return round(ms / 3600000, 1) if isinstance(ms, (int, float)) else NA


def pgr_figures():
    """Complaints filed, solved, rejected, backlog, SLA, timings and satisfaction."""
    by_source = {r.get("source"): r.get("n") for r in rows("filed_by_source")}
    csat = val("csat", "avg_rating")
    acted = val("first_action", "n")
    first_action = (f'{hours(val("first_action", "ms"))}   ({acted} assigned this week)'
                    if isinstance(acted, (int, float)) and acted else NA)
    bk = [val("backlog", "created_before"), val("backlog", "resolved_before"), val("rejected_before", "n")]
    backlog_end = bk[0] - bk[1] - bk[2] if all(isinstance(x, (int, float)) for x in bk) else NA
    return {
        "by_source": by_source,
        "filed_web": by_source.get("web", 0),
        "filed_inperson": by_source.get("inperson", 0),
        "csat": csat if csat else NA,
        "csat_responses": val("csat", "responses"),
        "solved": val("solved", "n"),
        "rejected": val("rejected_in_week", "n"),
        "under_processing": val("filed_still_open", "n"),
        "on_time": val("sla", "on_time"),
        "beyond_sla": val("beyond_sla", "n"),
        "backlog_end": backlog_end,
        "avg_resolution": hours(val("avg_resolution", "ms")),
        "first_action": first_action,
        "reopened": val("reopened_in_week", "n"),
    }


# ================================================================== Postgres (optional)
def pg(sql):
    """Single scalar from the platform DB via docker exec psql; NA if unreachable."""
    if not PG_CONTAINER:
        return NA
    try:
        out = subprocess.run(["docker", "exec", PG_CONTAINER, "psql", "-U", PG_USER,
                              "-d", PG_DB, "-tAc", sql],
                             capture_output=True, text=True, timeout=60, check=True).stdout.strip()
        return int(out) if out else 0
    except Exception as exc:                                    # never let PG blank the rest
        print(f"# Postgres unavailable: {exc}", file=sys.stderr)
        return NA


def failed_logins(user_type):
    return pg(f"SELECT count(*) FROM eg_user_login_failed_attempts f "
              f"JOIN eg_user u ON u.uuid = f.user_uuid "
              f"WHERE f.attempt_date >= {FROM} AND f.attempt_date < {TO} "
              f"AND u.type = '{user_type}'")


def nb_count(where):
    """SENT dispatches in the week matching a channel/type predicate; NA if PG unreachable."""
    return pg(f"SELECT count(*) FROM nb_dispatch_log WHERE status = 'SENT' "
              f"AND created_time >= {FROM} AND created_time < {TO} AND {where}")


def postgres_figures():
    """Failed logins, new registrations and notifications sent per channel."""
    failed_citizen = failed_logins("CITIZEN")
    failed_employee = failed_logins("EMPLOYEE")
    # every FE registration goes through OTP, so this gives a floor for the OTP volume
    registrations = pg(f"SELECT count(*) FROM eg_user WHERE type = 'CITIZEN' "
                       f"AND createddate >= '{start}' "
                       f"AND createddate < '{(d_end + datetime.timedelta(days=1)).isoformat()}'")
    otp_sms_sent = nb_count(f"channel = 'SMS' AND {OTP_MATCH}")
    # no OTP rows ever -> OTP isn't routed through novu-bridge here, so it's unmeasurable, not zero
    if pg(f"SELECT count(*) FROM nb_dispatch_log WHERE {OTP_MATCH}") == 0:
        otp_sms_sent = NA
    return {
        "failed_citizen": failed_citizen,
        "failed_employee": failed_employee,
        "registrations": registrations,
        "otp_sms_sent": otp_sms_sent,
        "other_sms": nb_count(f"channel = 'SMS' AND NOT {OTP_MATCH}"),
        "whatsapp_notif": nb_count("channel = 'WHATSAPP'"),
        "email_notif": nb_count("channel = 'EMAIL'"),
    }


# ================================================================== nginx access logs (optional)
# Successful logins aren't in any table -> counted from nginx access logs (token 200s).
# Citizen vs employee is split by the referer (the digit-ui page the token call came from).
# Longer retention than Loki, but still logrotate-bounded: NA when logs don't reach week start.
# The same pass counts page loads, dashboard loads and visitors. IPs only live in in-memory sets to count
# distinct visitors; they are never printed or written.
def read_nginx():
    """One pass over the access logs for the week; None when they don't reach the week start."""
    n = {"logins": {"citizen": 0, "employee": 0}, "landing": set(), "tutorial": set(),
         "employees": set(), "dashboard": 0, "errors_citizen": 0, "errors_employee": 0, "parsed": 0}
    earliest = None
    for path in glob.glob(NGINX_GLOB):
        opener = gzip.open if path.endswith(".gz") else open
        try:
            with opener(path, "rt", errors="replace") as fh:
                for line in fh:
                    try:
                        ts = datetime.datetime.strptime(
                            line.split("[", 1)[1].split("]", 1)[0], "%d/%b/%Y:%H:%M:%S %z")
                    except (IndexError, ValueError):
                        continue
                    ms = int(ts.timestamp() * 1000)
                    earliest = ms if earliest is None else min(earliest, ms)
                    if not FROM <= ms < TO:
                        continue
                    if "POST /user/oauth/token" in line and '" 200 ' in line:
                        for role in n["logins"]:
                            if f"{UI}/{role}" in line:
                                n["logins"][role] += 1
                    count_usage(n, line)
        except OSError:
            continue
    return None if earliest is None or earliest > FROM else n


def count_usage(n, line):
    """Page loads, dashboard loads and employee visitors in one log line (scripts excluded)."""
    m = LOG_LINE.match(line)
    if not m:
        return
    n["parsed"] += 1
    ip, _, method, url, status, referer, agent = m.groups()
    if "Python-urllib" in agent:                           # this script's own API calls
        return
    page, visitor = url.split("?", 1)[0].rstrip("/"), (ip, agent)
    if method == "GET" and status in ("200", "304"):       # full page loads of the SPA
        if page == f"{UI}/landing":
            n["landing"].add(visitor)
        elif page == f"{UI}/tutorial":                     # opened from the landing: in-app, not seen
            n["tutorial"].add(visitor)
        elif page == f"{UI}/citizen/error":                # error pages are full reloads
            n["errors_citizen"] += 1
        elif page == f"{UI}/employee/user/error":
            n["errors_employee"] += 1
    if method == "POST" and page == "/pgr-services/v2/analytics/packs" and status == "200":
        n["dashboard"] += 1                                # one per dashboard open
    if (status.startswith("2") and f"{UI}/employee" in referer
            and f"{UI}/employee/user/" not in referer):    # skip login/error screens
        n["employees"].add(visitor)


def nginx_figures():
    """Successful logins, page loads, dashboard loads, error pages and employee visitors."""
    n = read_nginx()
    keys = ("successful_citizen", "successful_employee", "landing_visitors", "tutorial_visitors",
            "unique_employees", "dashboard_accesses", "error_pages", "error_pages_emp")
    if n is None:                                          # logs don't reach the week start
        return dict.fromkeys(keys, NA)
    known = bool(n["parsed"])                              # unknown log format -> only logins
    return {
        "successful_citizen": n["logins"]["citizen"],
        "successful_employee": n["logins"]["employee"],
        "landing_visitors": len(n["landing"]) if known else NA,
        "tutorial_visitors": len(n["tutorial"]) if known else NA,   # direct loads only
        "unique_employees": len(n["employees"]) if known else NA,   # distinct IP + browser
        "dashboard_accesses": n["dashboard"] if known else NA,
        "error_pages": n["errors_citizen"] if known else NA,
        "error_pages_emp": n["errors_employee"] if known else NA,
    }


# ================================================================== output
def build_sheets():
    """The figures in the order and grouping of the tracking workbook."""
    f = figures
    return [
        ("Citizen", [
            ("Period", [("Week No.", week_no), ("Week Start", start), ("Week End", end)]),
            ("Unique Visits", [("Landing Page Visitors", f["landing_visitors"]),
                               ("Tutorial Page Visitors", f["tutorial_visitors"])]),
            ("Authentication", [("Successful Authentications", f["successful_citizen"]),
                                ("Failed Authentications", f["failed_citizen"]),
                                ("OTP SMS Sent", f["otp_sms_sent"]), ("New Registrations", f["registrations"])]),
            ("Citizen Journey", [("Avg Session Duration (min)", NA),
                                 ("Complaint Form Started", NA),
                                 ("Complaints Filed Online", f["filed_web"]),
                                 ("Form Abandonment Rate", NA),
                                 ("Citizen Satisfaction / 5", f["csat"]),
                                 ("Survey Responses", f["csat_responses"])]),
            ("Notifications", [("Other SMS Notifications", f["other_sms"]),
                               ("WhatsApp Notifications", f["whatsapp_notif"]),
                               ("Email Notifications", f["email_notif"])]),
            ("Reliability", [("Error Pages Displayed", f["error_pages"]), ("Citizen Facing Downtime (min)", NA),
                             ("Notes", NA)]),
        ]),
        ("Employee", [
            ("Period", [("Week No.", week_no), ("Week Start", start), ("Week End", end)]),
            ("Employee Usage", [("Successful Logins", f["successful_employee"]),
                                ("Failed Logins", f["failed_employee"]),
                                ("Unique Employee Visitors", f["unique_employees"]),
                                ("Dashboard Accesses", f["dashboard_accesses"]),
                                ("Avg Session Duration (min)", NA)]),
            ("Reception", [("Complaint Form Started", NA),
                           ("Complaints Filed by Reception", f["filed_inperson"]),
                           ("Form Abandonment Rate", NA)]),
            ("Case Processing", [("Complaints Solved", f["solved"]),
                                 ("Complaints Rejected", f["rejected"]),
                                 ("Complaints Under Processing", f["under_processing"]),
                                 ("Resolved Within SLA", f["on_time"]),
                                 ("Active Cases Beyond SLA", f["beyond_sla"]),
                                 ("Total Active Cases", f["backlog_end"]),
                                 ("Avg Resolution Time (h)", f["avg_resolution"]),
                                 ("Avg Time to First Action (h)", f["first_action"]),
                                 ("Reopened Complaints", f["reopened"])]),
            ("Experience & Quality", [("Staff Satisfaction / 5", NA), ("Survey Responses", NA),
                                      ("Open P1 Defects", NA)]),
            ("Reliability", [("Email Notifications", f["email_notif"]),
                             ("Error Pages Displayed", f["error_pages_emp"]),
                             ("Employee Facing Downtime (min)", NA), ("Notes", NA)]),
        ]),
    ]


def print_report(sheets):
    """Console report: data sources, then every sheet, band and figure."""
    print(f"# complaints: {base} (tenant {tenant})")
    print(f"# web usage: nginx access logs {NGINX_GLOB}")
    print()
    for sheet, bands in sheets:
        print(f"{sheet}:")
        for band, fields in bands:
            print(f"    {band}:")
            for label, value in fields:
                print(f"        {label + ':':<32} {value}")
        print()


def write_csv(sheets):
    """--csv [file]: one row per figure, with its source and the week."""
    if "--csv" not in sys.argv:
        return
    i = sys.argv.index("--csv")
    outfile = (sys.argv[i + 1] if i + 1 < len(sys.argv) and not sys.argv[i + 1].startswith("-")
               else f"kpi-{start}_{end}.csv")
    with open(outfile, "w", newline="") as fh:
        w = csv.writer(fh)
        w.writerow(["sheet", "band", "metric", "value", "source", "week", "week_start", "week_end"])
        for sheet, bands in sheets:
            for band, fields in bands:
                for label, value in fields:
                    w.writerow([sheet, band, label, value, SOURCES.get((band, label), ""),
                                week_no, start, end])
    print(f"# wrote {outfile}", file=sys.stderr)


def print_other_sources():
    """Complaints filed through channels neither sheet shows (e.g. WhatsApp)."""
    other = {k: v for k, v in figures["by_source"].items() if k not in ("web", "inperson")}
    if other:
        print("Not represented in either sheet — filed via:",
              ", ".join(f"{k} {v}" for k, v in sorted(other.items())))


# ================================================================== main
def main():
    global res, PGR_MISS
    load_env_file()                       # kpi.env values become defaults for the environment
    load_settings()                       # week, URLs, credentials and options from args and env
    login()                               # use AUTH_TOKEN or mint one; stop if login fails
    set_week()                            # week window in Maputo time, week number, PGR queries
    res = fetch_pgr()                     # complaint analytics; empty if PGR refuses or is down
    PGR_MISS = 0 if res else NA           # no PGR answer prints "-", a real zero prints 0
    figures.update(pgr_figures())         # complaint counts, backlog, SLA, timings, satisfaction
    figures.update(postgres_figures())    # failed logins, registrations, notifications sent
    figures.update(nginx_figures())       # logins, visitors, dashboard opens, error pages from nginx logs
    sheets = build_sheets()               # figures in the tracking workbook's order
    print_report(sheets)                  # print everything to the console
    write_csv(sheets)                     # also write the CSV when --csv is given
    print_other_sources()                 # complaints filed via channels outside both sheets


if __name__ == "__main__":
    main()
