# airball_api

NBA schedule, travel and rest metrics over HTTP.

This is the API for [airball](https://github.com/josedv82/airball),
the R package I use to compute schedule and travel load: distance
flown arena to arena, time-zone shift, rest days, rest advantage
against tonight's opponent, game density, altitude. airball does
the calculations; this repo serves the results so dashboards, apps
or anyone curious can use them without running R.

Live at **https://airball-api.onrender.com**. No sign-up or key.
It runs on a free instance that sleeps when idle, so the first
request can take up to a minute.

## Using it

Open a link in a browser, or call it from code. Responses are JSON.

- `/v1/health` — is it up, and which versions are serving.
  [Try it](https://airball-api.onrender.com/v1/health)
- `/v1/teams/LAL/road-trip` — a team's next stretch: games,
  travel legs, rest, density, pinch points. Swap `LAL` for any
  team code. `?days=7` changes the window (default 14),
  `?from=2027-01-05` sets the start date.
  [Try it](https://airball-api.onrender.com/v1/teams/LAL/road-trip)
- `/v1/teams/LAL/road-trip/glance` — the short version: headline
  totals, next game, three toughest pinch points.
  [Try it](https://airball-api.onrender.com/v1/teams/LAL/road-trip/glance)
- `/v1/teams/LAL/travel` — season travel summary for one team.
  [Try it](https://airball-api.onrender.com/v1/teams/LAL/travel)
- `/v1/schedule/density` — density table for all teams.
  [Try it](https://airball-api.onrender.com/v1/schedule/density)
- `/v1/features` — the dictionary: every metric's name, unit and
  definition. Start here if a number is unclear.
  [Try it](https://airball-api.onrender.com/v1/features)

Older unversioned routes still work: `/nba_travel`,
`/nba_player_travel`, `/nba_density`, `/nba_injuries`,
`/nba_travel_plot`. They run on the same current calculations.

## Reading the numbers

A few definitions that matter:

- **Rest** is calendar days off. Back-to-back is 0. A season
  opener has no previous game, so rest is `null` with a reason —
  not a made-up number. Same rule everywhere: unknown is `null`,
  never zero-filled.
- **Rest advantage** compares your rest with tonight's opponent.
  Positive means you are fresher. Travel and time-zone advantage
  work the same way.
- **Travel** is great-circle distance between arenas. It is a load
  proxy, not the team's actual flight routing, and it does not
  assume a return home unless the gap is long enough to model one.
- **Time-zone shift** is signed hours, evaluated at each tip-off,
  so daylight-saving changes do not distort it.
- **Density** counts games in 7/14-day windows, back-to-backs,
  3-in-4 and 4-in-6. Cumulative travel is only reported when the
  full window can be computed.
- **Altitude** is arena elevation. Denver is the only home venue
  above the 1,500 m flag.
- **Scores** are included for played games (`W 112-104`, margin).
  They are outcome columns: leave them out of any pre-game model.

Every response includes provenance — data source, versions,
request id — so a result can be traced back to what produced it.

Schedule and load only. This does not predict winners, and it is
not a substitute for knowing the actual travel plan, sleep, or
anything else that happens inside a team. It describes the demand
the schedule creates. What you do with that is your job.

## Where it fits

Part of a small open-source suite I maintain:

- [airball](https://github.com/josedv82/airball) — the engine.
  R package; raw tables for every team and game if you want to do
  your own analysis.
- **airball_api** (this repo) — the delivery layer.
- Dashboards and models on top consume these two, so definitions
  stay consistent instead of being re-derived in each project.

Data via [hoopR](https://hoopr.sportsdataverse.org/)
(SportsDataverse), with an NBA CDN option inside airball.

I am VP, Performance and Technology at Blue Crow Sports Group,
previously Head of Sport Science for the Houston Astros. I do not
work in the NBA; this is public portfolio work on performance
systems, data and processes.

## Run your own

```bash
docker build -t airball-api .
docker run --rm -p 8000:8000 airball-api
curl http://localhost:8000/v1/health
```

## Issues

Open one on [GitHub](https://github.com/josedv82/airball_api/issues).
If a number looks wrong, include the URL you called and the
request id from the response.

MIT licence. Metrics are estimations and may not match teams'
actual travel plans.
