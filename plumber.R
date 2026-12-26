# airball_api — Plumber entrypoint.
#
# /v1 routes implement the proposed contract in
# ~/workspace/nba-suite/data-contracts.md + airball-api/README.md.
# Legacy unversioned routes (/, /nba_travel, /nba_player_travel,
# /nba_density, /nba_injuries, /nba_travel_plot) are preserved as thin
# wrappers over airball functions.
#
# Legacy semantics: Jose accepted the airball 2.0.0 upgrade for these
# routes on 2026-12-22 (current-season defaults, NA not sentinels,
# new Rest definition). No frozen legacy behaviour.
#
# No personal email anywhere in this repo; maintainer contact is the
# GitHub noreply address in DESCRIPTION only.

source("R/v1.R")
source("R/injuries.R")

#* @apiTitle airball_api
#* @apiDescription NBA schedule, travel and density metrics (schedule/load only; no win probability in v1).
#* @apiVersion 1.0.0

#* @plumber
function(pr) {
  pr$setSerializer(plumber::serializer_json(auto_unbox = TRUE, na = "null"))
  # CORS handled in respond()/fail(): single header, no filter
  # (duplicate Access-Control-Allow-Origin values are rejected
  # by browsers, verified 2026-12-22).
  # Warm the season caches shortly after startup so the first data
  # request after a cold start does not pay the full hoopR load.
  # Best-effort only: a warm failure never blocks serving, and the
  # request path loads (and reports) as before.
  if (!nzchar(Sys.getenv("AIRBALL_API_FIXTURE", "")) &&
      Sys.getenv("AIRBALL_API_WARM", "1") != "0" &&
      requireNamespace("later", quietly = TRUE)) {
    later::later(function() {
      .warm_state$warming <- TRUE
      message("airball_api: warming season caches in background")
      tryCatch({
        season <- airball_current_season()
        load_feature_table(season, "warmup")
        load_player_logs(season, "warmup")
        load_injury_report(season, "warmup")
        .warm_state$last_warm_at <- iso_utc()
        .warm_state$last_warm_error <- NULL
        message("airball_api: caches warmed for season ", season)
      }, error = function(e) {
        .warm_state$last_warm_error <- conditionMessage(e)
        message("airball_api: cache warm failed: ",
                conditionMessage(e))
      })
      .warm_state$warming <- FALSE
    }, delay = 2)
  }
}

respond <- function(res, payload, request_id, season = NULL,
                    snapshot_id = NULL, path = "", query = "") {
  # CORS header set here directly: filter registration (annotation
  # and programmatic) did not take effect in production, verified
  # 2026-12-22. Simple GETs need only this header on the response.
  res$setHeader("Access-Control-Allow-Origin", "*")
  res$setHeader("ETag", v1_etag(snapshot_id, path, query))
  res$setHeader("Cache-Control", v1_cache_control(season))
  res$setHeader("X-Request-Id", request_id)
  payload
}

fail <- function(res, err) {
  res$setHeader("Access-Control-Allow-Origin", "*")
  res$status <- err$status
  res$setHeader("X-Request-Id", err$body$error$request_id)
  err$body
}

#* Keep-alive ping. Deliberately the cheapest route in the API:
#* no upstream fetch, no cache lookup, no version read, tiny body.
#* An external cron (see docs/keep-alive.md) hits this every
#* 10 minutes so the free Render instance does not spin down
#* after 15 minutes without inbound traffic. Use /v1/health
#* when you actually want versions and cache state.
#* @get /v1/ping
function(res) {
  res$setHeader("Access-Control-Allow-Origin", "*")
  res$setHeader("Cache-Control", "no-store")
  list(status = "ok")
}

#* Liveness and versions. Live hoopR path verified 2026-12-22.
#* @get /v1/health
function(res) {
  request_id <- new_request_id()
  respond(res, list(
    data = list(status = "ok", api_version = API_VERSION,
                airball_version = airball_version(),
                data_last_verified = "2026-12-22",
                cache = cache_status(),
                injury_report = injury_status()),
    meta = v1_meta(request_id)
  ), request_id, path = "/v1/health")
}

#* Road Trip Report window for a team (schedule/load only).
#* @param team 3-letter tricode, e.g. LAL
#* @param from Window start, YYYY-MM-DD
#* @param days Window length 7-31 (default 14)
#* @get /v1/teams/<team>/road-trip
function(team, from = NULL, days = 14, res) {
  request_id <- new_request_id()
  team <- validate_team(team, request_id)
  if (is_v1_error(team)) return(fail(res, team))
  start <- validate_date(from %||% format(us_today()),
                         "from", request_id)
  if (is_v1_error(start)) return(fail(res, start))
  days <- validate_days(days, request_id)
  if (is_v1_error(days)) return(fail(res, days))
  season <- airball_current_season(start)
  loaded <- load_feature_table(season, request_id)
  if (is_v1_error(loaded)) return(fail(res, loaded))
  meta <- v1_meta(request_id, loaded$source_snapshot_id,
                  loaded$venue_table_version, loaded$is_provisional)
  respond(res, road_trip_payload(loaded$features, team, start, days, meta),
          request_id, season, loaded$source_snapshot_id,
          paste0("/v1/teams/", team, "/road-trip"),
          paste0("from=", start, "&days=", days))
}

#* Meta Display glance: strict projection of the road-trip payload
#* (data-contracts section 5.3) -- summary counts/totals, top 3
#* pinch points, next game. Schedule/load only.
#* @param team 3-letter tricode, e.g. LAL
#* @param from Window start, YYYY-MM-DD
#* @param days Window length 7-31 (default 14)
#* @get /v1/teams/<team>/road-trip/glance
function(team, from = NULL, days = 14, res) {
  request_id <- new_request_id()
  team <- validate_team(team, request_id)
  if (is_v1_error(team)) return(fail(res, team))
  start <- validate_date(from %||% format(us_today()),
                         "from", request_id)
  if (is_v1_error(start)) return(fail(res, start))
  days <- validate_days(days, request_id)
  if (is_v1_error(days)) return(fail(res, days))
  season <- airball_current_season(start)
  loaded <- load_feature_table(season, request_id)
  if (is_v1_error(loaded)) return(fail(res, loaded))
  meta <- v1_meta(request_id, loaded$source_snapshot_id,
                  loaded$venue_table_version, loaded$is_provisional)
  respond(res, glance_payload(loaded$features, team, start, days, meta),
          request_id, season, loaded$source_snapshot_id,
          paste0("/v1/teams/", team, "/road-trip/glance"),
          paste0("from=", start, "&days=", days))
}

#* Players who appeared for a team this season (picker list).
#* @param team 3-letter tricode, e.g. LAL
#* @param season Season start year or label, e.g. 2026 or 2026-27
#* @get /v1/teams/<team>/players
function(team, season = NULL, res) {
  request_id <- new_request_id()
  team <- validate_team(team, request_id)
  if (is_v1_error(team)) return(fail(res, team))
  season <- validate_season(season %||% airball_current_season(),
                            request_id)
  if (is_v1_error(season)) return(fail(res, season))
  logs <- load_player_logs(season, request_id)
  if (is_v1_error(logs)) return(fail(res, logs))
  meta <- v1_meta(request_id, logs$source_snapshot_id)
  respond(res, players_payload(logs, team, season, meta),
          request_id, season, logs$source_snapshot_id,
          paste0("/v1/teams/", team, "/players"),
          paste0("season=", season))
}

#* All-players road-trip window: one row per player who appeared
#* for the team this season, sorted by minutes in the window.
#* Distinct from the single-player route below (one fewer path
#* segment), so the two do not clash. A DNP does not mean he did
#* not travel; caveats are in the payload.
#* @param team 3-letter tricode, e.g. LAL
#* @param from Window start, YYYY-MM-DD
#* @param days Window length 7-31 (default 14)
#* @get /v1/teams/<team>/players/road-trip
function(team, from = NULL, days = 14, res) {
  request_id <- new_request_id()
  team <- validate_team(team, request_id)
  if (is_v1_error(team)) return(fail(res, team))
  start <- validate_date(from %||% format(us_today()),
                         "from", request_id)
  if (is_v1_error(start)) return(fail(res, start))
  days <- validate_days(days, request_id)
  if (is_v1_error(days)) return(fail(res, days))
  season <- airball_current_season(start)
  loaded <- load_feature_table(season, request_id)
  if (is_v1_error(loaded)) return(fail(res, loaded))
  logs <- load_player_logs(season, request_id)
  if (is_v1_error(logs)) return(fail(res, logs))
  # The injury report never fails the request: on source failure the
  # payload carries coverage.available = FALSE instead.
  injuries <- load_injury_report(season, request_id)
  meta <- v1_meta(request_id, loaded$source_snapshot_id,
                  loaded$venue_table_version, loaded$is_provisional)
  respond(res, players_road_trip_payload(loaded$features, logs, team,
                                         start, days, meta, injuries),
          request_id, season, loaded$source_snapshot_id,
          paste0("/v1/teams/", team, "/players/road-trip"),
          paste0("from=", start, "&days=", days))
}

#* Player road-trip window: appearances, minutes, player rest and
#* appearance-based travel against the team window. A DNP does not
#* mean he did not travel; caveats are in the payload.
#* @param team 3-letter tricode, e.g. LAL
#* @param player_id Stable player id from /v1/teams/<team>/players
#* @param from Window start, YYYY-MM-DD
#* @param days Window length 7-31 (default 14)
#* @get /v1/teams/<team>/players/<player_id>/road-trip
function(team, player_id, from = NULL, days = 14, res) {
  request_id <- new_request_id()
  team <- validate_team(team, request_id)
  if (is_v1_error(team)) return(fail(res, team))
  start <- validate_date(from %||% format(us_today()),
                         "from", request_id)
  if (is_v1_error(start)) return(fail(res, start))
  days <- validate_days(days, request_id)
  if (is_v1_error(days)) return(fail(res, days))
  season <- airball_current_season(start)
  loaded <- load_feature_table(season, request_id)
  if (is_v1_error(loaded)) return(fail(res, loaded))
  logs <- load_player_logs(season, request_id)
  if (is_v1_error(logs)) return(fail(res, logs))
  meta <- v1_meta(request_id, loaded$source_snapshot_id,
                  loaded$venue_table_version, loaded$is_provisional)
  payload <- player_road_trip_payload(
    loaded$features, logs, team, as.character(player_id),
    start, days, meta, request_id)
  if (is_v1_error(payload)) return(fail(res, payload))
  respond(res, payload, request_id, season,
          loaded$source_snapshot_id,
          paste0("/v1/teams/", team, "/players/", player_id,
                 "/road-trip"),
          paste0("from=", start, "&days=", days))
}

#* Season travel summary for a team.
#* @param team 3-letter tricode
#* @param season Season start year or label, e.g. 2026 or 2026-27
#* @get /v1/teams/<team>/travel
function(team, season = NULL, res) {
  request_id <- new_request_id()
  team <- validate_team(team, request_id)
  if (is_v1_error(team)) return(fail(res, team))
  season <- validate_season(season %||% airball_current_season(), request_id)
  if (is_v1_error(season)) return(fail(res, season))
  loaded <- load_feature_table(season, request_id)
  if (is_v1_error(loaded)) return(fail(res, loaded))
  meta <- v1_meta(request_id, loaded$source_snapshot_id,
                  loaded$venue_table_version, loaded$is_provisional)
  respond(res, travel_summary_payload(loaded$features, team, season, meta),
          request_id, season, loaded$source_snapshot_id,
          paste0("/v1/teams/", team, "/travel"),
          paste0("season=", season))
}

#* Full-season schedule, all teams (one row per team-game), or
#* one team with ?team=. Same game-row shape as road-trip, with
#* scores, opponent rest and venue coordinates.
#* @param season Season start year or label, e.g. 2026 or 2026-27
#* @param team Optional 3-letter tricode filter, e.g. LAL
#* @get /v1/schedule
function(season = NULL, team = NULL, res) {
  request_id <- new_request_id()
  season <- validate_season(season %||% airball_current_season(), request_id)
  if (is_v1_error(season)) return(fail(res, season))
  if (!is.null(team) && nzchar(team)) {
    team <- validate_team(team, request_id)
    if (is_v1_error(team)) return(fail(res, team))
  } else {
    team <- NULL
  }
  loaded <- load_feature_table(season, request_id)
  if (is_v1_error(loaded)) return(fail(res, loaded))
  meta <- v1_meta(request_id, loaded$source_snapshot_id,
                  loaded$venue_table_version, loaded$is_provisional)
  respond(res, schedule_payload(loaded$features, season, meta, team,
                                loaded$source_snapshot_id),
          request_id, season, loaded$source_snapshot_id,
          "/v1/schedule",
          paste0("season=", season,
                 if (!is.null(team)) paste0("&team=", team) else ""))
}

#* Player game logs, full season: one row per appearance with the
#* box-score line and rest since his previous appearance. All
#* teams, or one team with ?team=.
#* @param season Season start year or label, e.g. 2026 or 2026-27
#* @param team Optional 3-letter tricode filter, e.g. DEN
#* @get /v1/players/game-logs
function(season = NULL, team = NULL, res) {
  request_id <- new_request_id()
  season <- validate_season(season %||% airball_current_season(), request_id)
  if (is_v1_error(season)) return(fail(res, season))
  if (!is.null(team) && nzchar(team)) {
    team <- validate_team(team, request_id)
    if (is_v1_error(team)) return(fail(res, team))
  } else {
    team <- NULL
  }
  logs <- load_player_logs(season, request_id)
  if (is_v1_error(logs)) return(fail(res, logs))
  meta <- v1_meta(request_id, logs$source_snapshot_id)
  respond(res, player_game_logs_payload(logs, season, meta, team),
          request_id, season, logs$source_snapshot_id,
          "/v1/players/game-logs",
          paste0("season=", season,
                 if (!is.null(team)) paste0("&team=", team) else ""))
}

#* Official injury report, game by game: for each team and game the
#* last version of the league's report, with status, reason, since
#* when he is out and how many games he has missed. All teams, or
#* one team with ?team=, one day with ?date=.
#* @param season Season start year or label, e.g. 2026 or 2026-27
#* @param team Optional 3-letter tricode filter, e.g. DEN
#* @param date Optional game date, YYYY-MM-DD
#* @get /v1/injuries
function(season = NULL, team = NULL, date = NULL, res) {
  request_id <- new_request_id()
  if (!is.null(date) && nzchar(date)) {
    date <- validate_date(date, "date", request_id)
    if (is_v1_error(date)) return(fail(res, date))
    season <- season %||% airball_current_season(date)
  } else {
    date <- NULL
  }
  season <- validate_season(season %||% airball_current_season(), request_id)
  if (is_v1_error(season)) return(fail(res, season))
  if (season < 2018L) {
    return(fail(res, v1_error(400, "invalid_parameter",
      "Injury reports start in 2018-19.", request_id)))
  }
  if (!is.null(team) && nzchar(team)) {
    team <- validate_team(team, request_id)
    if (is_v1_error(team)) return(fail(res, team))
  } else {
    team <- NULL
  }
  loaded <- load_injury_report(season, request_id)
  if (is_v1_error(loaded)) return(fail(res, loaded))
  meta <- injury_meta(request_id, loaded, season)
  respond(res, injury_report_payload(loaded, season, meta, team, date),
          request_id, season, loaded$source_snapshot_id, "/v1/injuries",
          paste0("season=", season,
                 if (!is.null(team)) paste0("&team=", team),
                 if (!is.null(date)) paste0("&date=", date)))
}

#* Who is out now: for every team (or ?team=) the newest game it has
#* filed an injury report for. Reads the NBA's newest report, which
#* comes out every 15 minutes.
#* @param team Optional 3-letter tricode filter, e.g. DEN
#* @get /v1/injuries/current
function(team = NULL, res) {
  request_id <- new_request_id()
  if (!is.null(team) && nzchar(team)) {
    team <- validate_team(team, request_id)
    if (is_v1_error(team)) return(fail(res, team))
  } else {
    team <- NULL
  }
  season <- airball_current_season()
  loaded <- load_injury_report(season, request_id)
  if (is_v1_error(loaded)) return(fail(res, loaded))
  respond(res, injury_current_payload(
    loaded, injury_meta(request_id, loaded, season), team),
    request_id, season, loaded$source_snapshot_id,
    "/v1/injuries/current", paste0("team=", team %||% ""))
}

#* Density table, all teams.
#* @param season Season start year or label
#* @get /v1/schedule/density
function(season = NULL, res) {
  request_id <- new_request_id()
  season <- validate_season(season %||% airball_current_season(), request_id)
  if (is_v1_error(season)) return(fail(res, season))
  loaded <- load_feature_table(season, request_id)
  if (is_v1_error(loaded)) return(fail(res, loaded))
  meta <- v1_meta(request_id, loaded$source_snapshot_id,
                  loaded$venue_table_version, loaded$is_provisional)
  respond(res, density_payload(loaded$features, season, meta),
          request_id, season, loaded$source_snapshot_id,
          "/v1/schedule/density", paste0("season=", season))
}

#* Feature dictionary for fields used in /v1 responses.
#* @get /v1/features
function(res) {
  request_id <- new_request_id()
  respond(res, feature_dictionary_payload(v1_meta(request_id)),
          request_id, path = "/v1/features")
}

# --- legacy routes (frozen surface; see freeze note at top) ---------------
# Thin wrappers only. [VERIFY] parameter names against deployed plumber.R.

#* @get /
function() {
  list(api = "airball_api", version = API_VERSION,
       docs = "/__docs__/", health = "/v1/health",
       ping = "/v1/ping")
}

#* @get /nba_travel
function(start_season = NULL, end_season = NULL, team = NULL) {
  # Cached per season (see legacy_travel_cached in R/v1.R): the
  # direct airball::nba_travel() call refetched and recomputed
  # everything per request and timed out on historical seasons.
  legacy_travel_cached(
    start_season = if (is.null(start_season)) NULL else as.integer(start_season),
    end_season = if (is.null(end_season)) NULL else as.integer(end_season),
    team = team)
}

#* @get /nba_player_travel
function(start_season = NULL, end_season = NULL, team = NULL) {
  start <- if (is.null(start_season)) NULL else as.integer(start_season)
  end <- if (is.null(end_season)) NULL else as.integer(end_season)
  # The travel comes from the cache: working it out here takes minutes.
  airball::nba_player_travel(
    start_season = start, end_season = end, team = team,
    travel = legacy_travel_cached(start_season = start, end_season = end))
}

#* @get /nba_density
function(start_season = NULL, end_season = NULL) {
  airball::nba_density(legacy_travel_cached(
    start_season = if (is.null(start_season)) NULL else as.integer(start_season),
    end_season = if (is.null(end_season)) NULL else as.integer(end_season)))
}

#* @get /nba_injuries
function(start_date = format(us_today() - 13L), end_date = format(us_today()),
         team = "", player = "") {
  out <- airball::nba_injuries(start_date = start_date,
                               end_date = end_date, team = team,
                               player = player)
  if (!is.data.frame(out)) {
    return(list(error = "The injury reports could not be read."))
  }
  out
}

#* @serializer png
#* @get /nba_travel_plot
function(team = NULL) {
  print(airball::nba_travel_plot(legacy_travel_cached(team = team), team = team))
}
