# airball_api

NBA travel, rest, schedule density and injury reports as JSON. No key, no
sign-up. The numbers come from the R package
[airball](https://github.com/josedv82/airball).

```
https://airball-api.onrender.com
```

It runs on a free server that falls asleep when nobody uses it, so the first
request can take up to a minute. After that it's quick.

## What do Denver's next 14 days look like?

```sh
curl "https://airball-api.onrender.com/v1/teams/DEN/road-trip/glance?from=2026-12-25"
```

```json
{
  "team": "DEN",
  "window": { "start_date": "2026-12-25", "end_date": "2027-01-07", "days": 14 },
  "summary": {
    "games_count": 8,
    "home_games": 5,
    "away_games": 3,
    "back_to_backs_count": 2,
    "total_travel_km": 6508.5,
    "net_tz_shift_hours": 3,
    "min_rest_days": 0
  },
  "pinch_points": [
    { "game_date_local": "2026-12-28", "detail": "Second night of a back-to-back." },
    { "game_date_local": "2027-01-03", "detail": "Second night of a back-to-back." },
    { "game_date_local": "2026-12-28", "detail": "Third game in four nights." }
  ],
  "next_game": {
    "opponent": "GSW",
    "game_date_local": "2026-12-25",
    "venue_city": "San Francisco",
    "rest_days_calendar": 1,
    "travel_distance_km": 556
  }
}
```

This one is shortened. The full answers have more fields and sit inside `data`
(for injuries, `data.teams`).

## Who is out?

```sh
curl "https://airball-api.onrender.com/v1/injuries/current?team=GSW"
```

```json
{
  "date": "2026-12-25",
  "team": "GSW",
  "opponent": "DEN",
  "is_home": true,
  "filed": true,
  "report_time": "2026-12-26T04:45:00Z",
  "source": "live",
  "players": [
    {
      "player_id": "1629001",
      "player": "De'Anthony Melton",
      "status": "Out",
      "reason": "Left Knee Injury Management",
      "type": "injury",
      "out_since": "2026-12-16",
      "missed_before": 5
    },
    {
      "player_id": "201939",
      "player": "Stephen Curry",
      "status": "Available",
      "reason": "Right Elbow Injury Management",
      "type": "injury",
      "out_since": null,
      "missed_before": null
    }
  ],
  "next_game": false,
  "not_filed_yet": "2026-12-27"
}
```

Two of the six players. This is the NBA's official report. A new one comes out
every 15 minutes and the API looks for it. If `filed` is `false`, the team has
not sent its list yet: unknown, not nobody out.

## Every game, in Python

```python
import pandas as pd, requests

url = "https://airball-api.onrender.com/v1/schedule?season=2026"
games = pd.DataFrame(requests.get(url, timeout=120).json()["data"]["games"])

games[(games.team == "DEN") & (games.game_date_local >= "2026-12-21")].head(6)
```

All 49 columns. Scroll the table sideways.

<table>
<tr><th nowrap>game_id</th><th nowrap>game_id_nba</th><th nowrap>game_id_espn</th><th nowrap>season</th><th nowrap>season_label</th><th nowrap>season_phase</th><th nowrap>tipoff_utc</th><th nowrap>game_date_local</th><th nowrap>team</th><th nowrap>team_name</th><th nowrap>opponent</th><th nowrap>opponent_name</th><th nowrap>is_home</th><th nowrap>is_neutral_site</th><th nowrap>venue_name</th><th nowrap>venue_city</th><th nowrap>venue_lat</th><th nowrap>venue_lon</th><th nowrap>venue_tz</th><th nowrap>score_for</th><th nowrap>score_against</th><th nowrap>margin</th><th nowrap>result</th><th nowrap>opponent_rest_days</th><th nowrap>rest_days_calendar</th><th nowrap>hours_since_prev_tipoff</th><th nowrap>is_back_to_back</th><th nowrap>travel_distance_km</th><th nowrap>travel_distance_mi</th><th nowrap>tz_offset_change_hours</th><th nowrap>tz_direction</th><th nowrap>rest_advantage_days</th><th nowrap>rest_advantage_hours</th><th nowrap>travel_advantage_km</th><th nowrap>tz_advantage_hours</th><th nowrap>games_in_prev_7d_incl</th><th nowrap>games_in_prev_14d_incl</th><th nowrap>games_in_next_7d_incl</th><th nowrap>games_in_next_14d_incl</th><th nowrap>back_to_backs_in_prev_14d</th><th nowrap>cumulative_travel_km_7d</th><th nowrap>cumulative_travel_km_14d</th><th nowrap>is_three_in_four</th><th nowrap>is_four_in_six</th><th nowrap>venue_elevation_m</th><th nowrap>elevation_change_m</th><th nowrap>is_high_altitude_venue</th><th nowrap>model</th><th nowrap>feature_null_reasons</th></tr>
<tr><td nowrap>401910168</td><td nowrap>None</td><td nowrap>401910168</td><td nowrap align="right">2026</td><td nowrap>2026-27</td><td nowrap>regular</td><td nowrap>2026-12-22T03:30:00Z</td><td nowrap>2026-12-21</td><td nowrap>DEN</td><td nowrap>Denver Nuggets</td><td nowrap>LAC</td><td nowrap>LA Clippers</td><td nowrap>False</td><td nowrap>False</td><td nowrap>Intuit Dome</td><td nowrap>Inglewood</td><td nowrap align="right">33.945</td><td nowrap align="right">-118.343</td><td nowrap>America/Los_Angeles</td><td nowrap align="right">126</td><td nowrap align="right">88</td><td nowrap align="right">38</td><td nowrap>W</td><td nowrap align="right">0</td><td nowrap align="right">1</td><td nowrap align="right">49.5</td><td nowrap align="right">False</td><td nowrap align="right">1348.7</td><td nowrap align="right">838</td><td nowrap align="right">-1</td><td nowrap>west</td><td nowrap align="right">1</td><td nowrap align="right">25</td><td nowrap align="right">-1348.7</td><td nowrap align="right">-1</td><td nowrap align="right">4</td><td nowrap align="right">6</td><td nowrap align="right">4</td><td nowrap align="right">8</td><td nowrap align="right">0</td><td nowrap align="right">3945.6</td><td nowrap align="right">6427.8</td><td nowrap>False</td><td nowrap>False</td><td nowrap align="right">38</td><td nowrap align="right">-1571</td><td nowrap>False</td><td nowrap>None</td><td nowrap>None</td></tr>
<tr><td nowrap>401910184</td><td nowrap>None</td><td nowrap>401910184</td><td nowrap align="right">2026</td><td nowrap>2026-27</td><td nowrap>regular</td><td nowrap>2026-12-24T03:00:00Z</td><td nowrap>2026-12-23</td><td nowrap>DEN</td><td nowrap>Denver Nuggets</td><td nowrap>LAL</td><td nowrap>Los Angeles Lakers</td><td nowrap>False</td><td nowrap>False</td><td nowrap>Crypto.com Arena</td><td nowrap>Los Angeles</td><td nowrap align="right">34.043</td><td nowrap align="right">-118.2673</td><td nowrap>America/Los_Angeles</td><td nowrap align="right">132</td><td nowrap align="right">110</td><td nowrap align="right">22</td><td nowrap>W</td><td nowrap align="right">1</td><td nowrap align="right">1</td><td nowrap align="right">47.5</td><td nowrap align="right">False</td><td nowrap align="right">12.9</td><td nowrap align="right">8</td><td nowrap align="right">0</td><td nowrap>none</td><td nowrap align="right">0</td><td nowrap align="right">-0.5</td><td nowrap align="right">-12.9</td><td nowrap align="right">0</td><td nowrap align="right">4</td><td nowrap align="right">7</td><td nowrap align="right">4</td><td nowrap align="right">8</td><td nowrap align="right">0</td><td nowrap align="right">2938.4</td><td nowrap align="right">6440.7</td><td nowrap>False</td><td nowrap>False</td><td nowrap align="right">71</td><td nowrap align="right">33</td><td nowrap>False</td><td nowrap>None</td><td nowrap>None</td></tr>
<tr><td nowrap>401909101</td><td nowrap>None</td><td nowrap>401909101</td><td nowrap align="right">2026</td><td nowrap>2026-27</td><td nowrap>regular</td><td nowrap>2026-12-26T03:30:00Z</td><td nowrap>2026-12-25</td><td nowrap>DEN</td><td nowrap>Denver Nuggets</td><td nowrap>GSW</td><td nowrap>Golden State Warriors</td><td nowrap>False</td><td nowrap>False</td><td nowrap>Chase Center</td><td nowrap>San Francisco</td><td nowrap align="right">37.768</td><td nowrap align="right">-122.3877</td><td nowrap>America/Los_Angeles</td><td nowrap align="right">NaN</td><td nowrap align="right">NaN</td><td nowrap align="right">NaN</td><td nowrap>NaN</td><td nowrap align="right">1</td><td nowrap align="right">1</td><td nowrap align="right">48.5</td><td nowrap align="right">False</td><td nowrap align="right">556</td><td nowrap align="right">345</td><td nowrap align="right">0</td><td nowrap>none</td><td nowrap align="right">0</td><td nowrap align="right">0.5</td><td nowrap align="right">3.8</td><td nowrap align="right">0</td><td nowrap align="right">4</td><td nowrap align="right">7</td><td nowrap align="right">4</td><td nowrap align="right">8</td><td nowrap align="right">0</td><td nowrap align="right">1917.6</td><td nowrap align="right">5476.2</td><td nowrap>False</td><td nowrap>False</td><td nowrap align="right">5</td><td nowrap align="right">-66</td><td nowrap>False</td><td nowrap>None</td><td nowrap>None</td></tr>
<tr><td nowrap>401910203</td><td nowrap>None</td><td nowrap>401910203</td><td nowrap align="right">2026</td><td nowrap>2026-27</td><td nowrap>regular</td><td nowrap>2026-12-28T01:00:00Z</td><td nowrap>2026-12-27</td><td nowrap>DEN</td><td nowrap>Denver Nuggets</td><td nowrap>IND</td><td nowrap>Indiana Pacers</td><td nowrap>True</td><td nowrap>False</td><td nowrap>Ball Arena</td><td nowrap>Denver</td><td nowrap align="right">39.7487</td><td nowrap align="right">-105.0077</td><td nowrap>America/Denver</td><td nowrap align="right">NaN</td><td nowrap align="right">NaN</td><td nowrap align="right">NaN</td><td nowrap>NaN</td><td nowrap align="right">0</td><td nowrap align="right">1</td><td nowrap align="right">45.5</td><td nowrap align="right">False</td><td nowrap align="right">1520.5</td><td nowrap align="right">945</td><td nowrap align="right">1</td><td nowrap>east</td><td nowrap align="right">1</td><td nowrap align="right">18.5</td><td nowrap align="right">-924.9</td><td nowrap align="right">-1</td><td nowrap align="right">4</td><td nowrap align="right">7</td><td nowrap align="right">4</td><td nowrap align="right">8</td><td nowrap align="right">0</td><td nowrap align="right">3438.2</td><td nowrap align="right">6035</td><td nowrap>False</td><td nowrap>False</td><td nowrap align="right">1609</td><td nowrap align="right">1604</td><td nowrap>True</td><td nowrap>None</td><td nowrap>None</td></tr>
<tr><td nowrap>401910210</td><td nowrap>None</td><td nowrap>401910210</td><td nowrap align="right">2026</td><td nowrap>2026-27</td><td nowrap>regular</td><td nowrap>2026-12-29T03:30:00Z</td><td nowrap>2026-12-28</td><td nowrap>DEN</td><td nowrap>Denver Nuggets</td><td nowrap>MIN</td><td nowrap>Minnesota Timberwolves</td><td nowrap>True</td><td nowrap>False</td><td nowrap>Ball Arena</td><td nowrap>Denver</td><td nowrap align="right">39.7487</td><td nowrap align="right">-105.0077</td><td nowrap>America/Denver</td><td nowrap align="right">NaN</td><td nowrap align="right">NaN</td><td nowrap align="right">NaN</td><td nowrap>NaN</td><td nowrap align="right">0</td><td nowrap align="right">0</td><td nowrap align="right">26.5</td><td nowrap align="right">True</td><td nowrap align="right">0</td><td nowrap align="right">0</td><td nowrap align="right">0</td><td nowrap>none</td><td nowrap align="right">0</td><td nowrap align="right">0.5</td><td nowrap align="right">1520.5</td><td nowrap align="right">1</td><td nowrap align="right">4</td><td nowrap align="right">8</td><td nowrap align="right">4</td><td nowrap align="right">7</td><td nowrap align="right">1</td><td nowrap align="right">2089.5</td><td nowrap align="right">6035</td><td nowrap>True</td><td nowrap>True</td><td nowrap align="right">1609</td><td nowrap align="right">0</td><td nowrap>True</td><td nowrap>None</td><td nowrap>None</td></tr>
<tr><td nowrap>401910230</td><td nowrap>None</td><td nowrap>401910230</td><td nowrap align="right">2026</td><td nowrap>2026-27</td><td nowrap>regular</td><td nowrap>2026-12-31T21:00:00Z</td><td nowrap>2026-12-31</td><td nowrap>DEN</td><td nowrap>Denver Nuggets</td><td nowrap>MIN</td><td nowrap>Minnesota Timberwolves</td><td nowrap>False</td><td nowrap>False</td><td nowrap>Target Center</td><td nowrap>Minneapolis</td><td nowrap align="right">44.9795</td><td nowrap align="right">-93.276</td><td nowrap>America/Chicago</td><td nowrap align="right">NaN</td><td nowrap align="right">NaN</td><td nowrap align="right">NaN</td><td nowrap>NaN</td><td nowrap align="right">2</td><td nowrap align="right">2</td><td nowrap align="right">65.5</td><td nowrap align="right">False</td><td nowrap align="right">1124.1</td><td nowrap align="right">698</td><td nowrap align="right">1</td><td nowrap>east</td><td nowrap align="right">0</td><td nowrap align="right">0</td><td nowrap align="right">0</td><td nowrap align="right">0</td><td nowrap align="right">4</td><td nowrap align="right">7</td><td nowrap align="right">4</td><td nowrap align="right">8</td><td nowrap align="right">1</td><td nowrap align="right">3200.7</td><td nowrap align="right">4562.3</td><td nowrap>False</td><td nowrap>False</td><td nowrap align="right">264</td><td nowrap align="right">-1345</td><td nowrap>False</td><td nowrap>None</td><td nowrap>None</td></tr>
</table>

And a chart from the same table:

```python
tired = games[(games.is_back_to_back == True) & (games.opponent_rest_days > 0)]
ax = tired.team.value_counts().plot.bar(
    figsize=(10, 3.5), color="#a83a26", width=0.8, xlabel="",
    title="2026-27: nights on a back-to-back against a rested team")
ax.figure.savefig("tired-nights.png", bbox_inches="tight")
```

<p><img src="docs/images/tired-nights.png" width="800" alt="Bar chart. Brooklyn, Boston, Dallas and Toronto have 14 nights on a back-to-back against a rested team, Minnesota, Oklahoma City and Memphis have 7." /></p>

## All the routes

**Schedule**

- [`/v1/schedule?season=2026`](https://airball-api.onrender.com/v1/schedule?season=2026)<br>Every game, every team: score, rest, travel, time zones, density
- [`/v1/schedule/density`](https://airball-api.onrender.com/v1/schedule/density)<br>Back-to-backs, 3 in 4, 4 in 5, 5 in 7
- [`/v1/teams/DEN/road-trip`](https://airball-api.onrender.com/v1/teams/DEN/road-trip)<br>The next 14 days, game by game and trip by trip
- [`/v1/teams/DEN/road-trip/glance`](https://airball-api.onrender.com/v1/teams/DEN/road-trip/glance)<br>The same, short
- [`/v1/teams/DEN/travel`](https://airball-api.onrender.com/v1/teams/DEN/travel)<br>Travel over the whole season

**Who is out**

- [`/v1/injuries/current`](https://airball-api.onrender.com/v1/injuries/current)<br>Who is out now, all teams
- [`/v1/injuries?season=2026&team=DEN`](https://airball-api.onrender.com/v1/injuries?season=2026&team=DEN)<br>The report for each game, back to December 2018

**Players**

- [`/v1/teams/DEN/players`](https://airball-api.onrender.com/v1/teams/DEN/players)<br>Who has played this season, with their ids
- [`/v1/teams/DEN/players/road-trip`](https://airball-api.onrender.com/v1/teams/DEN/players/road-trip)<br>Games, minutes, rest and travel for each player
- [`/v1/teams/DEN/players/203999/road-trip`](https://airball-api.onrender.com/v1/teams/DEN/players/203999/road-trip)<br>The same for one player
- [`/v1/players/game-logs?season=2026&team=DEN`](https://airball-api.onrender.com/v1/players/game-logs?season=2026&team=DEN)<br>Box scores with rest days

**The rest**

- [`/v1/features`](https://airball-api.onrender.com/v1/features)<br>What every number means, with its unit
- [`/v1/health`](https://airball-api.onrender.com/v1/health)<br>Is it awake, and which version

`season` is the year it starts, from 2018. The road trip routes take `from`
(a date) and `days` (7 to 31). More detail in [docs/routes.md](docs/routes.md).

## Reading the numbers

- Unknown is `null`, never 0.
- Rest is days off. A back-to-back is 0.
- A rest advantage above 0 means the team is fresher than its opponent.
- Travel is a straight line from arena to arena. Nobody outside the team knows
  the real flight.

## Run your own

```sh
docker build -t airball-api .
docker run --rm -p 8000:8000 airball-api
curl http://localhost:8000/v1/health
```

To stop a free server from falling asleep, see
[docs/keep-alive.md](docs/keep-alive.md).

## Built on this API

- [NBA Schedule Density](https://josedv82.github.io/NBA-Game-Density-App/web/)
  ([code](https://github.com/josedv82/NBA-Game-Density-App)), the app
- [The version for Meta Ray-Ban Display](https://github.com/josedv82/nba_schedule_meta_display)
- [The win chance model](https://github.com/josedv82/NBA_Schedule_XGBoost_Classifier)

A number looks wrong? Open an
[issue](https://github.com/josedv82/airball_api/issues) with the address you
called and the `request_id` in the answer.

Schedule and player data come from
[hoopR](https://hoopr.sportsdataverse.org/). MIT licence.
