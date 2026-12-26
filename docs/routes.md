# The routes in detail

The short list is in the [README](../README.md). This page has the things you
may trip over. For what each number means, call
[`/v1/features`](https://airball-api.onrender.com/v1/features).

## Schedule

`/v1/schedule?season=2026&team=DEN`

One row per team and game. Without `team` you get all 30. Without `season` you
get the current one. It has the score, the team's rest and the opponent's,
travel, time zones, density and the arena with its coordinates.

- The first game of the season has no rest days (`null`), because there was no
  game before it.
- Games are where they were really played: Austin, Manchester and the other
  games abroad, the 2019-20 bubble, and Toronto's 2020-21 home games in Tampa.
- `season_phase` is `regular`, `playoffs`, `play_in` or `cup_final`. The Cup
  final and the play-in count for rest and travel, not for the standings.
  All-Star games are not in the data.
- Travel assumes the team flew straight from one arena to the next, unless the
  gap is so long that they surely went home.
- Time zones are worked out at tip-off, so summer time is right.
- `cumulative_travel_km_7d` and `_14d` are `null` when part of the window is
  missing.
- High altitude means 1,500 m and up. Only Denver, among the home arenas.

## The next days of a team

`/v1/teams/DEN/road-trip?from=2027-01-05&days=7`

Games, trips, rest, density and pinch points. `from` is today if you leave it
out, `days` goes from 7 to 31 and is 14 by default. `/glance` at the end gives
the totals, the next game and the three hardest spots.

## Players

`/v1/teams/DEN/players` lists everyone who has played for the team this season,
most recent first. The ids there are the ones the next route takes.

`/v1/teams/DEN/players/road-trip` has the whole roster for the same window:
games, minutes, rest and travel, most minutes first.
`/v1/teams/DEN/players/<player_id>/road-trip` has one player.

- `logs_through` says how far the game logs go. Later games are unknown, not
  games he missed.
- If a player sat a game out, he probably travelled anyway. His travel is then
  too low. The rest between his games is safe to use.
- Each player has an `injuries` list for the window.
  `data.injuries.not_on_roster_yet` has the players who are out and have not
  played for the team this season.
- If the injury report cannot be read, `coverage.available` is `false` and the
  lists are empty. That means unknown.

## Who is out

`/v1/injuries/current` has the newest game each team has sent its report for:
status, reason, type, since when the player is out and how many games he has
missed. If `next_game` is `false`, the team has not sent the list for its next
game, so you see the one from its last game.

`/v1/injuries?season=2026&team=DEN` has the report for each game, back to
December 2018. Add `&date=2026-12-23` for one night. It is always the last
version before the game, not what the team said that morning. Every day the
build checks it against the box scores: a player listed out cannot have
played.

## Where the answers come from

Past games don't change, so the seasons from 2018-19 are saved in
`data/cache/`. GitHub Actions rebuilds the current season twice a day.
`meta.source_snapshot_id` in the answer says when. If a file is missing or too
old, the API asks the source directly. `scripts/build_cache.R` rebuilds any
season.

## Old routes

`/nba_travel`, `/nba_player_travel`, `/nba_density` and `/nba_injuries` still
work. `/nba_travel_plot?team=Denver%20Nuggets` draws the flight map; it needs
the full team name.
