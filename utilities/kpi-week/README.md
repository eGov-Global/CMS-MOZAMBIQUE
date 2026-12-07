# Weekly M&E KPI extraction

`kpi-week.py` collects one week of monitoring-and-evaluation figures for Fala
Cidadão and prints them in the order of the tracking workbook, optionally
writing the same rows as CSV.

It reads from three places and none of them is this tool's own store: the PGR
analytics API for complaint figures, the platform Postgres for authentication
and notification counts, and the nginx access logs for logins, page loads,
dashboard opens and error pages. Only the PGR half is required. Anything the
deployment does not expose prints as `-` rather than a zero, because a missing
measurement and a real zero are different answers.

Pure standard library — Python 3.9 or newer, no packages to install.

## Getting Started

```
cp kpi.env.example kpi.env
chmod 600 kpi.env
$EDITOR kpi.env
python3 kpi-week.py 2026-09-14 2026-09-20
```

The two arguments are the week's first and last day, inclusive, as `YYYY-MM-DD`.
Add `--csv` to also write `kpi-<start>_<end>.csv`, or `--csv <file>` to choose
the name.

Values are read from the environment first, then from a `kpi.env` beside the
script. A real environment variable always wins, so a cron entry can override
the file without editing it. `kpi.env` holds credentials and is gitignored;
keep it that way.

### Configuration

Week boundaries are Maputo midnight (`Africa/Maputo`), and week numbers count
from W1 = 2026-08-31, the first week of the tracking sheet. Both are fixed in
the script.

| Variable | What it controls |
|---|---|
| `BASE_URL` | the deployment's base URL (default `https://uat.falacidadao.gov.mz`) |
| `TENANT_ID` | tenant the PGR figures are scoped to (default `mz`) |

Then one of: `AUTH_TOKEN` for a short-lived token pasted in by hand, or
`PGR_USERNAME` and `PGR_PASSWORD` for a service account the script mints its own
token from. Unattended runs need the second — a pasted token expires. If the
login fails, the run stops and no report is written.

| Variable | What it controls |
|---|---|
| `PG_CONTAINER`, `PG_USER`, `PG_DB` | Postgres reached via `docker exec psql`; authentication and notification columns |
| `NGINX_ACCESS_GLOB` | access logs for the web-usage columns (default `/var/log/nginx/access.log*`, `.gz` read too) |
| `PGR_USER_TYPE`, `OAUTH_CLIENT_ID`, `OAUTH_CLIENT_SECRET` | only if the deployment's OAuth differs from the DIGIT default |
| `HTTP_HOST_HEADER` | see below |
| `TZ_NAME` | read by `run-weekly.sh` only, to pick last week; set it to `Africa/Maputo` |

### Running against a host with no public DNS

Point `BASE_URL` at Kong on the box, and set `HTTP_HOST_HEADER` to the public
domain so Kong still matches its route:

```
BASE_URL=http://localhost:8000
HTTP_HOST_HEADER=falacidadao.gov.mz
```

### Weekly runs

`run-weekly.sh` computes the last complete Monday-to-Sunday window and writes a
CSV beside the script under `out/`. Paths resolve from the script's own
location, so the checkout can live anywhere:

```
0 6 * * 1  /path/to/kpi-week/run-weekly.sh >> /var/log/kpi-week.log 2>&1
```

It shells out to `python3` for the date arithmetic rather than `date -d`, which
is GNU-only and absent on BSD and macOS.

## What the columns come from

Every metric carries its source in the CSV's `source` column, so a number can
always be traced. The groupings:

- **PGR analytics API** — everything about complaints: filed, solved, rejected,
  reopened, backlog, SLA compliance, resolution times, CSAT. All queries go in
  one call to `/pgr-services/v2/analytics/_query`.
- **Postgres** — failed authentications, new registrations, and notification
  dispatch counts per channel.
- **nginx access logs** — the web-usage columns below.
- **not configured** — session durations, complaint-form starts and form
  abandonment. They need page-level analytics: the UI moves between screens
  without reloading, so nginx never sees those steps.

### nginx access logs

| Column | Counted as |
|---|---|
| Successful Authentications / Successful Logins | `POST /user/oauth/token` answered 200, split citizen/employee by the referring page |
| Landing Page Visitors | distinct IP + browser that loaded `/digit-ui/landing` |
| Tutorial Page Visitors | distinct IP + browser that loaded `/digit-ui/tutorial` directly |
| Unique Employee Visitors | distinct IP + browser with successful requests from employee pages (login and error screens excluded) |
| Dashboard Accesses | `POST /pgr-services/v2/analytics/packs` answered 200 — one per dashboard open |
| Error Pages Displayed | loads of `/digit-ui/citizen/error` and `/digit-ui/employee/user/error` |

Limits to keep in mind:

- **Tutorial Page Visitors is an undercount.** The landing page opens the
  tutorial without a page load, so only direct visits (link, bookmark, refresh)
  reach nginx.
- **Unique Employee Visitors is approximate.** Several employees behind one
  office IP with the same browser count as one.
- **Error pages** are counted exactly when the UI sends the user there, because
  it does so with a full page load.
- The script's own API calls (`Python-urllib`) are excluded.
- IP addresses are only held in memory to count distinct visitors; they are
  never printed or written.
- Bounded by log rotation: if the logs no longer reach the week's start, every
  nginx column prints `-` rather than an undercount. Lines not in nginx's
  `combined` format leave the web-usage columns at `-`; login counts still work.

### Other notes

Five columns are permanently `-` because nothing in the platform produces them:
staff satisfaction and its survey responses, open P1 defects, and the two
facing-downtime minutes. Downtime would come from gatus or Prometheus, which
this tool does not read.

OTP volume is `-` rather than `0` when no OTP rows exist at all, since that
means OTP is not routed through novu-bridge on that deployment — unmeasurable
rather than none.

**Active Cases Beyond SLA** reads the complaints' current state (open and past
SLA now), so regenerating an old week gives a different answer once those
complaints close. Run each week soon after it ends.

**Total Active Cases** is reconstructed from cumulative totals: created before
the week end, minus resolved and rejected before it. A complaint rejected and
later reopened is subtracted even though it is active again.

Postgres counts are not filtered by tenant: the tables are shared by every
tenant on the box, which on Fala Cidadão is the single `mz` tenant.

## Debugging

| Flag | Effect |
|---|---|
| `--raw` | dump the PGR analytics response to stderr |

An unreachable source never aborts the run. PGR and Postgres failures each print
one line to stderr and leave their columns as `-`, so a partial outage still
produces the rest of the sheet.
