<!-- Verified against the actual repo 2026-12-12 (see audits/).
     /v1 implemented locally 2026-12-12 in plumber.R + R/v1.R, NOT
     deployed and NOT pushed. R code not executed in the build
     environment (no R available); contract tests + smoke script are
     the first-run verification. Live CDN fetch unverified. -->

# airball_api

**HTTP API for NBA schedule, travel and density metrics — the delivery layer
of the NBA Schedule Intelligence suite.**

airball_api exposes [airball](https://github.com/josedv82/airball) features
over HTTP so dashboards and thin clients (including the Meta Display app)
don't each reimplement schedule logic. Feature definitions, units and
missing-value rules are airball's; see its feature dictionary.
<!-- TODO: link feature dictionary once published. -->

**Status:** experimental. `/v1` implemented locally, not yet deployed [VERIFY]. `/v1` routes are versioned;
breaking changes will ship as `/v2`, never silently inside `/v1`.

## Quick start (local, Docker)

```bash
# Verified 2026-12-12 against Dockerfile: EXPOSE 8000, $PORT honoured.
docker build -t airball-api .
docker run --rm -p 8000:8000 airball-api
curl http://localhost:8000/v1/health
```

## Endpoints (/v1, implemented locally)

| Route | Purpose |
|---|---|
| `GET /v1/health` | Liveness + versions (api, airball, data last-verified) |
| `GET /v1/teams/{team}/road-trip?from=YYYY-MM-DD&days=14` | Next stretch: games, travel legs, rest, density |
| `GET /v1/teams/{team}/road-trip/glance?from=YYYY-MM-DD&days=14` | Meta Display glance (§5.3): strict projection — summary counts/totals, top-3 pinch points, next game |
| `GET /v1/teams/{team}/travel?season=YYYY-YY` | Season travel summary |
| `GET /v1/schedule/density?season=YYYY-YY` | Density table, all teams |
| `GET /v1/features` | Feature dictionary (names, units, definitions, versions) |

Legacy unversioned routes (`/`, `/nba_travel`, `/nba_player_travel`,
`/nba_density`, `/nba_injuries`, `/nba_travel_plot`) are preserved as thin
wrappers. **Freeze decision needed:** deploying this image upgrades legacy
semantics to airball >= 1.1.0 (Rest definition, NA sentinels, defaults);
freeze legacy on the current Render image or accept the upgrade explicitly.
[VERIFY] exact legacy parameter names against the deployed plumber.R.

### Example request

```bash
curl "http://localhost:8000/v1/teams/LAL/road-trip?from=2026-12-15&days=14"
```

### Example response (illustrative shape — values invented for format only)

```json
{
  "data": {
    "team": "LAL",
    "from": "2026-12-15",
    "days": 14,
    "games": [
      {
        "date": "2026-12-16",
        "opponent": "DEN",
        "home": false,
        "rest_days": 1,
        "rest_advantage": 0,
        "travel_miles_from_prev": 862,
        "time_zones_crossed": 1,
        "back_to_back": false,
        "games_in_7d": 3,
        "games_in_14d": 6
      }
    ],
    "totals": { "travel_miles": 4210, "time_zones_crossed": 5, "back_to_backs": 1 }
  },
  "meta": {
    "api_version": "v1",
    "airball_version": "1.1.0",
    "feature_dictionary_version": "1",
    "data_source": "NBA CDN schedule (current season) / hoopR loaders (history)",
    "data_last_verified": "2026-12-14",
    "generated_at": "2026-12-15T08:00:00Z",
    "request_id": "req_01J..."
  }
}
```

Contract rules:
- Unknown values are JSON `null`, never `0` or `""` (mirrors airball's NA semantics).
  Totals are never partial sums: a missing in-scope leg makes
  `total_travel_km`/`_mi` and `net_tz_shift_hours` null with
  `total_travel_incomplete: true` / `incomplete_window` (season
  opener has no inbound leg and is out of scope).
- Dates are ISO `YYYY-MM-DD`; datetimes are UTC ISO 8601 with `Z`.
- Every response carries `meta` with versions + data provenance, so a
  screenshot in a staff meeting can be traced to a feature definition.
- `ETag` (snapshot + path + query) and `Cache-Control: public, max-age=300`
  (current season) / `max-age=3600` (historical), plus `X-Request-Id`.

## Errors

Structured errors everywhere; never leak raw R errors to clients.

```json
{
  "error": {
    "code": "invalid_team",
    "message": "Unknown team code 'XXX'. Use a 3-letter NBA team code.",
    "request_id": "req_01J..."
  }
}
```

| HTTP | code | Meaning |
|---|---|---|
| 400 | `invalid_parameter` | Malformed/missing query parameter |
| 404 | `invalid_team` / `not_found` | Unknown team or route |
| 422 | `unsupported_season` | Season outside available data |
| 502 | `upstream_unavailable` | Schedule data source failed; retry later |
| 500 | `internal_error` | Unexpected; quote `request_id` in bug reports |

## Configuration

| Env var | Purpose | Default |
|---|---|---|
| `PORT` | Listen port | `8000` |
| `GITHUB_PAT` | Build-time only, for GitHub installs | — |
| `AIRBALL_API_FIXTURE` | Test/CI only: path to synthetic schedule fixture; never set in production | — |

## Deployment

Legacy API deployed on Render (airball-api.onrender.com) from the
Dockerfile in this repo [VERIFY still current]. /v1 is not deployed.
Pin the airball version in the image before deploying /v1 so responses
are reproducible from `meta.airball_version`; the Dockerfile pin is
still a TODO pending the airball release tag.

## Development

- Plumber annotations + HTTP handling stay in the API layer; validation and
  response shaping in testable R functions; basketball calculations stay in
  airball, never duplicated here.
- Contract tests: `tests/testthat/test-v1-contract.R` (synthetic fixture, no live CDN). Container smoke: `smoke-test.sh` with `AIRBALL_API_FIXTURE` set.
- OpenAPI description: TODO generate/maintain alongside routes; link here.
