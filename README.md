# airball_api 🏀

**NBA schedule, travel and rest data, one link away.**

Ever wondered how brutal a team's road trip really is? How many
kilometres they fly in two weeks, how many time zones they cross, how
little rest they get compared with the team they're about to play?

That's what this API answers. It takes the official NBA schedule and
turns it into plain, ready-to-use numbers about travel, rest and
fixture congestion — the stuff performance staff plan around, now
available to anyone with a web browser.

It's live and free to try, no sign-up, no key:

**https://airball-api.onrender.com**

> Note: it runs on a free server that sleeps when nobody's using it,
> so the very first request can take up to a minute to wake up.
> After that it's fast.

## Try it in your browser

Just click a link. You'll get back structured data (JSON) that any
app, spreadsheet tool or dashboard can read.

- **Is it working?**
  [/v1/health](https://airball-api.onrender.com/v1/health)
- **How hard is the Lakers' next two weeks?**
  [/v1/teams/LAL/road-trip](https://airball-api.onrender.com/v1/teams/LAL/road-trip)
  — swap `LAL` for any team code (`BOS`, `NYK`, `GSW`, `MIA`, …).
  Add `?days=7` or `?days=21` to change the window, and
  `?from=2027-01-05` to start from a specific date.
- **The short version** (headline numbers + the three toughest
  pinch points):
  [/v1/teams/LAL/road-trip/glance](https://airball-api.onrender.com/v1/teams/LAL/road-trip/glance)
- **A team's whole-season travel summary:**
  [/v1/teams/LAL/travel](https://airball-api.onrender.com/v1/teams/LAL/travel)
- **Which teams have the most congested schedule?**
  [/v1/schedule/density](https://airball-api.onrender.com/v1/schedule/density)
- **What does every number mean?**
  [/v1/features](https://airball-api.onrender.com/v1/features)
  — the dictionary: each metric's name, unit and definition.

Prefer the older, simpler endpoints? They still work:
`/nba_travel`, `/nba_player_travel`, `/nba_density`,
`/nba_injuries`, `/nba_travel_plot` — e.g.
[/nba_travel?team=LAL](https://airball-api.onrender.com/nba_travel?team=LAL).

## What the numbers mean (the short version)

- **Rest / rest advantage** — days off before a game, and how that
  compares with tonight's opponent. Positive advantage = you're the
  fresher team.
- **Travel** — kilometres flown arena-to-arena, and cumulative
  totals over 7 and 14 days. A load indicator, not the exact flight
  path the team took.
- **Time-zone shift** — hours of clock change between games,
  daylight-saving included. Eastward shifts are the hard ones.
- **Density** — games crammed into 7/14-day windows, back-to-backs,
  3-games-in-4-days and 4-in-6 flags.
- **Altitude** — arena elevation. Denver is the league's one true
  high-altitude stop.
- **Results** — final scores (`W 112-104`), margin, win/loss for
  games already played.
- **Honest blanks** — where a number can't be known (a season
  opener's rest, an unplayed game's score), you get `null` with a
  reason, never a made-up value.

Every response also tells you where the data came from and which
version produced it, so results are reproducible.

## Who is this for?

- **Performance and coaching staff** planning recovery around a
  stretch of games.
- **Analysts and modellers** who want clean schedule features
  without rebuilding them (just leave the score columns out of
  pre-game models!).
- **Fans and writers** who want evidence behind "this road trip is
  brutal."
- **Builders** — dashboards, apps and bots can consume the API
  directly instead of scraping schedules themselves.

## The bigger picture

This API is one part of a small open-source suite by
[Jose Fernandez](https://github.com/josedv82), VP Performance &
Technology at Blue Crow Sports Group and formerly Head of Sport
Science for the Houston Astros:

- **[airball](https://github.com/josedv82/airball)** — the R package
  that does the maths. If you work in R and want the raw tables
  (every team, every game, back to 1946), start there.
- **airball_api** (this repo) — the same metrics over the web, for
  everyone else.
- Dashboards and models built on top consume these two, so the
  definitions stay consistent everywhere.

Data comes from public sources via the
[SportsDataverse hoopR](https://hoopr.sportsdataverse.org/) package,
with an NBA CDN option in airball itself. Schedule/load only — this
API deliberately does not predict winners.

## Run your own copy

```bash
docker build -t airball-api .
docker run --rm -p 8000:8000 airball-api
curl http://localhost:8000/v1/health
```

## Questions, ideas, bugs

Open an issue on
[GitHub](https://github.com/josedv82/airball_api/issues). If a
number looks wrong, include the link you called — every response
carries a request id that helps track it down.

## Licence

MIT. The metrics are estimations and might not match teams' actual
travel plans.
