# The injury routes on a small, made-up report.
source(file.path("..", "..", "R", "v1.R"))
source(file.path("..", "..", "R", "injuries.R"))

report_rows <- function() {
  row <- function(date, team, opp, home, player, id, status, reason,
                  type = "injury", since = NA, missed = NA, filed = TRUE,
                  time = paste0(date, "T23:30:00Z")) {
    data.frame(
      Season = 2026L, Date = as.Date(date), Team = team, Opponent = opp,
      Location = if (home) "Home" else "Away", Filed = filed,
      Player = player, PlayerID = id, Status = status, Reason = reason,
      Type = if (is.na(player)) NA else type, OutSince = as.Date(since),
      MissedBefore = as.integer(missed),
      ReportTime = as.POSIXct(time, format = "%Y-%m-%dT%H:%M:%SZ",
                              tz = "UTC"),
      Source = "archive", stringsAsFactors = FALSE)
  }
  rbind(
    row("2026-12-20", "GSW", "LAC", FALSE, "Moses Moody", "11", "Out",
        "Knee Surgery", since = "2026-10-21", missed = 27),
    row("2026-12-20", "GSW", "LAC", FALSE, "Stephen Curry", "30", "Out",
        "Elbow", since = "2026-12-20", missed = 0),
    row("2026-12-20", "LAC", "GSW", TRUE, NA, NA, NA, NA),
    row("2026-12-23", "GSW", "DEN", TRUE, "Moses Moody", "11", "Out",
        "Knee Surgery", since = "2026-10-21", missed = 28),
    row("2026-12-23", "GSW", "DEN", TRUE, "Stephen Curry", "30",
        "Available", "Elbow"),
    row("2026-12-23", "GSW", "DEN", TRUE, "Two Way", "77", "Out",
        "G League - Two-Way", "g_league", "2026-12-23", 0),
    row("2026-12-23", "DEN", "GSW", FALSE, "Cam Johnson", "23",
        "Questionable", "Illness"),
    row("2026-12-26", "GSW", "LAC", TRUE, NA, NA, NA, NA, filed = FALSE),
    row("2026-12-26", "LAC", "GSW", FALSE, "Ivica Zubac", "40", "Out",
        "Ankle Sprain", since = "2026-12-26", missed = 0))
}
loaded <- function() {
  rows <- report_rows()
  list(rows = rows, report_time = max(rows$ReportTime),
       source_snapshot_id = "injury-report-test")
}
meta <- function() injury_meta("req_test", loaded(), 2026L)
by_team <- function(x) stats::setNames(x, vapply(x, `[[`, "", "team"))

test_that("one entry per team and game, unknown is not empty", {
  d <- injury_report_payload(loaded(), 2026L, meta())$data
  expect_equal(d$games_count, 6L)
  lac <- Filter(function(g) g$team == "LAC", d$games)
  expect_true(lac[[1]]$filed)          # filed, nobody listed
  expect_equal(lac[[1]]$players, list())
  gsw <- Filter(function(g) g$team == "GSW" & g$date == "2026-12-26",
                d$games)[[1]]
  expect_false(gsw$filed)              # not filed, unknown
  json <- jsonlite::toJSON(d, auto_unbox = TRUE, na = "null")
  expect_true(grepl('"players":[]', json, fixed = TRUE))
  expect_true(grepl('"out_since":null', json, fixed = TRUE))
  expect_false(grepl("NaN|\"NA\"", json))

  one <- injury_report_payload(loaded(), 2026L, meta(), "GSW",
                               as.Date("2026-12-23"))$data
  expect_equal(one$games_count, 1L)
  p <- one$games[[1]]$players
  expect_equal(p$status[p$player == "Stephen Curry"], "Available")
  expect_equal(p$missed_before[p$player == "Moses Moody"], 28L)
  expect_true(one$games[[1]]$is_home)
})

test_that("current: the newest filed game of each team", {
  d <- injury_current_payload(loaded(), meta(),
                              today = as.Date("2026-12-26"))$data
  t <- by_team(d$teams)
  expect_equal(names(t), c("DEN", "GSW", "LAC"))
  # Golden State has not filed for the 26th: the last list, marked.
  expect_equal(t$GSW$date, "2026-12-23")
  expect_false(t$GSW$next_game)
  expect_equal(t$GSW$not_filed_yet, "2026-12-26")
  expect_equal(t$LAC$date, "2026-12-26")
  expect_true(t$LAC$next_game)
  expect_true(is.na(t$LAC$not_filed_yet))
  only <- injury_current_payload(loaded(), meta(), "DEN",
                                 as.Date("2026-12-26"))$data
  expect_equal(only$teams_count, 1L)
})

test_that("players route: absences in the window, true to each game", {
  feats <- data.frame(
    team_tricode = "GSW", Date = as.Date(c("2026-12-20", "2026-12-23")),
    tipoff_utc = as.POSIXct(c("2026-12-21 03:00", "2026-12-24 03:00"),
                            tz = "UTC"),
    Latitude = 37.77, Longitude = -122.39, Distance_direct_km = 0,
    `Shift (hrs)` = 0, Rest = 1, rest_reason = NA_character_,
    check.names = FALSE, stringsAsFactors = FALSE)
  logs <- list(
    logs = data.frame(
      player_id = 30L, player = "Stephen Curry", team = "GSW",
      game_id_nba = NA_character_, game_date = as.Date("2026-12-23"),
      minutes = 31, points = NA_real_, stringsAsFactors = FALSE),
    source_snapshot_id = "synthetic", logs_through = as.Date("2026-12-23"))
  d <- players_road_trip_payload(
    feats, logs, "GSW", as.Date("2026-12-20"), 7L, meta(), loaded())$data
  curry <- d$players[[1]]$injuries
  expect_length(curry, 1L)
  expect_equal(curry[[1]]$status, "Out")
  expect_equal(curry[[1]]$last_date, "2026-12-20")   # played on the 23rd
  # Hurt all season, no appearance: listed all the same.
  extra <- d$injuries$not_on_roster_yet
  expect_equal(extra[[1]]$player, "Moses Moody")
  expect_equal(extra[[1]]$injuries[[1]]$date, "2026-10-21")
  expect_true(extra[[1]]$injuries[[1]]$ongoing_at_window_start)
  expect_length(extra, 1L)                           # no G League

  gone <- v1_error(502, "upstream_unavailable", "x", "req_test")
  d <- players_road_trip_payload(
    feats, logs, "GSW", as.Date("2026-12-20"), 7L, meta(), gone)$data
  expect_false(d$injuries$coverage$available)
  json <- jsonlite::toJSON(d, auto_unbox = TRUE, na = "null")
  expect_true(grepl('"injuries":[]', json, fixed = TRUE))
  expect_true(grepl('"not_on_roster_yet":[]', json, fixed = TRUE))
})

test_that("the report is checked against the box scores", {
  rows <- report_rows()[1:7, ]
  feats <- data.frame(Date = c("2026-12-20", "2026-12-23"),
                      team_tricode = "GSW", score_for = 110)
  logs <- data.frame(player_id = 30L, game_date = "2026-12-23",
                     minutes = 31)
  ok <- check_injury_report(rows, logs, feats)
  expect_true(ok$ok)
  expect_equal(ok$out, 4L)
  # Curry was out on the 20th: a box score for that night is a conflict.
  logs$game_date <- "2026-12-20"
  bad <- check_injury_report(rows, logs, feats)
  expect_false(bad$ok)
  expect_equal(bad$examples, "2026-12-20 GSW Stephen Curry")
  # A played game without a list is a conflict too.
  feats <- rbind(feats, data.frame(Date = "2026-12-22",
                                   team_tricode = "GSW", score_for = 99))
  logs$game_date <- "2026-12-23"
  expect_false(check_injury_report(rows, logs, feats)$ok)
})

test_that("a report that cannot be refreshed is served with its age", {
  season <- airball_current_season()
  asked <- list()
  answer <- function(...) {
    asked[[length(asked) + 1L]] <<- list(...)
    stop("no connection")
  }
  testthat::local_mocked_bindings(nba_injury_report = answer,
                                  .package = "airball")
  checked <- TRUE
  read_cached_table <<- function(kind, season) {
    list(data = report_rows(), entry = list(live_check = checked))
  }
  on.exit({
    rm(list = ls(.report_cache), envir = .report_cache)
    source(file.path("..", "..", "R", "v1.R"))
  })
  got <- suppressMessages(load_injury_report(season, "req_test"))
  expect_equal(nrow(got$rows), nrow(report_rows()))
  expect_equal(iso_utc(got$report_time), "2026-12-26T23:30:00Z")
  expect_true(asked[[1]]$live)
  # Served from memory within ten minutes.
  suppressMessages(load_injury_report(season, "req_test"))
  expect_length(asked, 1L)
  # The PDF reader failed the daily check: no live report.
  rm(list = ls(.report_cache), envir = .report_cache)
  checked <- FALSE
  suppressMessages(load_injury_report(season, "req_test"))
  expect_false(asked[[2]]$live)
  # Nothing saved and nothing to read: an error, not an empty list.
  rm(list = ls(.report_cache), envir = .report_cache)
  read_cached_table <<- function(kind, season) NULL
  err <- suppressMessages(load_injury_report(season, "req_test"))
  expect_true(is_v1_error(err))
  expect_equal(err$status, 502L)
})

test_that("a list without players stays empty after the csv cache", {
  env <- environment(load_injury_report)
  old <- env$read_cached_table
  on.exit(assign("read_cached_table", old, envir = env))
  rm(list = ls(.report_cache), envir = .report_cache)
  assign("read_cached_table", function(kind, season) {
    rows <- report_rows()
    for (nm in c("Player", "PlayerID", "Status", "Reason", "Type")) {
      rows[[nm]][is.na(rows[[nm]])] <- ""
    }
    rows$Season <- 2024L
    list(data = rows, entry = list(live_check = TRUE))
  }, envir = env)
  d <- injury_report_payload(load_injury_report(2024L, "t"), 2024L,
                             meta(), "LAC", as.Date("2026-12-20"))$data
  expect_equal(d$games[[1]]$players, list())
  rm(list = ls(.report_cache), envir = .report_cache)
})
