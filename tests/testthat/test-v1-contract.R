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

test_that("leg totals are null + incomplete_window, never partial sums", {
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
  expect_null(missing$total_travel_km)
  expect_null(missing$total_travel_mi)
  expect_true(missing$total_travel_incomplete)
  expect_equal(missing$total_travel_null_reason, "incomplete_window")
  expect_null(missing$net_tz_shift_hours)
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
