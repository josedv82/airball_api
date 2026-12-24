# Keeping the free Render instance awake

The API runs on a free Render web service. Render spins a free
service down after 15 minutes without inbound traffic, and the
next request waits for it to spin back up (Render says up to
about a minute; measured here on 2026-12-24, a cold
`GET /v1/health` took 21 seconds). This page is the no-spend
workaround: an external cron pings the tiny `GET /v1/ping`
route every 10 minutes, so the idle timer never reaches 15.

## The limits that decide whether this is safe

- Render grants **750 free instance hours per workspace per
  calendar month**, shared across every free web service in the
  workspace. A spun-down service uses none; a running one does.
  If the pool runs out, Render suspends **all** free web
  services in the workspace until the next month.
- One service kept awake around the clock uses 720 hours in a
  30-day month and 744 in a 31-day month. That fits, with
  6–30 hours to spare — **only if this is the only free web
  service in the workspace** (or the others barely run). Check
  Render Dashboard → Billing → Monthly Free Usage before
  turning this on, and again if you ever add a second free
  service. Two always-awake free services will exhaust the
  pool and both get suspended.
- Bandwidth is a non-issue: `/v1/ping` returns
  `{"status":"ok"}` (15 bytes) about 4,300 times a month.
- Nothing here removes the other free-tier limits (512 MB RAM,
  one instance, ephemeral filesystem, restarts at Render's
  discretion). It only removes the idle spin-down, most of
  the time. See the caveats under each option.

## Option 1 (recommended): GitHub Actions cron

No new account, lives in this repo, free on a public repo.
The one catch: the workflow file has to be added by someone
with write access through the GitHub UI (the automation that
maintains this repo cannot push files under
`.github/workflows/`).

1. In GitHub, open this repo → **Add file → Create new file**.
2. Name it `.github/workflows/keep-alive.yml`.
3. Paste the file below exactly, commit to `main`.
4. Open the **Actions** tab, pick **Keep alive**, and run it
   once with **Run workflow** to check it goes green. After
   that it runs itself every 10 minutes (at :03, :13, :23 …
   — offset from the top of the hour, when scheduled runs
   queue worst).

```yaml
name: Keep alive

# Ping the free Render instance every 10 minutes so it does not
# spin down after 15 minutes idle. See docs/keep-alive.md for
# the free-hours maths before adding a second free service.
on:
  schedule:
    - cron: "3-59/10 * * * *"
  workflow_dispatch:

permissions: {}

concurrency:
  group: keep-alive
  cancel-in-progress: false

jobs:
  ping:
    runs-on: ubuntu-latest
    timeout-minutes: 3
    steps:
      - name: Ping /v1/ping
        run: |
          # --max-time 90: a ping that finds the instance asleep
          # has to wait out the spin-up (~1 min worst case).
          # Never fail the run: this job's job is to knock, not
          # to monitor, and a red run every 10 minutes during an
          # outage would just be notification spam.
          if curl -fsS --max-time 90 \
               -H "Cache-Control: no-cache" \
               https://airball-api.onrender.com/v1/ping; then
            echo
            echo "airball_api is awake."
          else
            echo "::warning::Ping failed; the instance may be"
            echo "::warning::spinning up or down. Next ping in"
            echo "::warning::10 minutes will knock again."
          fi
```

Caveats, honestly:

- GitHub scheduled runs can be **delayed or dropped** under
  load. A dropped run means a 20-minute gap, the instance
  sleeps, and the next ping pays the spin-up once. So this
  makes cold starts rare, not impossible.
- Scheduled workflows in a public repo are disabled after
  60 days with no repository activity. The daily cache-update
  job commits to this repo, which keeps it active; if that
  job ever stops, check the Actions tab for a disabled
  workflow banner.
- 144 short runs a day is noise in the Actions tab. That is
  the price of the free version.

To stop: delete the workflow file, or disable it in the
Actions tab. The instance goes back to sleeping when idle
and stops consuming free hours while asleep.

To keep it awake only part of the day (saves free hours if a
second service ever shares the workspace), restrict the cron
hours, e.g. `3-59/10 12-23,0-5 * * *` for 12:00–05:59 UTC.

## Option 2: cron-job.org (more punctual, new account)

A free external scheduler is more punctual than GitHub's.
Use it instead of, or as a backstop to, Option 1 — running
both is harmless (instance hours count running time, not
requests), it just adds an account to look after.

1. Create a free account at cron-job.org.
2. Create a cronjob: URL
   `https://airball-api.onrender.com/v1/ping`, schedule
   **every 10 minutes**, request method GET.
3. Optionally enable failure notifications, but read the
   timeout note first.

Caveat: cron-job.org's free executions time out after
30 seconds. A ping that finds the instance asleep can take
longer than that to answer, so that one execution is recorded
as a failure even though the knock still woke the instance,
and the next ping 10 minutes later succeeds. A job is only
auto-disabled after more than 25 consecutive failures, which
should not happen while the API itself is healthy — but do
not treat its failure emails as a pure outage alarm.

## Why not ping itself from inside the app?

Rejected. A timer inside the R process can only run while
the instance is already awake; once Render spins it down,
nothing is left to knock. Pinging localhost would not count
as inbound traffic anyway, and pinging its own public URL
from inside is fragile (single-threaded R, outbound quirks)
while consuming exactly the same free instance hours as an
external ping. The knock has to come from outside.

## Checking it worked

- `curl https://airball-api.onrender.com/v1/ping` returns
  `{"status":"ok"}` quickly, even after an hour with no
  other traffic.
- Render Dashboard → Billing → Monthly Free Usage shows free
  hours being consumed steadily (~24/day) and staying inside
  the 750 pool.
- If a first request still occasionally takes ~20–60 seconds,
  a scheduled run was probably dropped; check the Actions
  tab for gaps before changing anything.
