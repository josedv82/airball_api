# airball_api

The airball (my R package) numbers, over HTTP, for those who may prefer a normal API over using R.

[airball](https://github.com/josedv82/airball) is my R package for
schedule load: how far a team flew, how many time zones they crossed,
how much rest they got, how that compares to today's opponent, etc
Useful numbers, but only if you run R. This repo serves them as JSON
so a dashboard, an app, or just a curious person with a browser can explore and build on top of this.

This is live at https://airball-api.onrender.com. No key, no sign-up. Just a
warning: it runs on a free instance that goes to sleep when nobody's
using it, so the first request can take up to a minute. After that
it's quicker.

If you want to see what the data looks like as an actual report,
that's [NBA Schedule Density](https://josedv82.github.io/NBA-Game-Density-App/web/)
([repo](https://github.com/josedv82/NBA-Game-Density-App)), including
Team, Next stretch, Tired and Fresh tags, Schedule luck and
Players, Just back. It reads from this API.

## Try it

Click a link, or call it from code. Everything comes back as JSON.

- [`/v1/health`](https://airball-api.onrender.com/v1/health) — is it
  awake, and what versions are running.
- [`/v1/ping`](https://airball-api.onrender.com/v1/ping) — just
  `{"status":"ok"}`. The cheapest route here; it exists so a cron
  can keep the free instance awake (see below).
- [`/v1/teams/LAL/road-trip`](https://airball-api.onrender.com/v1/teams/LAL/road-trip)
  — a team's next stretch: games, legs, rest, density, pinch points.
  Swap `LAL` for any team code. `?days=7` changes the window
  (default 14), `?from=2027-01-05` sets the start date.
- [`/v1/teams/LAL/road-trip/glance`](https://airball-api.onrender.com/v1/teams/LAL/road-trip/glance)
  — the short version. Headline totals, next game, the three
  toughest spots.
- [`/v1/teams/LAL/players`](https://airball-api.onrender.com/v1/teams/LAL/players)
  — everyone who has appeared for the team this season, most recent
  first. The ids here are what the next route takes.
- [`/v1/teams/LAL/players/road-trip`](https://airball-api.onrender.com/v1/teams/LAL/players/road-trip)
  — the whole roster at once for a window: games, minutes, rest
  and travel per player, sorted by minutes in the window. Same
  `?from=` and `?days=` as the team route. Games after the logs
  run out are unknown, not games sat, and the response says how
  far the logs go (`logs_through`). Each player also carries an
  `injuries` list for the window, from the same report as the two
  routes below. `data.injuries.not_on_roster_yet` has the players
  who are out and have not played for the team this season. If the
  report cannot be read, `coverage.available` is false and the
  lists are empty. Empty means unknown there, not nobody hurt.
- `/v1/teams/LAL/players/<player_id>/road-trip` — one player's
  window: games played against team games, minutes, rest between
  appearances, and travel between venues where he actually played.
  Same `?from=` and `?days=` as the team route. One warning that
  matters: sitting a game does not mean he stayed home. Players
  usually travel when inactive, so player travel understates it for
  anyone who sat games mid-trip. The rest-between-appearances
  comparison is the safe one.
- [`/v1/teams/LAL/travel`](https://airball-api.onrender.com/v1/teams/LAL/travel)
  — season travel summary for one team.
- [`/v1/schedule?season=2026`](https://airball-api.onrender.com/v1/schedule?season=2026)
  — the full season, every team, one row per team-game: scores,
  rest (yours and the opponent's), travel, time zones, density,
  venue coordinates. `season` is the start year (2026 = 2026-27)
  and defaults to the current season; `&team=LAL` narrows it to
  one team.
- [`/v1/players/game-logs?season=2026&team=DEN`](https://airball-api.onrender.com/v1/players/game-logs?season=2026&team=DEN)
  — player game logs for the season: one row per appearance with
  minutes, the full box-score line and rest since his previous
  appearance. Drop `&team=` for every team.
- [`/v1/injuries/current`](https://airball-api.onrender.com/v1/injuries/current)
  — who is out now, every team, from the NBA's official injury
  report. The NBA publishes a new one every 15 minutes and this
  route looks for it, so on a game day it is up to date. For each
  team it has the newest game the team has filed for: status,
  reason, type, since when the player is out and how many games he
  has missed. `next_game: false` means the team has not filed for
  its next game yet, so you get the list of the last one.
  `?team=DEN` narrows it to one team.
- [`/v1/injuries?season=2026&team=DEN`](https://airball-api.onrender.com/v1/injuries?season=2026&team=DEN)
  — the same report game by game, back to December 2018. Always the
  last version before the game was played. `&date=2026-12-23` gives
  one night. `filed: false` means the team never sent its report,
  which is not the same as nobody being out.
- [`/v1/schedule/density`](https://airball-api.onrender.com/v1/schedule/density)
  — density table, all teams.
- [`/v1/features`](https://airball-api.onrender.com/v1/features) —
  every metric defined: name, unit, what it means. Start here if a
  number doesn't make sense.

The old unversioned routes still work too (`/nba_travel`,
`/nba_player_travel`, `/nba_density`, `/nba_injuries`,
`/nba_travel_plot`). Same calculations underneath.

## Reading the numbers

The definitions matter more than the endpoints, so:

- Rest is calendar days off. Back-to-back is 0. A season opener has
  no previous game, so rest comes back `null` for that game.
  That's the rule everywhere here: unknown is `null`, never quietly
  turned into zero.
- Rest advantage is your rest minus tonight's opponent's rest.
  Positive means you're fresher. Travel and time-zone advantage work
  the same way.
- Travel is straight-line distance between arenas. It's a load
  proxy. It is not the flight the team actually took, and it doesn't
  assume they went home between games unless the gap is long enough
  that they almost certainly did (you can adjust this gap on your query in the R package)
- Time-zone shift is signed hours, worked out at each tip-off, so
  daylight saving doesn't mess it up.
- Density counts games in 7 and 14 day windows, back-to-backs,
  3-in-4, 4-in-6. Cumulative travel only shows up when the whole
  window can actually be computed.
- Altitude is arena elevation. Denver is the only home venue above
  the 1,500 m flag. Salt Lake City is close but under.
- Out means out. The injury lists come from the last version of the
  report for each game, not from what a team said that morning.
  Every day the build checks them against the box scores: a player
  listed out cannot have played.
- Scores are in there for games already played (`W 112-104`, margin).
- Venue, city and date are the real ones: Austin and Manchester
  showcase games, international games, the 2019-20 bubble in Lake
  Buena Vista and Toronto's 2020-21 home games in Tampa all carry
  their actual arena, coordinates and local date. The NBA Cup
  championship game is `season_phase: "cup_final"` (it does not
  count in the regular-season standings); play-in games are
  `season_phase: "play_in"`, fetched from ESPN's scoreboard because
  the hoopR loader omits them, and count for rest and travel only;
  All-Star weekend games are not in the tables.

The obvious caveat: this is schedule load only. It doesn't know
the actual flight plan, who slept badly, or anything else that
happens inside a team. It describes the demand the schedule creates, only.

## Where it fits

The repos that I keep in sync:

- [airball](https://github.com/josedv82/airball) — the engine. Raw
  tables, every team, every game, if you want to do your own thing.
- airball_api — this repo. The same numbers over HTTP.
- [NBA Schedule Density](https://josedv82.github.io/NBA-Game-Density-App/web/)
  ([repo](https://github.com/josedv82/NBA-Game-Density-App)) — the one
  app that reads this API: density, next stretch, Schedule luck,
  Just back and win chance.
- [NBA Schedule XGBoost Classifier](https://github.com/josedv82/NBA_Schedule_XGBoost_Classifier)
  — the win-chance model behind the app.

Jose Fernandez on X: [@the_hidden_game](https://x.com/the_hidden_game).

Schedule data comes via [hoopR](https://hoopr.sportsdataverse.org/)
from the SportsDataverse developers.

## Run your own

```bash
docker build -t airball-api .
docker run --rm -p 8000:8000 airball-api
curl http://localhost:8000/v1/health
```

## Something wrong?

Open an [issue](https://github.com/josedv82/airball_api/issues).
If a number looks wrong, include the URL you called and the request
id from the response.

MIT licence.

## Cached seasons

Past games do not change, so season tables (schedule features,
player logs, injury reports, 2018-19 onward) are precomputed into
`data/cache/` and the API reads those files first. A GitHub Actions
job rebuilds the current season twice a day; the snapshot id in each
response names the cache generation date, so you can see how fresh
the data is. If a cache file is missing or stale, the API falls
back to fetching live. `scripts/build_cache.R` rebuilds any season.

## Keeping it awake

Free Render instances spin down after 15 minutes without
traffic, which is where that slow first request comes from.
The fix that costs nothing is an external cron pinging
`/v1/ping` every 10 minutes. One always-awake service uses
720–744 of the workspace's 750 free instance hours a month,
so this only works while it is the only free web service in
the workspace. Setup (GitHub Actions or cron-job.org), the
exact workflow file to paste, and the caveats are in
[docs/keep-alive.md](docs/keep-alive.md).
