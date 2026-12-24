# Contract tests for /v1 shaping logic. Synthetic fixture only;
# no live CDN, no network. Requires airball installed (fixture seam).
# NOTE: not yet executed in the build environment (no R available,
# 2026-12-12) — first run is part of Jose's local verification / CI.

source(file.path("..", "..", "R", "v1.R"))

fixture_features <- function() {
  skip_if_not_installed("airball")
  path <- testthat::test_path("fixtures", "scheduleLeagueV2_fixture.json")
  games <- airball::parse_schedule_cdn(
    paste(readLines(path, warn = FALSE), collapse = "\n"))
  airball::compute_travel_features(games)
}

test_that("validation errors are structured", {
  err <- validate_team("XXX", "req_test")
  expect_true(is_v1_error(err))
  expect_equal(err$status, 404L)
  expect_equal(err$body$error$code, "team_not_found")
  expect_equal(err$body$error$request_id, "req_test")

  expect_equal(validate_date("15/12/2026", "from", "req_test")$status, 400L)
  expect_equal(validate_days(3, "req_test")$body$error$code, "invalid_window")
  expect_equal(validate_season("1800", "req_test")$status, 422L)
  expect_equal(validate_season("2026-27", "req_test"), 2026L)
})

test_that("meta carries versions, provenance and request_id", {
  meta <- v1_meta("req_test", source_snapshot_id = "synthetic-fixture")
  expect_equal(meta$api_version, "v1")
  expect_equal(meta$request_id, "req_test")
  expect_null(meta$data_last_verified)  # until live verification recorded
  expect_true(grepl("Z$", meta$generated_at))
})

test_that("road-trip payload: null discipline, no model, ISO dates", {
  feats <- fixture_features()
  meta <- v1_meta("req_test", "synthetic-fixture")
  team <- feats$team_tricode[1]
  start <- min(as.Date(feats$Date))
  payload <- road_trip_payload(feats, team, start, 14L, meta)
  expect_equal(payload$data$team, team)
  expect_true(payload$data$summary$games_count >= 1)
  for (g in payload$data$games) {
    expect_null(g$model)  # schedule/load only; never 0.5
    expect_true(grepl("^\\d{4}-\\d{2}-\\d{2}$", g$game_date_local))
    expect_true(grepl("Z$", g$tipoff_utc))
    # unknown rest is null + reason, never a sentinel
    if (is.null(g$rest_days_calendar)) {
      expect_false(is.null(g$feature_null_reasons$rest_days_calendar))
    }
  }
  json <- jsonlite::toJSON(payload, auto_unbox = TRUE, na = "null")
  expect_false(grepl('"rest_days_calendar": ?15', json))
  expect_false(grepl('"W/L"', json))
})

test_that("etag is stable per snapshot+path and cache headers differ", {
  expect_equal(v1_etag("snap1", "/v1/health"), v1_etag("snap1", "/v1/health"))
  expect_false(v1_etag("snap1", "/v1/health") == v1_etag("snap2", "/v1/health"))
  expect_true(grepl("max-age=3600", v1_cache_control(2000L)))
  expect_true(grepl("max-age=300", v1_cache_control(airball_current_season())))
})

test_that("features payload lists every feature used in game rows", {
  payload <- feature_dictionary_payload(v1_meta("req_test"))
  names_used <- c("rest_days_calendar", "hours_since_prev_tipoff",
                  "travel_distance_km", "tz_offset_change_hours",
                  "rest_advantage_days", "is_back_to_back")
  listed <- vapply(payload$data$features, `[[`, "", "name")
  expect_true(all(names_used %in% listed))
})

test_that("upstream failure maps to 502 without raw error text", {
  withr::with_envvar(c(AIRBALL_API_FIXTURE = "/nonexistent/fixture.json"), {
    err <- load_feature_table(2026L, "req_test")
    expect_true(is_v1_error(err))
    expect_equal(err$status, 502L)
    expect_equal(err$body$error$code, "upstream_unavailable")
  })
})

test_that("leg totals are known-leg sums + incomplete flag", {
  # Season opener (no_previous_game) has no leg: out of scope.
  complete <- leg_totals(data.frame(
    Distance_direct_km = c(NA, 100, 50),
    `Shift (hrs)` = c(NA, 1, -1),
    rest_reason = c("no_previous_game", NA, NA),
    check.names = FALSE, stringsAsFactors = FALSE))
  expect_equal(complete$total_travel_km, 150)
  expect_false(complete$total_travel_incomplete)
  expect_null(complete$total_travel_null_reason)
  expect_equal(complete$net_tz_shift_hours, 0)

  missing <- leg_totals(data.frame(
    Distance_direct_km = c(NA, 100, NA),
    `Shift (hrs)` = c(NA, 1, NA),
    rest_reason = c("no_previous_game", NA, NA),
    check.names = FALSE, stringsAsFactors = FALSE))
  expect_equal(missing$total_travel_km, 100)
  expect_true(missing$total_travel_incomplete)
  expect_equal(missing$total_travel_missing_legs, 1L)
  expect_equal(missing$net_tz_shift_hours, 1)
  expect_true(missing$net_tz_shift_incomplete)
})

test_that("glance is a strict projection of the road-trip payload", {
  feats <- fixture_features()
  meta <- v1_meta("req_test", "synthetic-fixture")
  team <- feats$team_tricode[1]
  start <- min(as.Date(feats$Date))
  full <- road_trip_payload(feats, team, start, 14L, meta)
  glance <- glance_payload(feats, team, start, 14L, meta)
  expect_equal(glance$data$team, full$data$team)
  expect_equal(glance$data$window, full$data$window)
  expect_equal(glance$data$summary, full$data$summary)
  expect_equal(glance$meta$request_id, "req_test")
  expect_null(glance$data$games)
  expect_null(glance$data$legs)
  expect_true(length(glance$data$pinch_points) <= 3L)
  # Every glance pinch point exists verbatim in the full payload.
  for (p in glance$data$pinch_points) {
    expect_true(any(vapply(full$data$pinch_points,
                           function(q) identical(q, p), TRUE)))
  }
  if (length(full$data$games)) {
    expect_equal(glance$data$next_game$game_id,
                 full$data$games[[1]]$game_id)
    expect_equal(glance$data$next_game$opponent,
                 full$data$games[[1]]$opponent)
    expect_equal(glance$data$next_game$rest_days_calendar,
                 full$data$games[[1]]$rest_days_calendar)
    expect_equal(glance$data$next_game$travel_distance_km,
                 full$data$games[[1]]$travel_distance_km)
  }
  json <- jsonlite::toJSON(glance, auto_unbox = TRUE, na = "null")
  expect_false(grepl("win_probability", json))
})

test_that("glance ranking is deterministic and empty window is null-safe", {
  pinch <- list(
    list(type = "long_haul_leg_2500km_plus", game_id = "g1",
         game_date_local = "2026-01-06", detail = "x"),
    list(type = "back_to_back", game_id = "g2",
         game_date_local = "2026-01-07", detail = "x"),
    list(type = "rest_disadvantage_2plus", game_id = "g3",
         game_date_local = "2026-01-09", detail = "x"),
    list(type = "back_to_back", game_id = "g4",
         game_date_local = "2026-01-05", detail = "x"))
  ranked <- rank_pinch_points(pinch)
  expect_equal(vapply(ranked, `[[`, "", "game_id"),
               c("g3", "g4", "g2", "g1"))

  feats <- fixture_features()
  meta <- v1_meta("req_test", "synthetic-fixture")
  empty <- glance_payload(feats, feats$team_tricode[1],
                          max(as.Date(feats$Date)) + 30L, 14L, meta)
  expect_equal(empty$data$summary$games_count, 0L)
  expect_null(empty$data$next_game)
  expect_equal(length(empty$data$pinch_points), 0L)
})

test_that("fallback rows (game_id_nba NA) keep identity and opponent rest", {
  # hoopR fallback shape: ESPN IDs only. Two BOS/NYK games must not
  # collide onto one opponent-rest key.
  feats <- data.frame(
    game_id_nba = NA_character_,
    game_id_espn = c("e1", "e1", "e2", "e2"),
    team_tricode = c("BOS", "NYK", "BOS", "NYK"),
    Rest = c(1, 3, 0, 2),
    stringsAsFactors = FALSE)
  lookup <- opponent_rest_lookup(feats)
  expect_equal(unname(lookup[paste(game_key(NA, "e1"), "NYK")]), 3)
  expect_equal(unname(lookup[paste(game_key(NA, "e2"), "NYK")]), 2)
  expect_equal(game_key("0022600123", "e1"), "nba:0022600123")
  expect_equal(game_key(NA, "e1"), "espn:e1")
  expect_true(is.na(game_key(NA, NA)))
  # Contract game_id falls back to ESPN; separate fields stay truthful.
  expect_equal(display_game_id(NA, "e1"), "e1")
  expect_equal(display_game_id("0022600123", "e1"), "0022600123")
  expect_null(display_game_id(NA, NA))
})

test_that("bulk players road-trip: sorting, nulls, rest and travel", {
  # LAL window games 8/9/11 Dec 2026 (venue-local Date; Eastern
  # dates the same). BOS row is a previous-appearance venue only.
  feats <- data.frame(
    team_tricode = c("BOS", "LAL", "LAL", "LAL"),
    Date = as.Date(c("2026-12-06", "2026-12-08", "2026-12-09",
                     "2026-12-11")),
    tipoff_utc = as.POSIXct(c("2026-12-07 00:30", "2026-12-09 03:00",
                              "2026-12-10 03:00", "2026-12-12 03:00"),
                            tz = "UTC"),
    Latitude = c(42.37, 34.04, 33.45, 34.04),
    Longitude = c(-71.06, -118.27, -112.07, -118.27),
    Distance_direct_km = c(NA, 100, 500, 200),
    `Shift (hrs)` = c(NA, 0, 1, -1),
    Rest = c(2, 1, 0, 1),
    rest_reason = NA_character_,
    check.names = FALSE, stringsAsFactors = FALSE)
  logs <- data.frame(
    player_id = c("1", "1", "1", "2", "2", "3", "4", "4"),
    player = c("Alpha", "Alpha", "Alpha", "Bravo", "Bravo",
               "Charlie", "Delta", "Delta"),
    team = c("LAL", "LAL", "LAL", "BOS", "LAL", "LAL", "LAL", "LAL"),
    game_id_nba = NA_character_,
    game_date = as.Date(c("2026-12-08", "2026-12-09", "2026-12-11",
                          "2026-12-06", "2026-12-11", "2026-12-01",
                          "2026-12-01", "2026-12-10")),
    minutes = c(30, 20, NA, 10, 25, 15, 5, 5),
    points = NA_real_,
    stringsAsFactors = FALSE)
  loaded <- list(logs = logs, source_snapshot_id = "synthetic",
                 logs_through = as.Date("2026-12-11"))
  payload <- players_road_trip_payload(
    feats, loaded, "LAL", as.Date("2026-12-08"), 7L,
    v1_meta("req_test", "synthetic"))
  d <- payload$data
  expect_equal(d$team_summary$team_games, 3L)
  expect_equal(d$team_summary$team_travel_km, 800)
  expect_equal(d$team_summary$min_team_rest_days, 0)
  expect_equal(d$logs_through, "2026-12-11")
  # Minutes in window desc, nulls last by season minutes desc.
  expect_equal(vapply(d$players, `[[`, "", "player_id"),
               c("1", "2", "3", "4"))
  alpha <- d$players[[1]]
  expect_equal(alpha$games_played, 3L)
  expect_equal(alpha$minutes_total, 50)  # NA minutes never 0-filled
  expect_equal(alpha$minutes_per_game, 16.7)
  expect_equal(alpha$back_to_backs_played, 1L)
  expect_equal(alpha$min_player_rest_days, 0)
  expect_false(alpha$player_travel_incomplete)
  bravo <- d$players[[2]]
  expect_equal(bravo$games_played, 1L)
  expect_equal(bravo$min_player_rest_days, 4)  # since BOS appearance
  expect_true(bravo$player_travel_km > 4000)   # Boston -> LA leg in
  charlie <- d$players[[3]]
  expect_equal(charlie$games_played, 0L)
  expect_true(is.na(charlie$minutes_total))
  expect_true(is.na(charlie$minutes_per_game))
  expect_true(is.na(charlie$min_player_rest_days))
  expect_equal(charlie$player_travel_km, 0)
  delta <- d$players[[4]]
  # Appearance on a date with no matching team game: leg venue
  # unknown, so travel is known-legs sum (0) + incomplete flag.
  expect_equal(delta$player_travel_km, 0)
  expect_true(delta$player_travel_incomplete)
  json <- jsonlite::toJSON(payload, auto_unbox = TRUE, na = "null")
  expect_false(grepl("win_probability", json))
  # Unknown minutes are a real JSON null, never 0 or {}.
  expect_true(grepl('"minutes_total": ?null', json))
  expect_true(any(grepl("DNP does not mean he did not travel",
                        unlist(d$caveats), fixed = TRUE)))
})

test_that("bulk payload injuries: overlap, ongoing, classification", {
  feats <- data.frame(
    team_tricode = "LAL",
    Date = as.Date("2026-12-08"),
    tipoff_utc = as.POSIXct("2026-12-09 03:00", tz = "UTC"),
    Latitude = 34.04, Longitude = -118.27,
    Distance_direct_km = 100, `Shift (hrs)` = 0, Rest = 1,
    rest_reason = NA_character_,
    check.names = FALSE, stringsAsFactors = FALSE)
  logs <- data.frame(
    player_id = c("1", "2", "3", "4"),
    player = c("Alpha", "Bravo", "Charlie", "Delta"),
    team = "LAL", game_id_nba = NA_character_,
    game_date = as.Date("2026-12-08"),
    minutes = c(30, 25, 20, 10), points = NA_real_,
    stringsAsFactors = FALSE)
  loaded <- list(logs = logs, source_snapshot_id = "synthetic",
                 logs_through = as.Date("2026-12-11"))
  injury_rows <- parse_injury_rows(data.frame(
    Date = c("2026-11-20", "2026-11-25", "2026-12-10",
             "2026-12-09", "2026-12-09"),
    Team = "Lakers",
    Acquired = c("", "", "Bravo", "", ""),
    Relinquished = c("Alpha Jr.", "Bravo", "", "Charlie",
                     "Nobody Rostered"),
    Notes = c("placed on IL with sprained right ankle",
              "placed on IL with hip injury",
              "activated from IL",
              "hip injury (DTD)",
              "placed on IL with knee injury"),
    stringsAsFactors = FALSE))
  injuries <- list(
    available = TRUE, rows = injury_rows,
    via = "airball::nba_injuries",
    fetch_from = as.Date("2026-08-10"),
    fetch_to = as.Date("2026-12-14"),
    latest_event_date = max(injury_rows$date),
    note = "synthetic")
  d <- players_road_trip_payload(
    feats, loaded, "LAL", as.Date("2026-12-08"), 7L,
    v1_meta("req_test", "synthetic"), injuries)$data
  expect_true(d$injuries$coverage$available)
  expect_equal(d$injuries$coverage$from, "2026-08-10")
  expect_equal(d$injuries$source,
               "prosportstransactions.com via airball nba_injuries")
  by_name <- stats::setNames(d$players,
                             vapply(d$players, `[[`, "", "player"))
  # Placed before the window, never activated: ongoing, included.
  expect_equal(length(by_name$Alpha$injuries), 1L)
  expect_equal(by_name$Alpha$injuries[[1]]$type, "placed_on_il")
  expect_equal(by_name$Alpha$injuries[[1]]$status, "IL")
  expect_true(by_name$Alpha$injuries[[1]]$ongoing_at_window_start)
  # Placed before, activated inside: both, in date order.
  expect_equal(vapply(by_name$Bravo$injuries, `[[`, "", "type"),
               c("placed_on_il", "activated"))
  expect_true(by_name$Bravo$injuries[[1]]$ongoing_at_window_start)
  expect_false(by_name$Bravo$injuries[[2]]$ongoing_at_window_start)
  expect_true(is.na(by_name$Bravo$injuries[[2]]$status))
  # DTD inside the window.
  expect_equal(by_name$Charlie$injuries[[1]]$type, "injury_dtd")
  expect_equal(by_name$Charlie$injuries[[1]]$status, "DTD")
  # No events: empty list, and the unmatched transaction is dropped.
  expect_equal(length(by_name$Delta$injuries), 0L)

  # Unavailable source: explicit flag, empty lists, never "none".
  injuries$available <- FALSE
  injuries$rows <- empty_injury_rows()
  d2 <- players_road_trip_payload(
    feats, loaded, "LAL", as.Date("2026-12-08"), 7L,
    v1_meta("req_test", "synthetic"), injuries)$data
  expect_false(d2$injuries$coverage$available)
  expect_true(all(vapply(d2$players,
                         function(p) length(p$injuries) == 0L, TRUE)))
  json <- jsonlite::toJSON(d2, auto_unbox = TRUE, na = "null")
  expect_true(grepl('"injuries":[]', json, fixed = TRUE))
})

test_that("injury name normalisation and classification", {
  expect_equal(normalize_player_name("Nikola Jokić"), "nikola jokic")
  expect_equal(normalize_player_name("• Gary Payton II"),
               "gary payton")
  expect_equal(normalize_player_name("Dončić, Luka"), "luka doncic")
  expect_equal(classify_injury_event(
    "placed on IL with torn ACL; out for season")$status,
    "out_for_season")
  expect_equal(classify_injury_event("missed game, personal")$type,
               "other")
})

test_that("injury page parser reads the datatable and spots blocks", {
  html <- paste0(
    "<html><body><table class='datatable'>",
    "<tr><th>Date</th><th>Team</th><th>Acquired</th>",
    "<th>Relinquished</th><th>Notes</th></tr>",
    "<tr><td>2026-12-01</td><td>Nuggets</td><td></td>",
    "<td>• Nikola Jokic</td>",
    "<td>placed on IL with sprained right ankle</td></tr>",
    "<tr><td>2026-12-15</td><td>Nuggets</td>",
    "<td>• Nikola Jokic</td><td></td>",
    "<td>activated from IL</td></tr>",
    "</table></body></html>")
  page <- parse_injury_page(html)
  expect_true(page$has_table)
  expect_equal(page$n_body_rows, 2L)
  rows <- parse_injury_rows(page$rows)
  expect_equal(nrow(rows), 2L)
  expect_equal(rows$relinquished[1], "Nikola Jokic")
  expect_equal(normalize_player_name(rows$relinquished[1]),
               normalize_player_name("Nikola Jokić"))
  blocked <- parse_injury_page(
    "<html><head><title>One moment, please...</title></head></html>")
  expect_true(blocked$challenge)
  empty <- parse_injury_page(
    "<html><body>No results found.</body></html>")
  expect_true(empty$no_results)
})

test_that("ESPN fallback events: ongoing candidate and status map", {
  expect_equal(espn_injury_type_status("Day-To-Day")$type,
               "injury_dtd")
  expect_equal(espn_injury_type_status("Out")$type, "other")
  expect_true(is.na(espn_injury_type_status("Out")$status))
  events <- data.frame(
    date = as.Date("2026-12-21"), type = "other",
    status = NA_character_,
    notes = "Brazile (thumb) is out.",
    team_nickname = "Nuggets", name_acquired = NA_character_,
    name_relinquished = "trevon brazile",
    ongoing_candidate = TRUE, stringsAsFactors = FALSE)
  # Window starting after the ESPN update: still shown, ongoing.
  got <- player_injury_events(events, "Trevon Brazile",
                              as.Date("2026-12-22"),
                              as.Date("2027-01-04"))
  expect_equal(length(got), 1L)
  expect_true(got[[1]]$ongoing_at_window_start)
  # Window that ended before the update: not shown.
  got2 <- player_injury_events(events, "Trevon Brazile",
                               as.Date("2026-12-01"),
                               as.Date("2026-12-07"))
  expect_equal(length(got2), 0L)
})

test_that("schedule payload: extended game rows, season fixed, team filter", {
  feats <- data.frame(
    game_id_nba = NA_character_, game_id_espn = c("e1", "e1", "e2"),
    Season = "2026-27", season_phase = "regular",
    tipoff_utc = as.POSIXct(c("2026-12-22 03:00", "2026-12-22 03:00",
                              "2026-12-25 03:00"), tz = "UTC"),
    Date = as.Date(c("2026-12-21", "2026-12-21", "2026-12-24")),
    Team = c("Los Angeles Lakers", "Indiana Pacers",
             "Los Angeles Lakers"),
    team_tricode = c("LAL", "IND", "LAL"),
    Opponent = c("Indiana Pacers", "Los Angeles Lakers",
                 "Indiana Pacers"),
    opponent_tricode = c("IND", "LAL", "IND"),
    Location = c("Home", "Away", "Home"),
    is_neutral_site = FALSE, Venue = "Crypto.com Arena",
    City = "Los Angeles", Latitude = 34.043, Longitude = -118.2673,
    TZ = "America/Los_Angeles", Rest = c(1, 0, 2),
    rest_reason = NA_character_, hours_since_prev_tipoff = 49,
    Distance_direct_km = 1337, Distance_direct = 831,
    `Shift (hrs)` = -1, `Direction (E/W)` = "West",
    rest_advantage_days = c(1, -1, NA), rest_advantage_hours = 25,
    travel_advantage_km = -1324, tz_advantage_hours = -1,
    opponent_rest_days = c(0, 1, NA),
    score_for = c(109L, 108L, NA_integer_),
    score_against = c(108L, 109L, NA_integer_),
    margin = c(1L, -1L, NA_integer_),
    `W/L` = c("W", "L", NA),
    games_in_prev_7d_incl = 4L, games_in_prev_14d_incl = 6L,
    games_in_next_7d_incl = 3L, games_in_next_14d_incl = 7L,
    back_to_backs_in_prev_14d = 1L,
    cumulative_travel_km_7d = 4911.2,
    cumulative_travel_km_14d = 6810.2,
    is_three_in_four = TRUE, is_four_in_six = TRUE,
    venue_elevation_m = 71L, elevation_change_m = -1538L,
    is_high_altitude_venue = FALSE,
    check.names = FALSE, stringsAsFactors = FALSE)
  payload <- schedule_payload(feats, 2026L,
                              v1_meta("req_test", "snap-sched"),
                              snapshot_id = "snap-sched")
  d <- payload$data
  expect_equal(d$season, 2026L)
  expect_equal(d$season_label, "2026-27")
  expect_true(is.na(d$team))
  expect_equal(d$games_count, 3L)
  g <- Filter(function(x) x$team == "LAL" && x$score_for %in% 109L,
              d$games)[[1]]
  expect_equal(g$season, 2026L)  # was null: label through int_or_null
  expect_equal(g$season_label, "2026-27")
  expect_equal(g$team_name, "Los Angeles Lakers")
  expect_equal(g$opponent_name, "Indiana Pacers")
  expect_equal(g$score_for, 109L)
  expect_equal(g$score_against, 108L)
  expect_equal(g$margin, 1L)
  expect_equal(g$result, "W")
  expect_equal(g$opponent_rest_days, 0)
  expect_equal(g$venue_lat, 34.043)
  expect_equal(g$venue_lon, -118.2673)
  expect_equal(g$games_in_next_7d_incl, 3L)
  expect_equal(g$games_in_next_14d_incl, 7L)
  # Unplayed: null scores/result in JSON, never 0 or {}.
  unplayed <- Filter(function(x) is.na(x$score_for), d$games)[[1]]
  expect_true(is.na(unplayed$result))
  json <- jsonlite::toJSON(payload, auto_unbox = TRUE, na = "null")
  expect_true(grepl('"score_for": ?null', json))
  expect_true(grepl('"season": ?2026', json))
  expect_false(grepl('"season": ?\\{\\}', json))
  lal <- schedule_payload(feats, 2026L, v1_meta("req_test", "snap-sched"),
                          team = "LAL", snapshot_id = "snap-sched")
  expect_equal(lal$data$games_count, 2L)
  expect_true(all(vapply(lal$data$games, `[[`, "", "team") == "LAL"))
})

test_that("player game logs: box line mapped, opponent, rest, team filter", {
  raw <- data.frame(
    player_id = c(1630559, 1630559, 1630559, 999),
    player_name = c("Austin Reaves", "Austin Reaves",
                    "Austin Reaves", "Other Guy"),
    team_abbreviation = c("LAL", "LAL", "LAL", "DEN"),
    game_id = c("0022600001", "0022600002", "0022600003",
                "0022600001"),
    game_date = c("2026-12-19", "2026-12-21", "2026-12-22",
                  "2026-12-19"),
    matchup = c("LAL vs. IND", "LAL @ DEN", "LAL @ PHX",
                "DEN @ LAL"),
    min = c("37:00", "30:30", "20:00", "10:00"),
    pts = c(25, 18, 9, 4), fgm = c(9, 6, 3, 2), fga = c(16, 14, 8, 5),
    fg3m = c(3, 2, 1, 0), fg3a = c(7, 6, 3, 1),
    ftm = c(4, 4, 2, 0), fta = c(5, 4, 2, 0),
    oreb = c(1, 0, 1, 0), dreb = c(5, 4, 2, 3),
    reb = c(6, 4, 3, 3), ast = c(7, 5, 2, 1),
    stl = c(1, 2, 0, 0), blk = c(0, 1, 0, 1),
    tov = c(3, 2, 1, 1), pf = c(2, 3, 4, 2),
    plus_minus = c(8, -4, NA, -8),
    stringsAsFactors = FALSE)
  logs <- map_player_logs(raw)
  reaves_logs <- logs[logs$player_id == "1630559", ]
  expect_equal(reaves_logs$opponent, c("IND", "DEN", "PHX"))
  expect_equal(reaves_logs$is_home, c(TRUE, FALSE, FALSE))
  expect_equal(reaves_logs$fgm, c(9, 6, 3))
  expect_equal(logs$opponent[logs$team == "DEN"], "LAL")
  loaded <- list(logs = logs, source_snapshot_id = "snap-logs",
                 logs_through = as.Date("2026-12-22"))
  payload <- player_game_logs_payload(loaded, 2026L,
                                      v1_meta("req_test", "snap-logs"))
  d <- payload$data
  expect_equal(d$season, 2026L)
  expect_equal(d$season_label, "2026-27")
  expect_true(is.na(d$team))
  expect_equal(d$logs_count, 4L)
  reaves <- Filter(function(r) r$player_id == "1630559", d$logs)
  expect_equal(reaves[[1]]$player_name, "Austin Reaves")
  expect_equal(reaves[[1]]$date, "2026-12-19")
  expect_equal(reaves[[1]]$opponent, "IND")
  expect_true(reaves[[1]]$is_home)
  expect_equal(reaves[[1]]$minutes, 37)
  expect_equal(reaves[[1]]$pts, 25L)
  expect_equal(reaves[[1]]$fg3m, 3L)
  expect_equal(reaves[[1]]$plus_minus, 8L)
  expect_true(is.na(reaves[[1]]$rest_days))  # first appearance
  expect_equal(reaves[[2]]$rest_days, 1L)    # 19th -> 21st
  expect_equal(reaves[[3]]$rest_days, 0L)    # back-to-back
  expect_true(is.na(reaves[[3]]$plus_minus))
  json <- jsonlite::toJSON(payload, auto_unbox = TRUE, na = "null")
  expect_true(grepl('"plus_minus": ?null', json))
  expect_true(grepl('"rest_days": ?null', json))
  den <- player_game_logs_payload(loaded, 2026L,
                                  v1_meta("req_test", "snap-logs"),
                                  team = "DEN")
  expect_equal(den$data$logs_count, 1L)
  expect_equal(den$data$logs[[1]]$team, "DEN")
  # A raw frame without the box-score columns still maps: NA, not error.
  thin <- map_player_logs(raw[, c("player_id", "player_name",
                                  "team_abbreviation", "game_date",
                                  "min", "pts")])
  expect_true(all(is.na(thin$fgm)))
  expect_true(all(is.na(thin$opponent)))
})
