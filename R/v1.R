# airball_api /v1 logic.
#
# Pure validation + response-shaping functions, kept out of plumber.R so
# they are testable without HTTP and without live upstream data.
# Basketball calculations stay in airball; this file only reshapes
# airball::compute_travel_features() / nba_travel() output.
#
# Contract: ~/workspace/nba-suite/data-contracts.md (v0.1 draft) and the
# proposed /v1 contract in airball-api/README.md. Rules honoured here:
# unknown = JSON null (never 0/""), ISO dates, UTC datetimes with Z,
# meta/provenance + request_id on every response, structured errors,
# ETag + Cache-Control per data-contracts section 7.
# Schedule/load only: no win probability anywhere in v1.

API_VERSION <- "v1"
SCHEMA_VERSION <- "1.0.0"
FEATURE_SET_VERSION <- "1.0.0"

TEAM_TRICODES <- c("ATL", "BKN", "BOS", "CHA", "CHI", "CLE", "DAL",
                   "DEN", "DET", "GSW", "HOU", "IND", "LAC", "LAL",
                   "MEM", "MIA", "MIL", "MIN", "NOP", "NYK", "OKC",
                   "ORL", "PHI", "PHX", "POR", "SAC", "SAS", "TOR",
                   "UTA", "WAS")

new_request_id <- function() {
  paste0("req_", format(Sys.time(), "%Y%m%d%H%M%S", tz = "UTC"), "_",
         paste(sample(c(letters, 0:9), 8, replace = TRUE), collapse = ""))
}

iso_utc <- function(x = Sys.time()) {
  format(as.POSIXct(x, tz = "UTC"), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
}

airball_version <- function() {
  v <- tryCatch(as.character(utils::packageVersion("airball")),
                error = function(e) NA_character_)
  if (length(v) != 1L || is.na(v)) NULL else v
}

# meta block carried by every /v1 response. data_last_verified stays
# null until Jose's local live-CDN verification succeeds [VERIFY].
v1_meta <- function(request_id, source_snapshot_id = NULL,
                    venue_table_version = NULL, is_provisional = TRUE) {
  list(
    api_version = API_VERSION,
    schema_version = SCHEMA_VERSION,
    feature_set_version = FEATURE_SET_VERSION,
    airball_version = airball_version(),
    venue_table_version = venue_table_version,
    source_snapshot_id = source_snapshot_id,
    data_source = "NBA CDN schedule (current season) / hoopR loaders (history)",
    data_last_verified = NULL,
    is_provisional = is_provisional,
    generated_at = iso_utc(),
    request_id = request_id
  )
}

# Structured error envelope (data-contracts section 6). Returns a list
# with $status so plumber handlers can set res$status; never leaks raw
# R error text to clients.
v1_error <- function(status, code, message, request_id, details = NULL) {
  list(status = as.integer(status),
       body = list(error = list(code = code, message = message,
                                details = details,
                                request_id = request_id)))
}

# --- validation -----------------------------------------------------------

validate_team <- function(team, request_id) {
  team <- toupper(trimws(as.character(team %||% "")))
  if (!team %in% TEAM_TRICODES) {
    return(v1_error(404, "team_not_found",
                    paste0("Unknown team tricode: ", team),
                    request_id, details = list(team = team)))
  }
  team
}

validate_date <- function(x, param, request_id) {
  d <- suppressWarnings(as.Date(as.character(x %||% "")))
  if (length(d) != 1L || is.na(d) ||
      !grepl("^\\d{4}-\\d{2}-\\d{2}$", as.character(x))) {
    return(v1_error(400, "invalid_parameter",
                    paste0("Parameter `", param,
                           "` must be an ISO date YYYY-MM-DD."),
                    request_id, details = list(parameter = param)))
  }
  d
}

validate_days <- function(days, request_id) {
  n <- suppressWarnings(as.integer(days %||% 14L))
  if (length(n) != 1L || is.na(n) || n < 7L || n > 31L) {
    return(v1_error(400, "invalid_window",
                    "Parameter `days` must be an integer between 7 and 31.",
                    request_id, details = list(parameter = "days")))
  }
  n
}

# Accepts season start year (2026) or label (2026-27); returns start year.
validate_season <- function(season, request_id) {
  s <- trimws(as.character(season %||% ""))
  year <- if (grepl("^\\d{4}$", s)) {
    as.integer(s)
  } else if (grepl("^\\d{4}-\\d{2}$", s)) {
    as.integer(substr(s, 1, 4))
  } else {
    NA_integer_
  }
  current <- airball_current_season()
  if (is.na(year) || year < 1946L || year > current) {
    return(v1_error(422, "season_not_available",
                    paste0("Season not available: ", s),
                    request_id, details = list(season = s)))
  }
  year
}

airball_current_season <- function(today = Sys.Date()) {
  y <- as.integer(format(today, "%Y"))
  m <- as.integer(format(today, "%m"))
  if (m >= 10L) y else y - 1L
}

is_v1_error <- function(x) is.list(x) && !is.null(x$status) && !is.null(x$body$error)

`%||%` <- function(a, b) if (is.null(a) || length(a) == 0L) b else a

# --- caching --------------------------------------------------------------

# ETag from snapshot + path + query (data-contracts section 7). Simple
# stable hash; not cryptographic, only a cache validator.
v1_etag <- function(source_snapshot_id, path, query = "") {
  raw <- paste(source_snapshot_id %||% "no-snapshot", path, query, sep = "|")
  bytes <- charToRaw(enc2utf8(raw))
  h <- 5381
  for (b in as.integer(bytes)) h <- (h * 33 + b) %% 2147483647
  sprintf('"%s-%d"', API_VERSION, h)
}

v1_cache_control <- function(season = NULL) {
  if (!is.null(season) && season < airball_current_season()) {
    "public, max-age=3600"
  } else {
    "public, max-age=300"
  }
}

# --- data seam ------------------------------------------------------------
# Tests/CI inject a frozen synthetic fixture via AIRBALL_API_FIXTURE
# (path to a scheduleLeagueV2-shaped JSON). Production leaves it unset
# and airball fetches. Upstream failure -> 502 upstream_unavailable
# (snapshot_not_ready semantics: never fabricate freshness).
# In-process cache: loading a full season (hoopR download + feature
# compute for 30 teams) takes long enough to hit Render's edge
# timeout on a cold instance. Cache per season; current season
# refreshes every 6 hours, past seasons never change. Stale entry
# is served if a refresh fails, with provenance unchanged.
.feature_cache <- new.env(parent = emptyenv())
.warm_state <- new.env(parent = emptyenv())
.warm_state$warming <- FALSE
.warm_state$last_warm_at <- NULL
.warm_state$last_warm_error <- NULL

# --- precomputed season cache (data/cache/) -------------------------------
# Past games never change, so season tables are precomputed into
# data/cache/*.csv by scripts/build_cache.R (daily GitHub Actions job
# for the current season; backfill 2018-19 onward committed). The API
# reads those files first and only falls back to a live hoopR fetch
# when a file is missing, or the current-season file is >48h old and
# a live refresh succeeds. Provenance snapshot ids name the cache
# generation date, never pretend to be live. AIRBALL_API_CACHE=0
# disables. Free: GitHub repo storage + Actions minutes.
.cache_manifest <- new.env(parent = emptyenv())

cache_dir <- function() {
  d <- Sys.getenv("AIRBALL_API_CACHE_DIR", "data/cache")
  if (dir.exists(d)) d else NULL
}

cache_manifest <- function() {
  if (!is.null(.cache_manifest$value)) return(.cache_manifest$value)
  d <- cache_dir(); if (is.null(d)) return(NULL)
  f <- file.path(d, "manifest.json")
  if (!file.exists(f)) return(NULL)
  m <- tryCatch(jsonlite::fromJSON(f, simplifyVector = FALSE),
                error = function(e) NULL)
  .cache_manifest$value <- m
  m
}

# Read one cached table, restoring Date/POSIXct/logical columns.
read_cached_table <- function(kind, season) {
  if (Sys.getenv("AIRBALL_API_CACHE", "1") == "0") return(NULL)
  m <- cache_manifest(); if (is.null(m)) return(NULL)
  entry <- m$seasons[[as.character(season)]][[kind]]
  if (is.null(entry) || is.null(entry$file)) return(NULL)
  f <- file.path(cache_dir(), entry$file)
  if (!file.exists(f)) return(NULL)
  df <- tryCatch(utils::read.csv(f, stringsAsFactors = FALSE,
                                 check.names = FALSE),
                 error = function(e) NULL)
  if (is.null(df) || !nrow(df)) return(NULL)
  for (nm in names(df)) {
    x <- df[[nm]]
    if (!is.character(x)) next
    vals <- x[!is.na(x) & nzchar(x)]
    if (length(vals) && all(grepl("^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}Z$", vals)))
      df[[nm]] <- as.POSIXct(x, format = "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
    else if (length(vals) && all(grepl("^\\d{4}-\\d{2}-\\d{2}$", vals)) &&
             grepl("date|Date|Seen|seen", nm))
      df[[nm]] <- as.Date(x)
    else if (length(vals) && all(vals %in% c("TRUE", "FALSE")))
      df[[nm]] <- x == "TRUE"
  }
  generated <- m$seasons[[as.character(season)]]$generated_at %||% m$generated_at
  list(data = df, entry = entry, generated_at = generated,
       age_hours = as.numeric(difftime(
         Sys.time(),
         as.POSIXct(generated, format = "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
         units = "hours")))
}

# Additive health signal: is the season data cached, and is a
# startup warm in flight? Lets clients (and the report loader)
# explain a slow first request instead of guessing.
cache_status <- function(season = airball_current_season()) {
  key <- as.character(season)
  list(
    season = as.integer(season),
    warming = isTRUE(.warm_state$warming),
    schedule_cached = !is.null(.feature_cache[[key]]),
    player_logs_cached = !is.null(.player_cache[[key]]),
    last_warm_at = .warm_state$last_warm_at,
    last_warm_error = .warm_state$last_warm_error
  )
}

load_feature_table <- function(season, request_id) {
  fixture <- Sys.getenv("AIRBALL_API_FIXTURE", "")
  if (!nzchar(fixture)) {
    key <- as.character(season)
    hit <- .feature_cache[[key]]
    ttl <- if (season >= airball_current_season()) 6 * 3600 else Inf
    if (!is.null(hit) &&
        as.numeric(difftime(Sys.time(), hit$loaded_at, units = "secs")) < ttl) {
      return(hit$value)
    }
  }
  if (!nzchar(fixture)) {
    cached <- read_cached_table("features", season)
    fresh_enough <- !is.null(cached) &&
      (season < airball_current_season() || cached$age_hours <= 48)
    if (fresh_enough) {
      result <- list(
        features = cached$data,
        source_snapshot_id = paste0("cached-features-", season, "-",
                                    cached$generated_at, "-",
                                    nrow(cached$data), "rows"),
        is_provisional = season >= airball_current_season(),
        venue_table_version = cached$entry$venue_table_version)
      .feature_cache[[as.character(season)]] <-
        list(value = result, loaded_at = Sys.time())
      return(result)
    }
  }
  message("airball_api: loading schedule features for season ",
          season, " (request ", request_id, ")")
  load_started <- Sys.time()
  result <- tryCatch({
    if (nzchar(fixture)) {
      text <- paste(readLines(fixture, warn = FALSE), collapse = "\n")
      games <- airball::parse_schedule_cdn(text)
      list(features = airball::compute_travel_features(games),
           source_snapshot_id = "synthetic-fixture",
           is_provisional = TRUE)
    } else {
      feats <- airball::nba_travel(start_season = season,
                                   end_season = season)
      # Stamp the snapshot actually served: season + load instant +
      # row count. Cached copies keep their original stamp, so the
      # id changes only when data is reloaded (6-hourly in season).
      list(features = feats,
           source_snapshot_id = paste0(
             "hoopr-schedule-", season, "-",
             format(Sys.time(), "%Y%m%dT%H%M%SZ", tz = "UTC"),
             "-", nrow(feats), "rows"),
           is_provisional = season >= airball_current_season())
    }
  }, error = function(e) e)
  if (inherits(result, "error")) {
    message("load_feature_table failed: ", conditionMessage(result))
    return(v1_error(502, "upstream_unavailable",
                    "Schedule data source failed; retry later.",
                    request_id,
                    details = list(last_good_snapshot_id = NULL,
                                   upstream_message =
                                     conditionMessage(result))))
  }
  message("airball_api: schedule features ready for season ",
          season, " in ",
          round(as.numeric(difftime(Sys.time(), load_started,
                                    units = "secs")), 1),
          "s; snapshot ", result$source_snapshot_id %||% "none")
  result$venue_table_version <-
    attr(result$features, "venue_table_version") %||% NULL
  if (!nzchar(fixture)) {
    .feature_cache[[as.character(season)]] <-
      list(value = result, loaded_at = Sys.time())
  }
  result
}

# Legacy /nba_travel etc. route through the same per-season cache
# as /v1. Before 2026-12-23 they called airball::nba_travel()
# directly: every historical request refetched hoopR and recomputed
# all 30 teams, timing out at Render's edge (~110s) and hanging
# health checks on the single R thread. Features are grouped by
# team and season in airball, so combining cached per-season
# tables gives identical rows to one multi-season call.
legacy_travel_cached <- function(start_season = NULL,
                                 end_season = NULL, team = NULL) {
  current <- airball_current_season()
  if (is.null(end_season)) end_season <- current
  if (is.null(start_season)) start_season <- end_season
  start_season <- as.integer(start_season)
  end_season <- as.integer(end_season)
  if (is.na(start_season) || is.na(end_season) ||
      start_season > end_season) {
    stop("`start_season` must be <= `end_season`.", call. = FALSE)
  }
  frames <- lapply(seq.int(start_season, end_season), function(s) {
    loaded <- load_feature_table(s, "legacy")
    if (!is.null(loaded$status) && identical(loaded$status, 502L)) {
      stop("Schedule data source failed for season ", s, ": ",
           loaded$body$error$details$upstream_message %||% "unknown",
           call. = FALSE)
    }
    loaded$features
  })
  out <- do.call(rbind, frames)
  if (!is.null(team) && nzchar(team)) {
    out <- out[out$Team %in% team | out$team_tricode %in% team, ]
    if (!nrow(out)) {
      stop("No rows for team(s): ", paste(team, collapse = ", "),
           ". Use full names (\"Los Angeles Lakers\") or tricodes (\"LAL\").",
           call. = FALSE)
    }
  }
  out <- out[order(out$Team, out$tipoff_utc), ]
  rownames(out) <- NULL
  out
}

# --- response shaping -----------------------------------------------------

num_or_null <- function(x) {
  if (length(x) != 1L || is.na(x)) NULL else round(as.numeric(x), 1)
}
int_or_null <- function(x) {
  if (length(x) != 1L || is.na(x)) NULL else as.integer(x)
}
chr_or_null <- function(x) {
  if (length(x) != 1L || is.na(x) || !nzchar(as.character(x))) NULL
  else as.character(x)
}

bool_or_null <- function(x) {
  if (length(x) != 1L || is.na(x)) NULL else isTRUE(x)
}

# Typed-NA variants for fields added 2026-12-24 (schedule / game-log
# routes): a NULL list element serialises as {} under jsonlite, a
# typed NA serialises as JSON null (serializer na = "null"), which
# is what the contract promises. Older fields keep *_or_null for
# shape compatibility with existing clients/tests.
num_or_na <- function(x) {
  if (length(x) != 1L || is.na(x)) NA_real_ else round(as.numeric(x), 1)
}
int_or_na <- function(x) {
  if (length(x) != 1L || is.na(x)) NA_integer_ else as.integer(x)
}
chr_or_na <- function(x) {
  if (length(x) != 1L || is.na(x) || !nzchar(as.character(x))) {
    NA_character_
  } else {
    as.character(x)
  }
}
# Coordinates need more than num_or_null's 1 decimal place.
coord_or_na <- function(x) {
  if (length(x) != 1L || is.na(x)) NA_real_ else round(as.numeric(x), 4)
}

# Engine Season is the label "2026-27" (older tables may carry the
# start year). season = start-year integer, season_label = label;
# running the label through int_or_null() was why season was null
# in every /v1 game row (found 2026-12-24).
season_start_year <- function(x) {
  if (length(x) != 1L || is.na(x)) return(NA_integer_)
  s <- trimws(as.character(x))
  if (grepl("^\\d{4}", s)) as.integer(substr(s, 1, 4)) else NA_integer_
}
season_label_for <- function(x) {
  year <- season_start_year(x)
  if (is.na(year)) return(NA_character_)
  if (is.character(x) && grepl("^\\d{4}-\\d{2}$", trimws(x))) {
    trimws(x)
  } else {
    sprintf("%d-%02d", year, (year + 1L) %% 100L)
  }
}

# Vector variants for the full-season payloads: rows ship as a
# data.frame, not a list of lists, because jsonlite serialises a
# data.frame ~100x faster (measured 2026-12-24: 2,462 game rows
# took 71s as a list live, 0.2s as a frame locally; all-teams
# game logs timed out). JSON shape is identical: array of row
# objects, NA -> null.
col_vec <- function(df, name) {
  if (name %in% names(df)) df[[name]] else rep(NA, nrow(df))
}
num_vec <- function(x) round(suppressWarnings(as.numeric(x)), 1)
int_vec <- function(x) suppressWarnings(as.integer(x))
chr_vec <- function(x) {
  x <- as.character(x); x[!is.na(x) & !nzchar(x)] <- NA_character_; x
}
bool_vec <- function(x) {
  out <- rep(NA, length(x)); ok <- !is.na(x); out[ok] <- as.logical(x[ok]); out
}
coord_vec <- function(x) round(suppressWarnings(as.numeric(x)), 4)

# Internal join key for a game, mirroring airball's game_key
# (travel_features.R): hoopR fallback rows may have game_id_nba = NA,
# so key on whichever ID is present, prefixed so an NBA ID can never
# collide with an ESPN ID. NA only when both IDs are missing.
game_key <- function(game_id_nba, game_id_espn) {
  nba <- as.character(game_id_nba)
  espn <- as.character(game_id_espn)
  ifelse(!is.na(nba) & nzchar(nba), paste0("nba:", nba),
         ifelse(!is.na(espn) & nzchar(espn), paste0("espn:", espn),
                NA_character_))
}

# The contract's game_id: NBA ID when present, else the ESPN ID, so
# fallback-sourced rows never serve a null identity. The separate
# game_id_nba / game_id_espn fields stay truthful (null when absent)
# and meta provenance names the source actually used.
display_game_id <- function(game_id_nba, game_id_espn) {
  chr_or_null(game_id_nba) %||% chr_or_null(game_id_espn)
}

# One Contract-B-shaped row from a compute_travel_features() row.
# Engine-emitted Contract B columns (rest advantage, density, altitude;
# 2026-12-12 afternoon increment) are preferred; the opponent-rest
# lookup remains as fallback for older feature tables. Fields that are
# genuinely missing are null with a reason, never 0.
game_row <- function(r, opp_rest = NA_real_) {
  rest <- num_or_null(r$Rest)
  null_reasons <- list()
  if (is.null(rest)) {
    null_reasons$rest_days_calendar <-
      chr_or_null(r$rest_reason) %||% "unknown"
  }
  # Additive fields (2026-12-24, Game Density web): names, scores,
  # opponent rest, venue coordinates. Engine columns preferred;
  # opponent rest falls back to the caller's lookup. Unplayed games
  # carry NA scores/margin/result (JSON null), never 0.
  score_for <- int_or_na(r$score_for)
  score_against <- int_or_na(r$score_against)
  result <- chr_or_na(r[["W/L"]])
  if (is.na(result) && !is.na(score_for) && !is.na(score_against)) {
    result <- if (score_for > score_against) "W" else "L"
  }
  opponent_rest <- num_or_na(r$opponent_rest_days)
  if (is.na(opponent_rest)) opponent_rest <- num_or_na(opp_rest)
  list(
    game_id = display_game_id(r$game_id_nba, r$game_id_espn),
    game_id_nba = chr_or_null(r$game_id_nba),
    game_id_espn = chr_or_null(r$game_id_espn),
    season = season_start_year(r$Season),
    season_label = season_label_for(r$Season),
    season_phase = chr_or_null(r$season_phase),
    tipoff_utc = iso_utc(r$tipoff_utc),
    game_date_local = format(as.Date(r$Date), "%Y-%m-%d"),
    team = r$team_tricode,
    team_name = chr_or_na(r$Team),
    opponent = r$opponent_tricode,
    opponent_name = chr_or_na(r$Opponent),
    is_home = identical(r$Location, "Home"),
    is_neutral_site = isTRUE(r$is_neutral_site),
    venue_name = chr_or_null(r$Venue),
    venue_city = chr_or_null(r$City),
    venue_lat = coord_or_na(r$Latitude),
    venue_lon = coord_or_na(r$Longitude),
    venue_tz = chr_or_null(r$TZ),
    score_for = score_for,
    score_against = score_against,
    margin = if (!is.na(int_or_na(r$margin))) int_or_na(r$margin)
             else if (!is.na(score_for) && !is.na(score_against))
               score_for - score_against
             else NA_integer_,
    result = result,
    opponent_rest_days = opponent_rest,
    rest_days_calendar = rest,
    hours_since_prev_tipoff = num_or_null(r$hours_since_prev_tipoff),
    is_back_to_back = if (is.null(rest)) NULL else rest == 0,
    travel_distance_km = num_or_null(r$Distance_direct_km),
    travel_distance_mi = num_or_null(r$Distance_direct),
    tz_offset_change_hours = num_or_null(r[["Shift (hrs)"]]),
    tz_direction = tolower(chr_or_null(r[["Direction (E/W)"]]) %||% NA),
    rest_advantage_days = if (!is.null(num_or_null(r$rest_advantage_days)))
                            num_or_null(r$rest_advantage_days)
                          else if (is.null(rest) || is.na(opp_rest)) NULL
                          else rest - opp_rest,
    rest_advantage_hours = num_or_null(r$rest_advantage_hours),
    travel_advantage_km = num_or_null(r$travel_advantage_km),
    tz_advantage_hours = num_or_null(r$tz_advantage_hours),
    games_in_prev_7d_incl = int_or_null(r$games_in_prev_7d_incl),
    games_in_prev_14d_incl = int_or_null(r$games_in_prev_14d_incl),
    games_in_next_7d_incl = int_or_na(r$games_in_next_7d_incl),
    games_in_next_14d_incl = int_or_na(r$games_in_next_14d_incl),
    back_to_backs_in_prev_14d = int_or_na(r$back_to_backs_in_prev_14d),
    cumulative_travel_km_7d = num_or_null(r$cumulative_travel_km_7d),
    cumulative_travel_km_14d = num_or_null(r$cumulative_travel_km_14d),
    is_three_in_four = bool_or_null(r$is_three_in_four),
    is_four_in_six = bool_or_null(r$is_four_in_six),
    venue_elevation_m = int_or_null(r$venue_elevation_m),
    elevation_change_m = int_or_null(r$elevation_change_m),
    is_high_altitude_venue = bool_or_null(r$is_high_altitude_venue),
    model = NULL,  # schedule/load only in v1; never a default 0.5
    feature_null_reasons = if (length(null_reasons)) null_reasons else NULL
  )
}

opponent_rest_lookup <- function(features) {
  # Key on game_key, not game_id_nba alone: on hoopR fallback rows
  # game_id_nba is NA, and paste(NA, team) would collide every
  # fallback game for a team onto one key (last row wins).
  key <- paste(game_key(features$game_id_nba, features$game_id_espn),
               features$team_tricode)
  stats::setNames(features$Rest, key)
}

# Leg totals: sum of KNOWN legs, with incomplete flag + missing-leg
# count when a leg is unknown (e.g. an unlisted neutral venue).
# Never a bare dash for a mostly-known window, and never presented
# as complete when incomplete: total_travel_incomplete says so and
# clients label it "known legs". A season opener
# (rest_reason "no_previous_game") has no inbound leg, out of scope.
leg_totals <- function(mine) {
  reason <- mine$rest_reason %||% rep(NA_character_, nrow(mine))
  in_scope <- is.na(reason) | reason != "no_previous_game"
  km <- mine$Distance_direct_km[in_scope]
  shift <- mine[["Shift (hrs)"]][in_scope]
  list(
    total_travel_km = round(sum(km, na.rm = TRUE), 1),
    total_travel_mi = round(sum(km, na.rm = TRUE) * 0.621371, 1),
    total_travel_incomplete = anyNA(km),
    total_travel_missing_legs = as.integer(sum(is.na(km))),
    total_travel_null_reason = NULL,
    net_tz_shift_hours = num_or_null(sum(shift, na.rm = TRUE)),
    net_tz_shift_incomplete = anyNA(shift),
    net_tz_shift_missing_legs = as.integer(sum(is.na(shift))),
    net_tz_shift_null_reason = NULL
  )
}

road_trip_payload <- function(features, team, start_date, days, meta) {
  end_date <- start_date + days - 1L
  opp_rest <- opponent_rest_lookup(features)
  mine <- features[features$team_tricode == team &
                     as.Date(features$Date) >= start_date &
                     as.Date(features$Date) <= end_date, ]
  mine <- mine[order(mine$tipoff_utc), ]
  games <- lapply(seq_len(nrow(mine)), function(i) {
    r <- mine[i, ]
    game_row(r, opp_rest = unname(
      opp_rest[paste(game_key(r$game_id_nba, r$game_id_espn),
                     r$opponent_tricode)] %||% NA_real_))
  })
  legs <- list()
  if (nrow(mine) > 1L) {
    for (i in 2:nrow(mine)) {
      legs[[length(legs) + 1L]] <- list(
        from_city = chr_or_null(mine$City[i - 1L]),
        from_lat = coord_or_na(mine$Latitude[i - 1L]),
        from_lon = coord_or_na(mine$Longitude[i - 1L]),
        to_city = chr_or_null(mine$City[i]),
        to_lat = coord_or_na(mine$Latitude[i]),
        to_lon = coord_or_na(mine$Longitude[i]),
        distance_km = num_or_null(mine$Distance_direct_km[i]),
        tz_offset_change_hours = num_or_null(mine[["Shift (hrs)"]][i]),
        arrive_for_game_id = display_game_id(mine$game_id_nba[i],
                                             mine$game_id_espn[i])
      )
    }
  }
  pinch <- list()
  for (g in games) {
    if (isTRUE(g$is_back_to_back)) {
      pinch[[length(pinch) + 1L]] <- list(
        type = "back_to_back", game_id = g$game_id,
        game_date_local = g$game_date_local,
        detail = "Second night of a back-to-back.")
    }
    if (!is.null(g$rest_advantage_days) && g$rest_advantage_days <= -2) {
      pinch[[length(pinch) + 1L]] <- list(
        type = "rest_disadvantage_2plus", game_id = g$game_id,
        game_date_local = g$game_date_local,
        detail = "Opponent has at least 2 more rest days.")
    }
    if (!is.null(g$tz_offset_change_hours) &&
        g$tz_offset_change_hours >= 2) {
      pinch[[length(pinch) + 1L]] <- list(
        type = "eastward_shift_2plus", game_id = g$game_id,
        game_date_local = g$game_date_local,
        detail = "Eastward time-zone shift of 2+ hours.")
    }
    if (isTRUE(g$is_three_in_four)) {
      pinch[[length(pinch) + 1L]] <- list(
        type = "three_in_four", game_id = g$game_id,
        game_date_local = g$game_date_local,
        detail = "Third game in four nights.")
    }
    if (isTRUE(g$is_four_in_six)) {
      pinch[[length(pinch) + 1L]] <- list(
        type = "four_in_six", game_id = g$game_id,
        game_date_local = g$game_date_local,
        detail = "Fourth game in six nights.")
    }
    if (isTRUE(g$is_high_altitude_venue)) {
      pinch[[length(pinch) + 1L]] <- list(
        type = "high_altitude", game_id = g$game_id,
        game_date_local = g$game_date_local,
        detail = sprintf("High-altitude venue (%s, %d m).",
                         g$venue_city %||% "venue",
                         g$venue_elevation_m %||% 0L))
    }
    if (!is.null(g$travel_distance_km) && g$travel_distance_km >= 2500) {
      pinch[[length(pinch) + 1L]] <- list(
        type = "long_haul_leg_2500km_plus", game_id = g$game_id,
        game_date_local = g$game_date_local,
        detail = "Travel leg of 2,500+ km into this game.")
    }
  }
  totals <- leg_totals(mine)
  list(
    data = list(
      team = team,
      window = list(start_date = format(start_date, "%Y-%m-%d"),
                    end_date = format(end_date, "%Y-%m-%d"),
                    days = as.integer(days)),
      summary = list(
        games_count = nrow(mine),
        home_games = sum(mine$Location == "Home"),
        away_games = sum(mine$Location == "Away"),
        back_to_backs_count = sum(mine$Rest == 0, na.rm = TRUE),
        total_travel_km = totals$total_travel_km,
        total_travel_mi = totals$total_travel_mi,
        total_travel_incomplete = totals$total_travel_incomplete,
        total_travel_null_reason = totals$total_travel_null_reason,
        total_travel_missing_legs = totals$total_travel_missing_legs,
        net_tz_shift_hours = totals$net_tz_shift_hours,
        net_tz_shift_incomplete = totals$net_tz_shift_incomplete,
        net_tz_shift_null_reason = totals$net_tz_shift_null_reason,
        net_tz_shift_missing_legs = totals$net_tz_shift_missing_legs,
        min_rest_days = if (all(is.na(mine$Rest))) NULL
                        else min(mine$Rest, na.rm = TRUE)
      ),
      pinch_points = pinch,
      legs = legs,
      games = games,
      caveats = c(list(
        "Travel distances are great-circle venue-to-venue proxies, not flight routings.",
        "Schedule/load only: no win probability in v1.",
        "Provisional until live schedule verification is recorded in meta.data_last_verified."
      ), if (totals$total_travel_incomplete) list(
        "Total travel is the sum of known legs only: at least one inbound leg in this window is unknown (see total_travel_missing_legs), so the true total is higher."
      ))
    ),
    meta = meta
  )
}

travel_summary_payload <- function(features, team, season, meta) {
  mine <- features[features$team_tricode == team, ]
  totals <- leg_totals(mine)
  list(
    data = list(
      team = team, season = as.integer(season),
      games_count = nrow(mine),
      home_games = sum(mine$Location == "Home"),
      away_games = sum(mine$Location == "Away"),
      back_to_backs_count = sum(mine$Rest == 0, na.rm = TRUE),
      total_travel_km = totals$total_travel_km,
      total_travel_mi = totals$total_travel_mi,
      total_travel_incomplete = totals$total_travel_incomplete,
      total_travel_null_reason = totals$total_travel_null_reason,
        total_travel_missing_legs = totals$total_travel_missing_legs,
      net_tz_shift_hours = totals$net_tz_shift_hours,
      net_tz_shift_incomplete = totals$net_tz_shift_incomplete,
      net_tz_shift_null_reason = totals$net_tz_shift_null_reason,
      net_tz_shift_missing_legs = totals$net_tz_shift_missing_legs
    ),
    meta = meta
  )
}

# Meta Display glance (data-contracts section 5.3): a strict
# projection of road_trip_payload() output -- same field names and
# types, summary counts/totals only, top 3 pinch points, next game.
# Pinch ranking is deterministic and matches road-trip-report/
# glance.js: type priority, then date, then game_id. next_game is
# the first game in the window (no clock in a projection), NULL
# when the window is empty. No win probability.
GLANCE_PINCH_PRIORITY <- c("rest_disadvantage_2plus", "back_to_back",
                           "three_in_four", "four_in_six",
                           "high_altitude", "eastward_shift_2plus",
                           "long_haul_leg_2500km_plus")

rank_pinch_points <- function(pinch) {
  if (length(pinch) < 2L) return(pinch)
  rank <- match(vapply(pinch, `[[`, "", "type"),
                GLANCE_PINCH_PRIORITY)
  rank[is.na(rank)] <- length(GLANCE_PINCH_PRIORITY) + 1L
  ord <- order(rank,
               vapply(pinch, function(p) p$game_date_local %||% "", ""),
               vapply(pinch, function(p) p$game_id %||% "", ""),
               seq_along(pinch))
  pinch[ord]
}

glance_payload <- function(features, team, start_date, days, meta) {
  full <- road_trip_payload(features, team, start_date, days, meta)
  d <- full$data
  pinch <- rank_pinch_points(d$pinch_points)
  pinch <- pinch[seq_len(min(3L, length(pinch)))]
  next_game <- NULL
  if (length(d$games)) {
    g <- d$games[[1L]]  # road_trip_payload orders by tipoff_utc
    next_game <- list(
      game_id = g$game_id,
      opponent = g$opponent,
      game_date_local = g$game_date_local,
      tipoff_utc = g$tipoff_utc,
      is_home = g$is_home,
      venue_city = g$venue_city,
      rest_days_calendar = g$rest_days_calendar,
      rest_null_reason = g$feature_null_reasons$rest_days_calendar,
      travel_distance_km = g$travel_distance_km,
      travel_distance_mi = g$travel_distance_mi,
      tz_offset_change_hours = g$tz_offset_change_hours
    )
  }
  list(
    data = list(
      team = d$team,
      window = d$window,
      summary = d$summary,
      pinch_points = pinch,
      next_game = next_game,
      caveats = d$caveats
    ),
    meta = full$meta
  )
}

# Full-season schedule, all teams (or one team): one game_row()
# per team-game, same shape as road-trip games. Shaped data block
# is cached per season+team+snapshot (the feature table itself is
# already cached per season by load_feature_table()); meta is
# attached fresh per request so request_id/generated_at stay true.
.schedule_cache <- new.env(parent = emptyenv())

schedule_payload <- function(features, season, meta, team = NULL,
                             snapshot_id = NULL) {
  key <- paste(season, team %||% "ALL", snapshot_id %||% "no-snapshot",
               nrow(features), sep = "|")
  data <- .schedule_cache[[key]]
  if (is.null(data)) {
    opp_lookup <- opponent_rest_lookup(features)
    mine <- if (is.null(team)) features
            else features[features$team_tricode == team, ]
    mine <- mine[order(mine$tipoff_utc, mine$team_tricode), ]
    n <- nrow(mine)
    rest <- num_vec(col_vec(mine, "Rest"))
    opponent_rest <- num_vec(col_vec(mine, "opponent_rest_days"))
    lookup_rest <- unname(opp_lookup[paste(
      game_key(col_vec(mine, "game_id_nba"),
               col_vec(mine, "game_id_espn")),
      mine$opponent_tricode)])
    fill <- is.na(opponent_rest) & !is.na(lookup_rest)
    opponent_rest[fill] <- round(as.numeric(lookup_rest[fill]), 1)
    rest_adv <- num_vec(col_vec(mine, "rest_advantage_days"))
    fill <- is.na(rest_adv) & !is.na(rest) & !is.na(opponent_rest)
    rest_adv[fill] <- rest[fill] - opponent_rest[fill]
    score_for <- int_vec(col_vec(mine, "score_for"))
    score_against <- int_vec(col_vec(mine, "score_against"))
    margin <- int_vec(col_vec(mine, "margin"))
    fill <- is.na(margin) & !is.na(score_for) & !is.na(score_against)
    margin[fill] <- score_for[fill] - score_against[fill]
    result <- chr_vec(col_vec(mine, "W/L"))
    fill <- is.na(result) & !is.na(score_for) & !is.na(score_against)
    result[fill] <- ifelse(score_for[fill] > score_against[fill],
                           "W", "L")
    game_id_nba <- chr_vec(col_vec(mine, "game_id_nba"))
    game_id_espn <- chr_vec(col_vec(mine, "game_id_espn"))
    game_id <- game_id_nba
    fill <- is.na(game_id); game_id[fill] <- game_id_espn[fill]
    rest_reason <- chr_vec(col_vec(mine, "rest_reason"))
    games <- data.frame(
      game_id = game_id,
      game_id_nba = game_id_nba,
      game_id_espn = game_id_espn,
      season = vapply(col_vec(mine, "Season"), season_start_year,
                      integer(1)),
      season_label = vapply(col_vec(mine, "Season"),
                            season_label_for, character(1)),
      season_phase = chr_vec(col_vec(mine, "season_phase")),
      tipoff_utc = format(as.POSIXct(mine$tipoff_utc, tz = "UTC"),
                          "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
      game_date_local = format(as.Date(mine$Date), "%Y-%m-%d"),
      team = chr_vec(mine$team_tricode),
      team_name = chr_vec(col_vec(mine, "Team")),
      opponent = chr_vec(mine$opponent_tricode),
      opponent_name = chr_vec(col_vec(mine, "Opponent")),
      is_home = mine$Location == "Home",
      is_neutral_site = bool_vec(col_vec(mine, "is_neutral_site")) %in% TRUE,
      venue_name = chr_vec(col_vec(mine, "Venue")),
      venue_city = chr_vec(col_vec(mine, "City")),
      venue_lat = coord_vec(col_vec(mine, "Latitude")),
      venue_lon = coord_vec(col_vec(mine, "Longitude")),
      venue_tz = chr_vec(col_vec(mine, "TZ")),
      score_for = score_for,
      score_against = score_against,
      margin = margin,
      result = result,
      opponent_rest_days = opponent_rest,
      rest_days_calendar = rest,
      hours_since_prev_tipoff = num_vec(
        col_vec(mine, "hours_since_prev_tipoff")),
      is_back_to_back = ifelse(is.na(rest), NA, rest == 0),
      travel_distance_km = num_vec(col_vec(mine, "Distance_direct_km")),
      travel_distance_mi = num_vec(col_vec(mine, "Distance_direct")),
      tz_offset_change_hours = num_vec(col_vec(mine, "Shift (hrs)")),
      tz_direction = tolower(chr_vec(col_vec(mine, "Direction (E/W)"))),
      rest_advantage_days = rest_adv,
      rest_advantage_hours = num_vec(
        col_vec(mine, "rest_advantage_hours")),
      travel_advantage_km = num_vec(col_vec(mine, "travel_advantage_km")),
      tz_advantage_hours = num_vec(col_vec(mine, "tz_advantage_hours")),
      games_in_prev_7d_incl = int_vec(
        col_vec(mine, "games_in_prev_7d_incl")),
      games_in_prev_14d_incl = int_vec(
        col_vec(mine, "games_in_prev_14d_incl")),
      games_in_next_7d_incl = int_vec(
        col_vec(mine, "games_in_next_7d_incl")),
      games_in_next_14d_incl = int_vec(
        col_vec(mine, "games_in_next_14d_incl")),
      back_to_backs_in_prev_14d = int_vec(
        col_vec(mine, "back_to_backs_in_prev_14d")),
      cumulative_travel_km_7d = num_vec(
        col_vec(mine, "cumulative_travel_km_7d")),
      cumulative_travel_km_14d = num_vec(
        col_vec(mine, "cumulative_travel_km_14d")),
      is_three_in_four = bool_vec(col_vec(mine, "is_three_in_four")),
      is_four_in_six = bool_vec(col_vec(mine, "is_four_in_six")),
      venue_elevation_m = int_vec(col_vec(mine, "venue_elevation_m")),
      elevation_change_m = int_vec(col_vec(mine, "elevation_change_m")),
      is_high_altitude_venue = bool_vec(
        col_vec(mine, "is_high_altitude_venue")),
      model = rep(NA, n),
      stringsAsFactors = FALSE
    )
    games$feature_null_reasons <- lapply(seq_len(n), function(i) {
      if (!is.na(rest[i])) NA
      else list(rest_days_calendar =
                  if (is.na(rest_reason[i])) "unknown"
                  else rest_reason[i])
    })
    data <- list(
      season = as.integer(season),
      season_label = season_label_for(season),
      team = if (is.null(team)) NA_character_ else team,
      games_count = nrow(games),
      games = games,
      caveats = list(
        "One row per team-game: each game appears twice, once per team.",
        "Scores, margin and result are outcomes for games already played; null before tip-off. Keep them out of pre-game features.",
        "Travel distances are great-circle venue-to-venue proxies, not flight routings."
      )
    )
    .schedule_cache[[key]] <- data
  }
  list(data = data, meta = meta)
}

density_payload <- function(features, season, meta) {
  d <- airball::nba_density(features)
  rows <- lapply(seq_len(nrow(d)), function(i) {
    r <- d[i, ]
    list(game_id_nba = chr_or_null(r$game_id_nba),
         game_id_espn = chr_or_null(r$game_id_espn),
         season = season_start_year(r$Season),
         season_label = season_label_for(r$Season),
         date = format(as.Date(r$Date), "%Y-%m-%d"),
         team = chr_or_null(r$Team),
         opponent = chr_or_null(r$Opponent),
         location = chr_or_null(r$Location),
         back_to_back = identical(r$B2B, "Yes"),
         three_in_four = identical(r[["3in4"]], "Yes"),
         four_in_five = identical(r[["4in5"]], "Yes"),
         five_in_seven = identical(r[["5in7"]], "Yes"))
  })
  list(data = list(season = as.integer(season), rows = rows), meta = meta)
}

feature_dictionary_payload <- function(meta) {
  feats <- list(
    list(name = "rest_days_calendar", unit = "days",
         definition = "Whole calendar days off before this game; back-to-back = 0; season opener = null (no_previous_game)."),
    list(name = "hours_since_prev_tipoff", unit = "hours",
         definition = "Hours between previous and current tip-off (UTC instants)."),
    list(name = "travel_distance_km", unit = "km",
         definition = "Great-circle venue-to-venue distance from previous game venue; load proxy, not flight routing."),
    list(name = "tz_offset_change_hours", unit = "hours",
         definition = "Signed UTC-offset change at tip-off instants (DST-aware); positive = eastward."),
    list(name = "rest_advantage_days", unit = "days",
         definition = "Team rest days minus opponent rest days; negative = less rested than opponent."),
    list(name = "is_back_to_back", unit = "boolean",
         definition = "rest_days_calendar == 0."),
    list(name = "opponent_rest_days", unit = "days",
         definition = "Opponent's whole calendar days off before this game; back-to-back = 0; null when the opponent had no previous game."),
    list(name = "games_in_next_7d_incl", unit = "games",
         definition = "Team games in the 7 calendar days starting with this game, this game included. games_in_next_14d_incl is the 14-day version."),
    list(name = "score_for", unit = "points",
         definition = "Points scored by the team. Outcome, not a pre-game feature: null before the game is played. score_against, margin and result (W/L) follow the same rule."),
    list(name = "player_rest_days", unit = "days",
         definition = "Calendar days since the player's previous appearance; null (no_previous_appearance) on his first appearance in the data."),
    list(name = "player_travel_km", unit = "km",
         definition = "Legs between venues where the player appeared, inferred from game logs. A DNP does not mean he did not travel, so this understates travel for anyone who sat games mid-trip.")
  )
  list(data = list(feature_set_version = FEATURE_SET_VERSION,
                   features = feats),
       meta = meta)
}

# --- player section -------------------------------------------------------
# Roster + player road-trip (PLAYER-SECTION-SPEC, implemented
# 2026-12-22). Player appearances come from hoopR player game logs
# (load_nba_stats_player_game_logs; verified live 2026-12-22 that
# this loader takes start-year seasons, 2026 = 2026-27, unlike the
# ESPN schedule loader's end-year convention).
# airball::nba_player_travel() is not used here: it maps minutes from
# "minutes"/"MIN" while the release column is "min", so it cannot be
# trusted for the current season until fixed upstream. This loader
# maps defensively and fails loudly with the columns present.
# Join to team games is by Eastern game date + team (feature-table
# Date is venue-local; log game_date is US Eastern), never fuzzy.
# A DNP does not mean the player did not travel: player_travel_km is
# legs between venues where he appeared, and understates travel for
# anyone who sat games mid-trip. Caveats travel with the payload.

.player_cache <- new.env(parent = emptyenv())

normalize_team_code <- function(x) {
  x <- toupper(trimws(as.character(x)))
  map <- c(NY = "NYK", GS = "GSW", SA = "SAS", NO = "NOP",
           UTAH = "UTA", WSH = "WAS", PHO = "PHX", BK = "BKN",
           CHA = "CHA", CHO = "CHA")
  hit <- x %in% names(map)
  x[hit] <- unname(map[x[hit]])
  x
}

pick_any <- function(df, aliases, required = TRUE) {
  hit <- intersect(aliases, names(df))
  if (length(hit)) return(df[[hit[1]]])
  if (required) {
    stop("hoopR player-log schema drift: none of {",
         paste(aliases, collapse = ", "), "} found. Columns present: ",
         paste(names(df), collapse = ", "), call. = FALSE)
  }
  rep(NA, nrow(df))
}

parse_minutes <- function(x) {
  if (is.numeric(x)) return(as.numeric(x))
  x <- trimws(as.character(x))
  out <- suppressWarnings(as.numeric(x))
  colon <- grepl("^\\d+:\\d{1,2}$", x)
  if (any(colon)) {
    parts <- strsplit(x[colon], ":", fixed = TRUE)
    out[colon] <- vapply(parts, function(p) {
      as.numeric(p[1]) + as.numeric(p[2]) / 60
    }, numeric(1))
  }
  out
}

# Opponent + home/away from the NBA-stats matchup string
# ("DEN vs. LAL" home, "DEN @ LAL" away), when the loader carries
# no explicit opponent column. Unknown shape -> NA, never guessed.
parse_matchup <- function(matchup, team) {
  matchup <- as.character(matchup)
  opponent <- rep(NA_character_, length(matchup))
  is_home <- rep(NA, length(matchup))
  ok <- !is.na(matchup) & grepl("^[A-Za-z]+\\s+(vs\\.?|@)\\s+[A-Za-z]+",
                                matchup)
  if (any(ok)) {
    parts <- regmatches(
      matchup[ok],
      regexec("^([A-Za-z]+)\\s+(vs\\.?|@)\\s+([A-Za-z]+)", matchup[ok]))
    first <- normalize_team_code(vapply(parts, `[[`, "", 2L))
    second <- normalize_team_code(vapply(parts, `[[`, "", 4L))
    home <- vapply(parts, `[[`, "", 3L) != "@"
    # The row's own team is normally first; trust the team column
    # over position if they disagree.
    own_first <- first == team[ok]
    opponent[ok] <- ifelse(own_first, second, first)
    is_home[ok] <- ifelse(own_first, home, !home)
  }
  list(opponent = opponent, is_home = is_home)
}

map_player_logs <- function(raw) {
  if (!is.data.frame(raw) || !nrow(raw)) {
    stop("hoopR player game logs are empty for this season.",
         call. = FALSE)
  }
  num_col <- function(aliases) {
    suppressWarnings(as.numeric(
      pick_any(raw, aliases, required = FALSE)))
  }
  team <- normalize_team_code(pick_any(raw, c("team_abbreviation",
                                              "TEAM_ABBREVIATION",
                                              "team")))
  # Full box-score line (2026-12-24): the hoopR loader already
  # downloads it; it was being dropped here. Every column is
  # optional-alias mapped, so a schema without it yields NA
  # (JSON null downstream), not an error or a fabricated 0.
  matchup <- parse_matchup(
    pick_any(raw, c("matchup", "MATCHUP"), required = FALSE), team)
  opponent <- normalize_team_code(pick_any(
    raw, c("opponent_abbreviation", "OPPONENT_ABBREVIATION",
           "opponent"), required = FALSE))
  opponent[is.na(opponent) | !nzchar(opponent)] <-
    matchup$opponent[is.na(opponent) | !nzchar(opponent)]
  out <- data.frame(
    player_id = as.character(pick_any(raw, c("player_id", "PLAYER_ID",
                                             "person_id", "athlete_id"))),
    player = as.character(pick_any(raw, c("player_name", "PLAYER_NAME",
                                          "player", "athlete_display_name"))),
    team = team,
    opponent = opponent,
    is_home = matchup$is_home,
    game_id_nba = as.character(pick_any(raw, c("game_id", "GAME_ID"),
                                        required = FALSE)),
    game_date = as.Date(pick_any(raw, c("game_date", "GAME_DATE"))),
    minutes = parse_minutes(pick_any(raw, c("min", "minutes", "MIN"),
                                     required = FALSE)),
    points = num_col(c("pts", "points", "PTS")),
    fgm = num_col(c("fgm", "FGM")),
    fga = num_col(c("fga", "FGA")),
    fg3m = num_col(c("fg3m", "FG3M")),
    fg3a = num_col(c("fg3a", "FG3A")),
    ftm = num_col(c("ftm", "FTM")),
    fta = num_col(c("fta", "FTA")),
    oreb = num_col(c("oreb", "OREB")),
    dreb = num_col(c("dreb", "DREB")),
    reb = num_col(c("reb", "REB")),
    ast = num_col(c("ast", "AST")),
    stl = num_col(c("stl", "STL")),
    blk = num_col(c("blk", "BLK")),
    tov = num_col(c("tov", "TOV", "to")),
    pf = num_col(c("pf", "PF")),
    plus_minus = num_col(c("plus_minus", "PLUS_MINUS")),
    stringsAsFactors = FALSE
  )
  out <- out[!is.na(out$player_id) & nzchar(out$player_id) &
               !is.na(out$game_date), ]
  if (!nrow(out)) stop("hoopR player game logs had no usable rows.",
                       call. = FALSE)
  out <- out[order(out$game_date, out$team, out$player), ]
  rownames(out) <- NULL
  out
}

load_player_logs <- function(season, request_id) {
  fixture <- Sys.getenv("AIRBALL_API_PLAYER_FIXTURE", "")
  if (!nzchar(fixture)) {
    key <- as.character(season)
    hit <- .player_cache[[key]]
    ttl <- if (season >= airball_current_season()) 6 * 3600 else Inf
    if (!is.null(hit) &&
        as.numeric(difftime(Sys.time(), hit$loaded_at, units = "secs")) < ttl) {
      return(hit$value)
    }
  }
  if (!nzchar(fixture)) {
    cached <- read_cached_table("player_logs", season)
    fresh_enough <- !is.null(cached) &&
      (season < airball_current_season() || cached$age_hours <= 48)
    if (fresh_enough) {
      logs <- cached$data
      logs$game_date <- as.Date(logs$game_date)
      result <- list(
        logs = logs,
        source_snapshot_id = paste0("cached-player-logs-", season, "-",
                                    cached$generated_at),
        logs_through = max(logs$game_date))
      .player_cache[[as.character(season)]] <-
        list(value = result, loaded_at = Sys.time())
      return(result)
    }
  }
  message("airball_api: loading player game logs for season ",
          season, " (request ", request_id, ")")
  load_started <- Sys.time()
  result <- tryCatch({
    if (nzchar(fixture)) {
      raw <- jsonlite::fromJSON(fixture)
      logs <- map_player_logs(as.data.frame(raw, stringsAsFactors = FALSE))
      list(logs = logs, source_snapshot_id = "synthetic-player-fixture",
           logs_through = max(logs$game_date))
    } else {
      if (!requireNamespace("hoopR", quietly = TRUE)) {
        stop("Player logs need the hoopR package.", call. = FALSE)
      }
      loader <- getExportedValue("hoopR",
                                 "load_nba_stats_player_game_logs")
      # Start-year convention for this loader, verified live
      # 2026-12-22: seasons=2026 returned 2026-27 logs through
      # 2026-12-20; seasons=2027 errored in hoopR's own check
      # (most_recent_nba_stats_season() == 2026).
      raw <- loader(seasons = as.integer(season))
      logs <- map_player_logs(as.data.frame(raw))
      list(logs = logs,
           source_snapshot_id = paste0(
             "hoopr-player-logs-", season, "-",
             format(Sys.time(), "%Y%m%dT%H%M%SZ", tz = "UTC")),
           logs_through = max(logs$game_date))
    }
  }, error = function(e) e)
  if (inherits(result, "error")) {
    message("load_player_logs failed: ", conditionMessage(result))
    return(v1_error(502, "upstream_unavailable",
                    "Player game-log source failed; retry later.",
                    request_id,
                    details = list(upstream_message =
                                     conditionMessage(result))))
  }
  message("airball_api: player logs ready for season ", season,
          " in ",
          round(as.numeric(difftime(Sys.time(), load_started,
                                    units = "secs")), 1),
          "s; ", nrow(result$logs), " rows through ",
          result$logs_through)
  if (!nzchar(fixture)) {
    .player_cache[[as.character(season)]] <-
      list(value = result, loaded_at = Sys.time())
  }
  result
}

players_payload <- function(logs_loaded, team, season, meta) {
  logs <- logs_loaded$logs
  mine <- logs[logs$team == team, ]
  players <- list()
  if (nrow(mine)) {
    ids <- unique(mine$player_id)
    rows <- lapply(ids, function(id) {
      r <- mine[mine$player_id == id, ]
      list(player_id = id,
           player = r$player[which.max(r$game_date)],
           last_game_date = format(max(r$game_date), "%Y-%m-%d"),
           games_played_season = nrow(r),
           minutes_total_season = if (all(is.na(r$minutes))) NULL
                                  else round(sum(r$minutes, na.rm = TRUE), 1))
    })
    ord <- order(vapply(rows, `[[`, "", "last_game_date"),
                 vapply(rows, `[[`, 0L, "games_played_season"),
                 decreasing = TRUE)
    players <- rows[ord]
  }
  list(
    data = list(
      team = team, season = as.integer(season),
      logs_through = format(logs_loaded$logs_through, "%Y-%m-%d"),
      players = players,
      caveats = list(
        "Anyone who appeared for this team this season, most recent appearance first. Includes players since traded away.",
        "Appearances are from game logs. A player who sat a game may still have travelled with the team."
      )
    ),
    meta = meta
  )
}

# Season-long player game logs (2026-12-24, Game Density web):
# one row per appearance, full box-score line where the hoopR
# loader carries it. rest_days = calendar days off since the
# player's previous appearance (back-to-back = 0), computed over
# his full season before any team filter, so a traded player's
# rest is still right; first appearance = null. Shaped data block
# cached per season+team+snapshot like the schedule payload; the
# underlying logs are already cached per season by
# load_player_logs(). Missing box-score columns (older cached
# shapes, synthetic fixtures) come back null, never 0.
.game_logs_cache <- new.env(parent = emptyenv())

player_game_logs_payload <- function(logs_loaded, season, meta,
                                     team = NULL) {
  key <- paste(season, team %||% "ALL",
               logs_loaded$source_snapshot_id %||% "no-snapshot",
               nrow(logs_loaded$logs),
               sep = "|")
  data <- .game_logs_cache[[key]]
  if (is.null(data)) {
    logs <- logs_loaded$logs
    logs <- logs[order(logs$player_id, logs$game_date), ]
    prev_date <- logs$game_date[c(NA_integer_,
                                  seq_len(nrow(logs) - 1L))]
    same_player <- c(FALSE, logs$player_id[-1L] ==
                       logs$player_id[-nrow(logs)])
    rest_days <- ifelse(same_player,
                        pmax(0L, as.integer(logs$game_date - prev_date) - 1L),
                        NA_integer_)
    logs$rest_days <- rest_days
    if (!is.null(team)) logs <- logs[logs$team == team, ]
    logs <- logs[order(logs$game_date, logs$team, logs$player), ]
    rows <- data.frame(
      player_id = chr_vec(logs$player_id),
      player_name = chr_vec(logs$player),
      team = chr_vec(logs$team),
      date = format(logs$game_date, "%Y-%m-%d"),
      opponent = chr_vec(col_vec(logs, "opponent")),
      is_home = bool_vec(col_vec(logs, "is_home")),
      game_id_nba = chr_vec(col_vec(logs, "game_id_nba")),
      minutes = num_vec(logs$minutes),
      pts = int_vec(logs$points),
      fgm = int_vec(col_vec(logs, "fgm")),
      fga = int_vec(col_vec(logs, "fga")),
      fg3m = int_vec(col_vec(logs, "fg3m")),
      fg3a = int_vec(col_vec(logs, "fg3a")),
      ftm = int_vec(col_vec(logs, "ftm")),
      fta = int_vec(col_vec(logs, "fta")),
      oreb = int_vec(col_vec(logs, "oreb")),
      dreb = int_vec(col_vec(logs, "dreb")),
      reb = int_vec(col_vec(logs, "reb")),
      ast = int_vec(col_vec(logs, "ast")),
      stl = int_vec(col_vec(logs, "stl")),
      blk = int_vec(col_vec(logs, "blk")),
      tov = int_vec(col_vec(logs, "tov")),
      pf = int_vec(col_vec(logs, "pf")),
      plus_minus = int_vec(col_vec(logs, "plus_minus")),
      rest_days = int_vec(logs$rest_days),
      stringsAsFactors = FALSE
    )
    data <- list(
      season = as.integer(season),
      season_label = season_label_for(season),
      team = if (is.null(team)) NA_character_ else team,
      logs_through = format(logs_loaded$logs_through, "%Y-%m-%d"),
      logs_count = nrow(rows),
      logs = rows,
      caveats = list(
        "Appearances only: a missing row is a DNP or a game after logs_through, not proof he did not travel.",
        "rest_days is calendar days off since his previous appearance; null on his first appearance in the data."
      )
    )
    .game_logs_cache[[key]] <- data
  }
  list(data = data, meta = meta)
}

haversine_km <- function(lat1, lon1, lat2, lon2) {
  if (anyNA(c(lat1, lon1, lat2, lon2))) return(NA_real_)
  rad <- pi / 180
  dlat <- (lat2 - lat1) * rad
  dlon <- (lon2 - lon1) * rad
  a <- sin(dlat / 2)^2 + cos(lat1 * rad) * cos(lat2 * rad) *
    sin(dlon / 2)^2
  6371 * 2 * asin(pmin(1, sqrt(a)))
}

player_road_trip_payload <- function(features, logs_loaded, team,
                                     player_id, start_date, days,
                                     meta, request_id) {
  logs <- logs_loaded$logs
  his <- logs[logs$player_id == player_id, ]
  if (!nrow(his) || !any(his$team == team)) {
    return(v1_error(404, "player_not_found",
                    paste0("No appearances for player ", player_id,
                           " with ", team, " this season."),
                    request_id,
                    details = list(team = team, player_id = player_id)))
  }
  player_name <- his$player[which.max(his$game_date)]
  end_date <- start_date + days - 1L
  # Team games in window, with appearance markers joined on
  # Eastern date + team.
  opp_rest <- opponent_rest_lookup(features)
  mine <- features[features$team_tricode == team &
                     as.Date(features$Date) >= start_date &
                     as.Date(features$Date) <= end_date, ]
  mine <- mine[order(mine$tipoff_utc), ]
  east_date <- as.Date(mine$tipoff_utc, tz = "America/New_York")
  his_team <- his[his$team == team, ]
  log_idx <- match(paste(east_date, team),
                   paste(his_team$game_date, his_team$team))
  # Player rest: calendar days since previous appearance (any team),
  # computed over the whole season so window edges are truthful.
  his <- his[order(his$game_date), ]
  his$player_rest_days <- c(NA_real_,
                            as.numeric(diff(his$game_date)) - 1)
  games <- list()
  played_flags <- logical(nrow(mine))
  minutes_vec <- rep(NA_real_, nrow(mine))
  for (i in seq_len(nrow(mine))) {
    r <- mine[i, ]
    g <- game_row(r, opp_rest = unname(
      opp_rest[paste(game_key(r$game_id_nba, r$game_id_espn),
                     r$opponent_tricode)] %||% NA_real_))
    li <- log_idx[i]
    # Future games (after log coverage) are unknown, not DNPs.
    known <- east_date[i] <= logs_loaded$logs_through
    played <- if (!is.na(li)) TRUE else if (known) FALSE else NULL
    played_flags[i] <- isTRUE(played)
    mins <- if (!is.na(li)) his_team$minutes[li] else NA_real_
    minutes_vec[i] <- mins
    pr <- NA_real_
    if (!is.na(li)) {
      hit <- his$game_date == his_team$game_date[li] &
        his$team == team
      if (any(hit)) pr <- his$player_rest_days[which(hit)[1]]
    }
    g$played <- played
    g$minutes <- num_or_null(mins)
    g$player_rest_days <- num_or_null(pr)
    g$player_rest_null_reason <- if (!is.null(num_or_null(pr))) NULL
      else if (isTRUE(played)) "no_previous_appearance"
      else if (identical(played, FALSE)) "did_not_play"
      else "game_not_played_yet"
    g$team_rest_days <- g$rest_days_calendar
    games[[length(games) + 1L]] <- g
  }
  # Player travel: legs between venues where he appeared, including
  # the leg into his first window appearance from his previous
  # appearance venue. Venue coords from the feature table joined on
  # Eastern date + his team that night (handles mid-window trades).
  feat_east <- as.Date(features$tipoff_utc, tz = "America/New_York")
  feat_key <- paste(feat_east, features$team_tricode)
  in_window <- his$game_date >= start_date & his$game_date <= end_date
  app_idx <- which(in_window)
  legs <- list()
  leg_km <- numeric(0)
  leg_incomplete <- FALSE
  for (j in app_idx) {
    cur <- match(paste(his$game_date[j], his$team[j]), feat_key)
    prev <- if (j > 1L) {
      match(paste(his$game_date[j - 1L], his$team[j - 1L]), feat_key)
    } else NA_integer_
    if (j == 1L) next  # season's first appearance: no inbound leg
    km <- if (!is.na(cur) && !is.na(prev)) {
      haversine_km(features$Latitude[prev], features$Longitude[prev],
                   features$Latitude[cur], features$Longitude[cur])
    } else NA_real_
    if (is.na(km)) leg_incomplete <- TRUE else leg_km <- c(leg_km, km)
    legs[[length(legs) + 1L]] <- list(
      from_city = if (!is.na(prev)) chr_or_null(features$City[prev]) else NULL,
      to_city = if (!is.na(cur)) chr_or_null(features$City[cur]) else NULL,
      distance_km = num_or_null(km),
      arrive_for_game_date = format(his$game_date[j], "%Y-%m-%d"),
      team = his$team[j]
    )
  }
  team_totals <- leg_totals(mine)
  win_apps <- his[in_window, ]
  b2b_played <- sum(win_apps$player_rest_days == 0, na.rm = TRUE)
  pinch <- list()
  for (j in app_idx) {
    if (isTRUE(his$player_rest_days[j] == 0)) {
      pinch[[length(pinch) + 1L]] <- list(
        type = "back_to_back_played",
        game_date_local = format(his$game_date[j], "%Y-%m-%d"),
        detail = "Played both nights of a back-to-back (appearance-based).")
    }
  }
  list(
    data = list(
      team = team,
      player = list(player_id = player_id, player = player_name),
      window = list(start_date = format(start_date, "%Y-%m-%d"),
                    end_date = format(end_date, "%Y-%m-%d"),
                    days = as.integer(days)),
      logs_through = format(logs_loaded$logs_through, "%Y-%m-%d"),
      teams_in_window = as.list(sort(unique(win_apps$team))),
      summary = list(
        team_games = nrow(mine),
        games_played = sum(played_flags),
        minutes_total = if (all(is.na(minutes_vec))) NULL
                        else round(sum(minutes_vec, na.rm = TRUE), 1),
        team_travel_km = team_totals$total_travel_km,
        player_travel_km = round(sum(leg_km), 1),
        player_travel_incomplete = leg_incomplete,
        player_travel_null_reason = if (leg_incomplete)
                                      "incomplete_window" else NULL,
        back_to_backs_played = as.integer(b2b_played),
        min_player_rest_days = if (!nrow(win_apps) ||
                                   all(is.na(win_apps$player_rest_days)))
                                 NULL
                               else min(win_apps$player_rest_days,
                                        na.rm = TRUE),
        min_team_rest_days = if (!nrow(mine) || all(is.na(mine$Rest)))
                               NULL else min(mine$Rest, na.rm = TRUE)
      ),
      pinch_points = pinch,
      legs = legs,
      games = games,
      caveats = list(
        "Player travel is inferred from game logs: venues where he played, joined to team legs. It is not flight data and does not show where he actually slept.",
        "A DNP does not mean he did not travel. Players usually travel with the team when inactive, so player travel understates travel for anyone who sat games mid-trip.",
        "Minutes are as recorded in the logs; a null is null, never 0. Future games show played as null, not false.",
        "Schedule/load only: no win probability in v1."
      )
    ),
    meta = meta
  )
}

# Bulk all-players road-trip window: one row per player who appeared
# for the team this season (including players since traded away),
# so a report can show the whole roster at once instead of calling
# the single-player route per player. Semantics mirror
# player_road_trip_payload(): games_played/minutes count recorded
# appearances in the team's window games (joined on Eastern date +
# team, so games after logs_through are unknown, not DNPs), while
# player rest, back-to-backs and travel follow appearances for any
# team -- rest is calendar days since the previous appearance
# minus 1, and travel legs run between appearance venues including
# the leg into the first window appearance. Unknown is null, never
# 0: minutes_total is null when no minutes were recorded in the
# window, and player_travel_km is null + player_travel_incomplete
# when a leg venue is unknown (never a partial sum). feat_key is
# computed once for the whole roster; no per-player payload calls.
players_road_trip_payload <- function(features, logs_loaded, team,
                                      start_date, days, meta,
                                      injuries_loaded = NULL) {
  end_date <- start_date + days - 1L
  logs <- logs_loaded$logs
  mine <- features[which(features$team_tricode == team &
                           as.Date(features$Date) >= start_date &
                           as.Date(features$Date) <= end_date), ]
  team_totals <- leg_totals(mine)
  team_east_dates <- as.Date(mine$tipoff_utc, tz = "America/New_York")
  feat_east <- as.Date(features$tipoff_utc, tz = "America/New_York")
  feat_key <- paste(feat_east, features$team_tricode)
  team_logs <- logs[which(logs$team == team), ]
  injury_events <- prepare_injury_events(injuries_loaded)
  rows <- list()
  for (id in unique(team_logs$player_id)) {
    his <- logs[which(logs$player_id == id), ]
    his <- his[order(his$game_date, seq_len(nrow(his))), ]
    his$player_rest_days <- c(NA_real_,
                              as.numeric(diff(his$game_date)) - 1)
    his_team <- his[which(his$team == team), ]
    # Window appearances for this team's games (Eastern-date join,
    # as in the single-player payload): future games with no log
    # row yet simply do not count, they are not DNPs.
    joined <- which(his$team == team &
                      his$game_date %in% team_east_dates)
    games_played <- length(joined)
    win_minutes <- his$minutes[joined]
    # NA, not NULL, for unknown numerics in this payload: the
    # plumber serializer maps NA to JSON null but R NULL to {}
    # (visible in meta on existing routes), and the contract for
    # this endpoint is a real null, never 0 or {}.
    minutes_total <- if (!length(win_minutes) ||
                         all(is.na(win_minutes))) NA_real_
                     else round(sum(win_minutes, na.rm = TRUE), 1)
    # Rest / back-to-backs / travel over every appearance in the
    # window, whichever team it was for.
    win_idx <- which(his$game_date >= start_date &
                       his$game_date <= end_date)
    win_rest <- his$player_rest_days[win_idx]
    venue_idx <- match(paste(his$game_date, his$team), feat_key)
    leg_km <- numeric(0)
    leg_incomplete <- FALSE
    for (j in win_idx) {
      if (j == 1L) next  # first appearance in data: no inbound leg
      cur <- venue_idx[j]
      prev <- venue_idx[j - 1L]
      km <- if (!is.na(cur) && !is.na(prev)) {
        haversine_km(features$Latitude[prev], features$Longitude[prev],
                     features$Latitude[cur], features$Longitude[cur])
      } else NA_real_
      if (is.na(km)) leg_incomplete <- TRUE else leg_km <- c(leg_km, km)
    }
    player_name <- his_team$player[which.max(his_team$game_date)]
    rows[[length(rows) + 1L]] <- list(
      player_id = as.character(id),
      player = player_name,
      games_played = as.integer(games_played),
      team_games = as.integer(nrow(mine)),
      minutes_total = minutes_total,
      minutes_per_game = if (games_played == 0L ||
                             is.na(minutes_total)) NA_real_
                         else round(sum(win_minutes, na.rm = TRUE) /
                                      games_played, 1),
      back_to_backs_played = as.integer(sum(win_rest == 0, na.rm = TRUE)),
      min_player_rest_days = if (!length(win_rest) ||
                                 all(is.na(win_rest))) NA_real_
                             else num_or_null(min(win_rest, na.rm = TRUE)),
      player_travel_km = round(sum(leg_km), 1),
      player_travel_incomplete = leg_incomplete,
      games_played_season = as.integer(nrow(his_team)),
      minutes_total_season = if (all(is.na(his_team$minutes))) NA_real_
                             else round(sum(his_team$minutes,
                                            na.rm = TRUE), 1),
      last_game_date = format(max(his_team$game_date), "%Y-%m-%d"),
      injuries = player_injury_events(injury_events, player_name,
                                      start_date, end_date)
    )
  }
  if (length(rows)) {
    # Minutes in window desc (nulls last), then season minutes desc
    # (nulls last), then name so ties are deterministic.
    mt <- vapply(rows, function(r) {
      if (is.na(r$minutes_total)) NA_real_
      else as.numeric(r$minutes_total)
    }, numeric(1))
    ms <- vapply(rows, function(r) {
      if (is.na(r$minutes_total_season)) NA_real_
      else as.numeric(r$minutes_total_season)
    }, numeric(1))
    mt[is.na(mt)] <- -Inf
    ms[is.na(ms)] <- -Inf
    ord <- order(-mt, -ms, vapply(rows, `[[`, "", "player"))
    rows <- rows[ord]
  }
  list(
    data = list(
      team = team,
      window = list(start_date = format(start_date, "%Y-%m-%d"),
                    end_date = format(end_date, "%Y-%m-%d"),
                    days = as.integer(days)),
      logs_through = chr_or_null(format(logs_loaded$logs_through,
                                        "%Y-%m-%d")) %||% NA_character_,
      team_summary = list(
        team_games = as.integer(nrow(mine)),
        team_travel_km = team_totals$total_travel_km %||% NA_real_,
        min_team_rest_days = if (!nrow(mine) || all(is.na(mine$Rest)))
                               NA_real_
                             else num_or_null(min(mine$Rest,
                                                  na.rm = TRUE))
      ),
      players = rows,
      injuries = injuries_payload_block(injuries_loaded, start_date,
                                        end_date),
      caveats = c(list(
        "Everyone who appeared for this team this season, including players since traded away. games_played and minutes count appearances for this team in the window; rest, back-to-backs and travel follow appearances for any team.",
        "A DNP does not mean he did not travel. Players usually travel with the team when inactive, so player travel understates travel for anyone who sat games mid-trip.",
        sprintf("Appearances are recorded through logs_through (%s); the logs lag the schedule, so games after that are unknown, not DNPs, and games_played and minutes only count recorded appearances.",
                chr_or_null(format(logs_loaded$logs_through,
                                   "%Y-%m-%d")) %||% "unknown"),
        "Player travel is legs between venues where he appeared, including the leg into his first window appearance. It is not flight data.",
        "Minutes are as recorded in the logs; a null minutes_total means no minutes were recorded in the window, never zero.",
        "Schedule/load only: no win probability in v1."
      ), if (team_totals$total_travel_incomplete) list(
        "Team travel is the sum of known legs only; at least one leg is unknown, so the true total is higher."
      ))
    ),
    meta = meta
  )
}

# --- injury transactions --------------------------------------------------
# Injury/IL transactions from prosportstransactions.com, via
# airball::nba_injuries() first and a defensive parser in this file
# as fallback (same source, same query). The legacy /nba_injuries
# route returned null live on 2026-12-22: nba_injuries() swallows
# every error into NA, and the source serves a JavaScript
# bot-challenge page ("One moment, please...") to datacenter IPs,
# verified from the build environment that day. So availability is
# explicit in the payload: available = FALSE with a note means
# unknown, never "no injuries". Fetched once per team + window
# (120-day lookback before the window so an injury placed before
# the window and still ongoing shows up), cached 6 hours on
# success, 30 minutes on failure so a transient block can recover.
# httr2/xml2 are in the image as airball Imports and are declared
# in this repo's DESCRIPTION too.

TEAM_NICKNAMES <- c(
  ATL = "Hawks", BKN = "Nets", BOS = "Celtics", CHA = "Hornets",
  CHI = "Bulls", CLE = "Cavaliers", DAL = "Mavericks",
  DEN = "Nuggets", DET = "Pistons", GSW = "Warriors",
  HOU = "Rockets", IND = "Pacers", LAC = "Clippers",
  LAL = "Lakers", MEM = "Grizzlies", MIA = "Heat", MIL = "Bucks",
  MIN = "Timberwolves", NOP = "Pelicans", NYK = "Knicks",
  OKC = "Thunder", ORL = "Magic", PHI = "76ers", PHX = "Suns",
  POR = "Blazers", SAC = "Kings", SAS = "Spurs", TOR = "Raptors",
  UTA = "Jazz", WAS = "Wizards")

.injury_cache <- new.env(parent = emptyenv())

# Manual accent map: iconv ASCII//TRANSLIT drops letters like
# ć/č in the C locale the API image runs in, which would
# break matching roster names (Jokić) to source names (Jokic).
ACCENT_MAP <- c(
  "à" = "a", "À" = "a", "á" = "a", "Á" = "a", "â" = "a", "Â" = "a",
  "ã" = "a", "Ã" = "a", "ä" = "a", "Ä" = "a", "å" = "a", "Å" = "a",
  "ā" = "a", "Ā" = "a", "ă" = "a", "Ă" = "a", "ą" = "a", "Ą" = "a",
  "ǎ" = "a", "Ǎ" = "a", "ạ" = "a", "Ạ" = "a", "ả" = "a", "Ả" = "a",
  "ấ" = "a", "Ấ" = "a", "ầ" = "a", "Ầ" = "a", "ẩ" = "a", "Ẩ" = "a",
  "ẫ" = "a", "Ẫ" = "a", "ậ" = "a", "Ậ" = "a", "ắ" = "a", "Ắ" = "a",
  "ằ" = "a", "Ằ" = "a", "ẳ" = "a", "Ẳ" = "a", "ẵ" = "a", "Ẵ" = "a",
  "ặ" = "a", "Ặ" = "a", "ç" = "c", "Ç" = "c", "ć" = "c", "Ć" = "c",
  "ĉ" = "c", "Ĉ" = "c", "ċ" = "c", "Ċ" = "c", "č" = "c", "Č" = "c",
  "ď" = "d", "Ď" = "d", "đ" = "d", "Đ" = "d", "ð" = "d", "Ð" = "d",
  "è" = "e", "È" = "e", "é" = "e", "É" = "e", "ê" = "e", "Ê" = "e",
  "ë" = "e", "Ë" = "e", "ē" = "e", "Ē" = "e", "ĕ" = "e", "Ĕ" = "e",
  "ė" = "e", "Ė" = "e", "ę" = "e", "Ę" = "e", "ě" = "e", "Ě" = "e",
  "ẹ" = "e", "Ẹ" = "e", "ẻ" = "e", "Ẻ" = "e", "ẽ" = "e", "Ẽ" = "e",
  "ế" = "e", "Ế" = "e", "ề" = "e", "Ề" = "e", "ể" = "e", "Ể" = "e",
  "ễ" = "e", "Ễ" = "e", "ệ" = "e", "Ệ" = "e", "ĝ" = "g", "Ĝ" = "g",
  "ğ" = "g", "Ğ" = "g", "ġ" = "g", "Ġ" = "g", "ģ" = "g", "Ģ" = "g",
  "ĥ" = "h", "Ĥ" = "h", "ħ" = "h", "Ħ" = "h", "ì" = "i", "Ì" = "i",
  "í" = "i", "Í" = "i", "î" = "i", "Î" = "i", "ï" = "i", "Ï" = "i",
  "ĩ" = "i", "Ĩ" = "i", "ī" = "i", "Ī" = "i", "ĭ" = "i", "Ĭ" = "i",
  "į" = "i", "Į" = "i", "ı" = "i", "I" = "i", "ǐ" = "i", "Ǐ" = "i",
  "ị" = "i", "Ị" = "i", "ỉ" = "i", "Ỉ" = "i", "ĵ" = "j", "Ĵ" = "j",
  "ķ" = "k", "Ķ" = "k", "ĺ" = "l", "Ĺ" = "l", "ļ" = "l", "Ļ" = "l",
  "ľ" = "l", "Ľ" = "l", "ŀ" = "l", "Ŀ" = "l", "ł" = "l", "Ł" = "l",
  "ñ" = "n", "Ñ" = "n", "ń" = "n", "Ń" = "n", "ņ" = "n", "Ņ" = "n",
  "ň" = "n", "Ň" = "n", "ŋ" = "n", "Ŋ" = "n", "ò" = "o", "Ò" = "o",
  "ó" = "o", "Ó" = "o", "ô" = "o", "Ô" = "o", "õ" = "o", "Õ" = "o",
  "ö" = "o", "Ö" = "o", "ø" = "o", "Ø" = "o", "ō" = "o", "Ō" = "o",
  "ŏ" = "o", "Ŏ" = "o", "ő" = "o", "Ő" = "o", "ǒ" = "o", "Ǒ" = "o",
  "ọ" = "o", "Ọ" = "o", "ỏ" = "o", "Ỏ" = "o", "ố" = "o", "Ố" = "o",
  "ồ" = "o", "Ồ" = "o", "ổ" = "o", "Ổ" = "o", "ỗ" = "o", "Ỗ" = "o",
  "ộ" = "o", "Ộ" = "o", "ớ" = "o", "Ớ" = "o", "ờ" = "o", "Ờ" = "o",
  "ở" = "o", "Ở" = "o", "ỡ" = "o", "Ỡ" = "o", "ợ" = "o", "Ợ" = "o",
  "ơ" = "o", "Ơ" = "o", "ŕ" = "r", "Ŕ" = "r", "ŗ" = "r", "Ŗ" = "r",
  "ř" = "r", "Ř" = "r", "ś" = "s", "Ś" = "s", "ŝ" = "s", "Ŝ" = "s",
  "ş" = "s", "Ş" = "s", "š" = "s", "Š" = "s", "ș" = "s", "Ș" = "s",
  "ţ" = "t", "Ţ" = "t", "ť" = "t", "Ť" = "t", "ŧ" = "t", "Ŧ" = "t",
  "ț" = "t", "Ț" = "t", "ù" = "u", "Ù" = "u", "ú" = "u", "Ú" = "u",
  "û" = "u", "Û" = "u", "ü" = "u", "Ü" = "u", "ũ" = "u", "Ũ" = "u",
  "ū" = "u", "Ū" = "u", "ŭ" = "u", "Ŭ" = "u", "ů" = "u", "Ů" = "u",
  "ű" = "u", "Ű" = "u", "ų" = "u", "Ų" = "u", "ǔ" = "u", "Ǔ" = "u",
  "ụ" = "u", "Ụ" = "u", "ủ" = "u", "Ủ" = "u", "ứ" = "u", "Ứ" = "u",
  "ừ" = "u", "Ừ" = "u", "ử" = "u", "Ử" = "u", "ữ" = "u", "Ữ" = "u",
  "ự" = "u", "Ự" = "u", "ư" = "u", "Ư" = "u", "ý" = "y", "Ý" = "y",
  "ÿ" = "y", "Ÿ" = "y", "ŷ" = "y", "Ŷ" = "y", "ź" = "z", "Ź" = "z",
  "ż" = "z", "Ż" = "z", "ž" = "z", "Ž" = "z", "æ" = "ae", "Æ" = "ae",
  "œ" = "oe", "Œ" = "oe", "ß" = "ss", "þ" = "th", "Þ" = "th")

names(ACCENT_MAP) <- local({
  nm <- names(ACCENT_MAP)
  Encoding(nm) <- "UTF-8"
  nm
})

normalize_player_name <- function(x) {
  vapply(as.character(x), function(one) {
    if (is.na(one)) return(NA_character_)
    one <- trimws(sub("^[^A-Za-z]+", "", one))
    if (grepl(",", one, fixed = TRUE)) {  # "Last, First" -> "First Last"
      parts <- trimws(strsplit(one, ",", fixed = TRUE)[[1]])
      if (length(parts) >= 2L) one <- paste(parts[2], parts[1])
    }
    if (grepl("[^ -~]", one)) {
      Encoding(one) <- "UTF-8"  # bytes are UTF-8; C locale disagrees
      for (ch in names(ACCENT_MAP)) {
        one <- gsub(ch, ACCENT_MAP[[ch]], one, fixed = TRUE)
      }
    }
    ascii <- iconv(one, from = "UTF-8", to = "ASCII//TRANSLIT",
                   sub = "")
    if (!is.na(ascii)) one <- ascii
    one <- tolower(one)
    one <- gsub("[.'-]", "", one)
    one <- gsub("[^a-z0-9 ]", " ", one)
    words <- strsplit(trimws(gsub("\\s+", " ", one)), " ",
                      fixed = TRUE)[[1]]
    words <- words[!words %in% c("jr", "sr", "ii", "iii", "iv", "v")]
    paste(words, collapse = " ")
  }, character(1), USE.NAMES = FALSE)
}

classify_injury_event <- function(notes) {
  n <- tolower(notes %||% "")
  type <- if (grepl("placed on (the )?(il|injured list|injury list)",
                    n)) {
    "placed_on_il"
  } else if (grepl("activated", n, fixed = TRUE)) {
    "activated"
  } else if (grepl("returned|return to", n)) {
    "returned"
  } else if (grepl("dtd|day.to.day", n)) {
    "injury_dtd"
  } else {
    "other"
  }
  status <- if (grepl("out for (the )?season", n)) {
    "out_for_season"
  } else if (grepl("dtd|day.to.day", n)) {
    "DTD"
  } else if (grepl("placed on (the )?(il|injured list|injury list)",
                   n)) {
    "IL"
  } else {
    NA_character_
  }
  list(type = type, status = status)
}

empty_injury_rows <- function() {
  data.frame(date = as.Date(character(0)),
             team_nickname = character(0),
             acquired = character(0),
             relinquished = character(0),
             notes = character(0),
             stringsAsFactors = FALSE)
}

# Normalise a raw transaction table (airball or parser output) to
# date / team_nickname / acquired / relinquished / notes. Names
# have bullet prefixes stripped; empty names become NA.
parse_injury_rows <- function(raw) {
  if (!is.data.frame(raw) || !nrow(raw)) return(empty_injury_rows())
  pick <- function(aliases) {
    hit <- intersect(tolower(aliases), tolower(names(raw)))
    if (!length(hit)) return(rep(NA_character_, nrow(raw)))
    as.character(raw[[match(hit[1], tolower(names(raw)))]])
  }
  clean_name <- function(x) {
    x <- trimws(sub("^[^A-Za-z]+", "", trimws(x %||% "")))
    x[!nzchar(x)] <- NA_character_
    x
  }
  dates_raw <- pick(c("Date", "date"))
  dates <- suppressWarnings(as.Date(
    dates_raw,
    tryFormats = c("%Y-%m-%d", "%m/%d/%Y", "%Y/%m/%d",
                   "%b %d, %Y", "%d %b %Y")))
  out <- data.frame(
    date = dates,
    team_nickname = trimws(pick(c("Team", "team"))),
    acquired = clean_name(pick(c("Acquired", "acquired"))),
    relinquished = clean_name(pick(c("Relinquished", "relinquished"))),
    notes = trimws(pick(c("Notes", "notes"))),
    stringsAsFactors = FALSE)
  out <- out[!is.na(out$date) &
               (!is.na(out$acquired) | !is.na(out$relinquished)), ]
  out <- out[order(out$date), ]
  rownames(out) <- NULL
  out
}

injury_search_url <- function(nickname, from, to, start) {
  paste0("https://www.prosportstransactions.com/basketball/Search/",
         "SearchResults.php?Player=&Team=",
         gsub(" ", "+", nickname, fixed = TRUE),
         "&BeginDate=", format(from, "%Y-%m-%d"),
         "&EndDate=", format(to, "%Y-%m-%d"),
         "&ILChkBx=yes&InjuriesChkBx=yes&PersonalChkBx=yes",
         "&Submit=Search&start=", start)
}

# Parse one search-results page. Returns the raw transaction
# rows plus page facts the fetch loop needs; challenge / missing
# table are reported, not hidden.
parse_injury_page <- function(body) {
  if (grepl("One moment, please", body, fixed = TRUE)) {
    return(list(challenge = TRUE, has_table = FALSE,
                no_results = FALSE, rows = NULL, n_body_rows = 0L))
  }
  doc <- xml2::read_html(body)
  tables <- xml2::xml_find_all(
    doc, paste0("//table[contains(concat(' ', ",
                "normalize-space(@class), ' '), ' datatable ')]"))
  if (!length(tables)) {
    return(list(challenge = FALSE, has_table = FALSE,
                no_results = grepl("no results|no transactions|0 results",
                                   tolower(body)),
                rows = NULL, n_body_rows = 0L))
  }
  trs <- xml2::xml_find_all(tables[[1]], ".//tr")
  cells <- lapply(trs, function(tr) {
    xml2::xml_text(xml2::xml_find_all(tr, "./th|./td"), trim = TRUE)
  })
  cells <- cells[lengths(cells) > 0L]
  if (!length(cells)) {
    return(list(challenge = FALSE, has_table = TRUE,
                no_results = FALSE, rows = NULL, n_body_rows = 0L))
  }
  header <- gsub("[^a-z]", "", tolower(cells[[1]]))
  has_header <- any(grepl("date", header))
  cols <- if (has_header) {
    match(c("date", "team", "acquired", "relinquished", "notes"),
          header)
  } else {
    1:5
  }
  body_rows <- if (has_header) cells[-1] else cells
  page_rows <- lapply(body_rows, function(r) {
    vals <- ifelse(is.na(cols) | cols > length(r), NA_character_,
                   r[pmin(cols, length(r))])
    stats::setNames(as.list(vals),
                    c("Date", "Team", "Acquired", "Relinquished",
                      "Notes"))
  })
  rows <- if (length(page_rows)) {
    do.call(rbind, lapply(page_rows, as.data.frame,
                          stringsAsFactors = FALSE))
  } else {
    NULL
  }
  list(challenge = FALSE, has_table = TRUE, no_results = FALSE,
       rows = rows, n_body_rows = length(body_rows))
}

# Defensive parser for the same search the airball function runs.
# Fails loudly (caller maps to available = FALSE) on a bot
# challenge, a missing table, or runaway pagination; a page with
# a header-only table or an explicit no-results message is a
# legitimate empty result.
fetch_injuries_parser <- function(nickname, from, to) {
  if (!requireNamespace("httr2", quietly = TRUE) ||
      !requireNamespace("xml2", quietly = TRUE)) {
    stop("httr2/xml2 not available for the injury parser.",
         call. = FALSE)
  }
  started <- Sys.time()
  pages <- list()
  start <- 0L
  repeat {
    req <- httr2::request(injury_search_url(nickname, from, to, start))
    req <- httr2::req_headers(
      req, `User-Agent` = paste0(
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) ",
        "AppleWebKit/605.1.15 (KHTML, like Gecko) ",
        "Version/17.4 Safari/605.1.15"))
    req <- httr2::req_timeout(req, 10)
    req <- httr2::req_error(req, is_error = function(resp) FALSE)
    resp <- httr2::req_perform(req)
    if (httr2::resp_status(resp) != 200L) {
      stop(sprintf(paste0("prosportstransactions.com returned ",
                          "HTTP %d (blocked)."),
                   httr2::resp_status(resp)), call. = FALSE)
    }
    page <- parse_injury_page(httr2::resp_body_string(resp))
    if (page$challenge) {
      stop(paste0("prosportstransactions.com served a bot-challenge ",
                  "page to the API server, so injury transactions ",
                  "cannot be read from this source right now."),
           call. = FALSE)
    }
    if (!page$has_table) {
      if (!length(pages) && page$no_results) {
        return(empty_injury_rows())
      }
      stop(paste0("prosportstransactions.com response had no ",
                  "transaction table (layout change or block)."),
           call. = FALSE)
    }
    if (!is.null(page$rows)) {
      pages[[length(pages) + 1L]] <- page$rows
    }
    if (page$n_body_rows < 25L) break
    start <- start + 25L
    if (start > 25L * 24L) {
      stop("Injury transaction pagination exceeded 25 pages; ",
           "refusing a partial result.", call. = FALSE)
    }
    if (as.numeric(difftime(Sys.time(), started, units = "secs")) > 40) {
      stop("Injury transaction fetch timed out; refusing a ",
           "partial result.", call. = FALSE)
    }
    Sys.sleep(0.2)
  }
  if (!length(pages)) return(empty_injury_rows())
  do.call(rbind, pages)
}

# Fetch injury transactions for a team window, with the 120-day
# lookback. Never errors: failure is available = FALSE + note.
fetch_injury_transactions <- function(team, window_start, window_end,
                                      request_id) {
  nickname <- unname(TEAM_NICKNAMES[team] %||% team)
  fetch_from <- window_start - 7L
  fetch_to <- window_end
  key <- paste(team, fetch_from, fetch_to)
  hit <- .injury_cache[[key]]
  if (!is.null(hit) &&
      as.numeric(difftime(Sys.time(), hit$loaded_at,
                          units = "secs")) < hit$ttl) {
    return(hit$value)
  }
  message("airball_api: fetching injury transactions for ", team,
          " (", fetch_from, " to ", fetch_to, ", request ",
          request_id, ")")
  result <- tryCatch({
    raw <- NULL
    via <- NULL
    # Cached official-report spells for overlapping seasons first.
    seasons <- seq.int(airball_current_season(fetch_from),
                       airball_current_season(fetch_to))
    cached_frames <- lapply(seasons, function(s) {
      c <- read_cached_table("injuries", s)
      if (is.null(c)) return(NULL)
      d <- c$data
      d$Date <- as.Date(d$Date)
      d[d$Team == nickname & d$Date >= fetch_from & d$Date <= fetch_to, ]
    })
    cached_frames <- Filter(Negate(is.null), cached_frames)
    if (length(cached_frames)) {
      raw <- do.call(rbind, cached_frames)
      via <- "cached official injury reports (daily cache)"
    }
    if (is.null(raw) && requireNamespace("airball", quietly = TRUE)) {
      # nba_injuries() has no timeout of its own and swallows
      # errors into NA; bound it and validate the shape.
      setTimeLimit(elapsed = 90, transient = TRUE)
      raw <- tryCatch(
        airball::nba_injuries(
          start_date = format(fetch_from, "%Y-%m-%d"),
          end_date = format(fetch_to, "%Y-%m-%d"),
          team = team),
        error = function(e) NULL)
      setTimeLimit(elapsed = Inf, transient = FALSE)
      if (is.data.frame(raw) &&
          all(c("date", "team", "acquired", "relinquished",
                "notes") %in% tolower(names(raw)))) {
        via <- "airball::nba_injuries"
      } else {
        raw <- NULL
      }
    }
    if (is.null(raw)) {
      raw <- fetch_injuries_parser(nickname, fetch_from, fetch_to)
      via <- "API parser fallback"
    }
    rows <- parse_injury_rows(raw)
    latest <- if (nrow(rows)) max(rows$date) else as.Date(NA)
    events <- NULL
    if (is.data.frame(raw) && "Player" %in% names(raw) && nrow(raw)) {
      events <- data.frame(
        date = as.Date(raw$Date), type = "other",
        status = ifelse(raw$Status %in% c("Questionable", "Doubtful"),
                        "DTD", NA_character_),
        notes = sprintf("%s \u2014 %s (official NBA injury report; first seen %s, last seen %s in sampled reports)",
          raw$Status, raw$Reason, format(as.Date(raw$FirstSeen), "%Y-%m-%d"),
          format(as.Date(raw$LastSeen), "%Y-%m-%d")),
        team_nickname = nickname, name_acquired = NA_character_,
        name_relinquished = normalize_player_name(raw$Player),
        ongoing_candidate = TRUE, stringsAsFactors = FALSE)
      if (is.null(via) || !grepl("cached", via)) via <- "NBA official injury report PDFs"
    }
    list(
      available = TRUE, rows = rows, events = events, via = via,
      fetch_from = fetch_from, fetch_to = fetch_to,
      latest_event_date = latest,
      note = sprintf(
        paste0("Injury transactions for the %s, %s to %s ",
               "(includes a 7-day lookback before the window ",
               "for injuries still ongoing at the window start); ",
               "%d transaction(s) returned%s."),
        nickname, format(fetch_from, "%Y-%m-%d"),
        format(fetch_to, "%Y-%m-%d"), nrow(rows),
        if (is.na(latest)) ""
        else sprintf(", latest dated %s",
                     format(latest, "%Y-%m-%d"))))
  }, error = function(e) {
    setTimeLimit(elapsed = Inf, transient = FALSE)
    pst_error <- conditionMessage(e)
    # ESPN current-injuries fallback, current/near-term windows
    # only: a current snapshot must never be presented as the
    # injury history of a past period.
    # NBA official injury-report PDFs: historical, any window.
    pdf <- tryCatch(fetch_injuries_nba_pdf(team, window_start, window_end),
                    error = function(e2) e2)
    if (!inherits(pdf, "error")) {
      latest <- if (nrow(pdf$rows)) max(pdf$rows$date) else as.Date(NA)
      return(list(
        available = TRUE, rows = pdf$rows, events = pdf$events,
        via = "NBA official injury report PDFs",
        fetch_from = fetch_from, fetch_to = fetch_to,
        latest_event_date = latest,
        note = sprintf(paste0(
          "prosportstransactions.com could not be read (%s), so injuries ",
          "come from the NBA's official injury-report PDFs, sampled ",
          "across the window (%d of %d sampled reports fetched). ",
          "Injury/Illness rows for the %s, deduped by player and reason; ",
          "an injury appearing and resolving between sampled dates can ",
          "be missed. %d injury record(s)."),
          pst_error, pdf$fetched, pdf$sampled, nickname, nrow(pdf$rows))))
    }
    pst_error <- paste0(pst_error, " NBA PDF fallback also failed: ",
                        conditionMessage(pdf))
    today <- Sys.Date()
    if (window_end >= today - 3L && window_start <= today + 14L) {
      espn <- tryCatch(fetch_injuries_espn(team),
                       error = function(e2) e2)
      if (!inherits(espn, "error")) {
        latest <- if (nrow(espn$rows)) max(espn$rows$date)
                  else as.Date(NA)
        return(list(
          available = TRUE, rows = espn$rows, events = espn$events,
          via = "ESPN core API fallback",
          fetch_from = fetch_from, fetch_to = fetch_to,
          latest_event_date = latest,
          note = sprintf(
            paste0("prosportstransactions.com could not be read ",
                   "(%s), so this is ESPN's current injury list ",
                   "for the %s instead: a current snapshot with ",
                   "last-update dates, not a transaction history ",
                   "for the whole period. Injuries that resolved ",
                   "before today may be missing; %d current ",
                   "injury record(s)%s."),
            pst_error, nickname, nrow(espn$rows),
            if (is.na(latest)) ""
            else sprintf(", latest update %s",
                         format(latest, "%Y-%m-%d")))))
      }
      pst_error <- paste0(pst_error, " ESPN fallback also failed: ",
                          conditionMessage(espn))
    }
    list(
      available = FALSE, rows = empty_injury_rows(), via = NA_character_,
      fetch_from = fetch_from, fetch_to = fetch_to,
      latest_event_date = as.Date(NA),
      note = paste0("Injury data unavailable: ", pst_error,
                    " Empty player injury lists mean unknown, ",
                    "not no injuries."))
  })
  message("airball_api: injury transactions for ", team,
          if (result$available) {
            sprintf(" ready (%d rows via %s)", nrow(result$rows),
                    result$via)
          } else {
            paste0(" unavailable: ", result$note)
          })
  .injury_cache[[key]] <- list(
    value = result, loaded_at = Sys.time(),
    ttl = if (!result$available) 30 * 60
          else if (identical(result$via, "ESPN core API fallback"))
            3600
          else 6 * 3600)
  result
}

injuries_payload_block <- function(injuries_loaded, window_start,
                                   window_end) {
  if (is.null(injuries_loaded)) {
    injuries_loaded <- list(
      available = FALSE, rows = empty_injury_rows(),
      via = NA_character_, fetch_from = window_start - 7L,
      fetch_to = window_end, latest_event_date = as.Date(NA),
      note = paste0("Injury data was not fetched for this ",
                    "response. Empty player injury lists mean ",
                    "unknown, not no injuries."))
  }
  source <- if (isTRUE(injuries_loaded$available) &&
                identical(injuries_loaded$via,
                          "NBA official injury report PDFs")) {
    "NBA official injury report PDFs (sampled across the window)"
  } else if (isTRUE(injuries_loaded$available) &&
                identical(injuries_loaded$via,
                          "ESPN core API fallback")) {
    paste0("ESPN current injuries (prosportstransactions.com ",
           "unavailable)")
  } else if (isTRUE(injuries_loaded$available) &&
                identical(injuries_loaded$via,
                          "API parser fallback")) {
    paste0("prosportstransactions.com (API parser fallback; ",
           "airball nba_injuries returned no data)")
  } else {
    "prosportstransactions.com via airball nba_injuries"
  }
  list(
    source = source,
    coverage = list(
      from = format(injuries_loaded$fetch_from, "%Y-%m-%d"),
      to = format(injuries_loaded$fetch_to, "%Y-%m-%d"),
      available = isTRUE(injuries_loaded$available),
      note = injuries_loaded$note,
      via = chr_or_null(injuries_loaded$via) %||% NA_character_,
      events_returned = as.integer(nrow(injuries_loaded$rows)),
      latest_event_date = chr_or_null(format(
        injuries_loaded$latest_event_date, "%Y-%m-%d")) %||%
        NA_character_),
    caveats = list(
      "Injury transactions as reported by the source, not medical records. Descriptions are the source notes verbatim; type and status (DTD, IL, out_for_season) are parsed from those notes.",
      "Events are matched to players by normalised name (accents, punctuation and suffixes stripped). Unmatched transactions are not shown, and no event does not mean a player was healthy.",
      "An injury placed before the window with no activation before the window start is included and marked ongoing_at_window_start. Personal-reason transactions reported by the source are included as type other.",
      "If coverage.available is false, injury status for this window is unknown; do not read empty injury lists as no injuries."
    ))
}

# Per-player injury events overlapping the window: every matched
# event inside the window, plus the latest pre-window placed_on_il
# with no activation/return before the window start.
player_injury_events <- function(events, player_name, window_start,
                                 window_end) {
  if (is.null(events) || !nrow(events)) return(list())
  norm <- normalize_player_name(player_name)
  if (is.na(norm) || !nzchar(norm)) return(list())
  mine <- events[which(events$name_acquired == norm |
                         events$name_relinquished == norm), ]
  if (!nrow(mine)) return(list())
  in_window <- mine$date >= window_start & mine$date <= window_end
  keep <- in_window
  ongoing <- rep(FALSE, nrow(mine))
  pre_placed <- which(mine$date < window_start &
                        (mine$type == "placed_on_il" |
                           mine$ongoing_candidate))
  if (length(pre_placed)) {
    latest <- pre_placed[which.max(mine$date[pre_placed])]
    activated_after <- any(
      mine$type %in% c("activated", "returned") &
        mine$date > mine$date[latest] & mine$date < window_start)
    if (!activated_after) {
      keep[latest] <- TRUE
      ongoing[latest] <- TRUE
    }
  }
  mine <- mine[keep, ]
  ongoing <- ongoing[keep]
  if (!nrow(mine)) return(list())
  type_rank <- match(mine$type, c("placed_on_il", "injury_dtd",
                                  "other", "returned", "activated"))
  ord <- order(mine$date, type_rank)
  mine <- mine[ord, ]
  ongoing <- ongoing[ord]
  lapply(seq_len(nrow(mine)), function(i) {
    list(date = format(mine$date[i], "%Y-%m-%d"),
         type = mine$type[i],
         description = chr_or_null(mine$notes[i]) %||% NA_character_,
         status = mine$status[i],
         team_nickname = chr_or_null(mine$team_nickname[i]) %||%
           NA_character_,
         ongoing_at_window_start = ongoing[i])
  })
}

# Classify + name-normalise fetched rows once for the roster.
prepare_injury_events <- function(injuries_loaded) {
  if (is.null(injuries_loaded) ||
      !isTRUE(injuries_loaded$available)) {
    return(NULL)
  }
  if (!is.null(injuries_loaded$events)) {
    return(injuries_loaded$events)
  }
  if (!nrow(injuries_loaded$rows)) {
    return(NULL)
  }
  rows <- injuries_loaded$rows
  classified <- lapply(rows$notes, classify_injury_event)
  data.frame(
    date = rows$date,
    type = vapply(classified, `[[`, "", "type"),
    status = vapply(classified, function(x) x$status, character(1)),
    notes = rows$notes,
    team_nickname = rows$team_nickname,
    name_acquired = normalize_player_name(rows$acquired),
    name_relinquished = normalize_player_name(rows$relinquished),
    ongoing_candidate = FALSE,
    stringsAsFactors = FALSE)
}

# ESPN current-injuries fallback. prosportstransactions.com
# blocks the API server outright (HTTP 403 from Render, bot
# challenge elsewhere, verified 2026-12-22), so without a fallback
# the injury lists would always be empty in production. ESPN's
# public core API serves each team's current injury list with
# last-update dates. That is a current snapshot, not a
# transaction history: it is only used when the window is
# current or near-term, the source is labelled as ESPN in the
# payload, and the coverage note says resolved injuries may be
# missing. Historical windows keep the honest unavailable flag.
ESPN_TEAM_IDS <- c(
  ATL = 1L, BOS = 2L, NOP = 3L, CHI = 4L, CLE = 5L, DAL = 6L,
  DEN = 7L, DET = 8L, GSW = 9L, HOU = 10L, IND = 11L, LAC = 12L,
  LAL = 13L, MIA = 14L, MIL = 15L, MIN = 16L, BKN = 17L,
  NYK = 18L, ORL = 19L, PHI = 20L, PHX = 21L, POR = 22L,
  SAC = 23L, SAS = 24L, OKC = 25L, UTA = 26L, WAS = 27L,
  TOR = 28L, MEM = 29L, CHA = 30L)

espn_injury_type_status <- function(status) {
  s <- tolower(status %||% "")
  if (grepl("day.to.day|dtd", s)) {
    list(type = "injury_dtd", status = "DTD")
  } else if (grepl("out for (the )?season", s)) {
    list(type = "other", status = "out_for_season")
  } else {
    list(type = "other", status = NA_character_)
  }
}

espn_get_json <- function(url) {
  req <- httr2::request(url)
  req <- httr2::req_headers(req, `User-Agent` = "airball-api/1.0")
  req <- httr2::req_timeout(req, 10)
  req <- httr2::req_error(req, is_error = function(resp) FALSE)
  resp <- httr2::req_perform(req)
  if (httr2::resp_status(resp) != 200L) {
    stop(sprintf("ESPN injuries API returned HTTP %d.",
                 httr2::resp_status(resp)), call. = FALSE)
  }
  jsonlite::fromJSON(httr2::resp_body_string(resp),
                     simplifyVector = FALSE)
}

# Returns list(rows, events): rows in the transaction shape for
# counts/latest date, events pre-classified for the payload.
fetch_injuries_espn <- function(team) {
  team_id <- ESPN_TEAM_IDS[[team]]
  if (is.null(team_id)) {
    stop("No ESPN team id for ", team, ".", call. = FALSE)
  }
  index <- espn_get_json(sprintf(
    paste0("https://sports.core.api.espn.com/v2/sports/basketball/",
           "leagues/nba/teams/%d/injuries?limit=50"), team_id))
  refs <- vapply(index$items %||% list(),
                 function(x) x[["$ref"]] %||% NA_character_,
                 character(1))
  refs <- refs[!is.na(refs)]
  if (length(refs) > 25L) refs <- refs[seq_len(25L)]
  started <- Sys.time()
  events <- list()
  for (ref in refs) {
    if (as.numeric(difftime(Sys.time(), started,
                            units = "secs")) > 30) {
      stop("ESPN injuries fetch timed out.", call. = FALSE)
    }
    inj <- espn_get_json(ref)
    athlete <- espn_get_json(inj$athlete[["$ref"]])
    name <- athlete$displayName %||% athlete$fullName %||%
      NA_character_
    if (is.na(name)) next
    ts <- espn_injury_type_status(inj$status)
    description <- inj$longComment %||% inj$shortComment %||%
      NA_character_
    events[[length(events) + 1L]] <- data.frame(
      date = as.Date(substr(inj$date %||% "", 1, 10)),
      type = ts$type,
      status = ts$status,
      notes = description,
      team_nickname = unname(TEAM_NICKNAMES[team]),
      name_acquired = NA_character_,
      name_relinquished = normalize_player_name(name),
      ongoing_candidate = TRUE,
      stringsAsFactors = FALSE)
  }
  events_df <- if (length(events)) {
    do.call(rbind, events)
  } else {
    data.frame(date = as.Date(character(0)), type = character(0),
               status = character(0), notes = character(0),
               team_nickname = character(0),
               name_acquired = character(0),
               name_relinquished = character(0),
               ongoing_candidate = logical(0),
               stringsAsFactors = FALSE)
  }
  events_df <- events_df[!is.na(events_df$date), ]
  rows <- data.frame(
    date = events_df$date,
    team_nickname = events_df$team_nickname,
    acquired = NA_character_,
    relinquished = events_df$name_relinquished,
    notes = events_df$notes,
    stringsAsFactors = FALSE)
  list(rows = rows, events = events_df)
}

# NBA official injury report PDFs: dated snapshots archived at
# ak-static.cms.nba.com/referee/injury/Injury-Report_<date>_10_30PM.pdf
# (verified accessible 2026-12-22 for Oct-Nov 2026 dates). This is a
# real historical source: sample the 10:30pm ET report across the
# window, extract this team's Injury/Illness rows, dedupe by
# player+reason. Sampled, not daily-complete: an injury that appears
# and resolves between sampled dates can be missed, stated in note.
TEAM_FULL_NAMES <- c(
  ATL="Atlanta Hawks",BOS="Boston Celtics",BKN="Brooklyn Nets",
  CHA="Charlotte Hornets",CHI="Chicago Bulls",CLE="Cleveland Cavaliers",
  DAL="Dallas Mavericks",DEN="Denver Nuggets",DET="Detroit Pistons",
  GSW="Golden State Warriors",HOU="Houston Rockets",IND="Indiana Pacers",
  LAC="LA Clippers",LAL="Los Angeles Lakers",MEM="Memphis Grizzlies",
  MIA="Miami Heat",MIL="Milwaukee Bucks",MIN="Minnesota Timberwolves",
  NOP="New Orleans Pelicans",NYK="New York Knicks",OKC="Oklahoma City Thunder",
  ORL="Orlando Magic",PHI="Philadelphia 76ers",PHX="Phoenix Suns",
  POR="Portland Trail Blazers",SAC="Sacramento Kings",SAS="San Antonio Spurs",
  TOR="Toronto Raptors",UTA="Utah Jazz",WAS="Washington Wizards")

parse_nba_injury_pdf_text <- function(pages, team_full) {
  lines <- unlist(strsplit(paste(pages, collapse="\n"), "\n", fixed=TRUE))
  current_team <- NA_character_
  pending_reason <- ""
  out <- list()
  status_pat <- "(Out|Questionable|Doubtful|Probable|Available)"
  for (ln in lines) {
    for (tn in TEAM_FULL_NAMES) {
      if (grepl(tn, ln, fixed=TRUE)) current_team <- tn
    }
    if (!identical(current_team, team_full)) next
    m <- regmatches(ln, regexec(paste0(
      "([A-Z][A-Za-z'’.-]+(?: [A-Z][A-Za-z'’.-]+)*, ",
      "[A-Z][A-Za-z'’.-]+(?: [A-Z]\\.)?(?: (?:Jr\\.|Sr\\.|II|III|IV))?)",
      "\\s{2,}", status_pat, "\\b\\s*(.*)$"), ln))[[1]]
    if (length(m) < 4L) {
      # Wrapped reason: first line sits above the player row at the
      # far right (pdftotext -layout); remember it for the next row.
      if (grepl("^\\s{60,}Injury/Illness", ln))
        pending_reason <- trimws(ln)
      next
    }
    reason <- trimws(m[4])
    if (!nzchar(reason) && nzchar(pending_reason)) reason <- pending_reason
    pending_reason <- ""
    if (!grepl("Injury/Illness|Return to Competition", reason)) next
    out[[length(out)+1L]] <- data.frame(
      player=m[2], status=m[3], reason=reason, stringsAsFactors=FALSE)
  }
  if (!length(out)) return(NULL)
  do.call(rbind, out)
}

fetch_injuries_nba_pdf <- function(team, window_start, window_end) {
  if (!nzchar(Sys.which("pdftotext")))
    stop("pdftotext (poppler-utils) not available.", call.=FALSE)
  team_full <- unname(TEAM_FULL_NAMES[team])
  # Sample: week before start (ongoing), then every 3 days to end.
  dates <- unique(c(window_start - 7L,
    seq(window_start, window_end, by=3L), window_end))
  if (length(dates) > 14L) dates <- dates[round(seq(1, length(dates), length.out=14))]
  seen <- list(); fetched <- 0L
  for (d in dates) {
    d <- as.Date(d, origin="1970-01-01")
    got <- NULL
    for (tm in c("10_30PM","09_15PM","05_30PM","12_00PM")) {
      url <- sprintf(paste0("https://ak-static.cms.nba.com/referee/injury/",
        "Injury-Report_%s_%s.pdf"), format(d, "%Y-%m-%d"), tm)
      tmp <- tempfile(fileext=".pdf")
      ok <- tryCatch({
        req <- httr2::req_timeout(httr2::request(url), 15)
        req <- httr2::req_error(req, is_error=function(r) FALSE)
        resp <- httr2::req_perform(req)
        if (httr2::resp_status(resp) != 200L) FALSE else {
          writeBin(httr2::resp_body_raw(resp), tmp); TRUE }
      }, error=function(e) FALSE)
      if (isTRUE(ok)) { got <- tmp; break }
    }
    if (is.null(got)) next
    fetched <- fetched + 1L
    pages <- tryCatch(system2("pdftotext", c("-layout", got, "-"),
                              stdout=TRUE, stderr=FALSE),
                      error=function(e) NULL)
    if (is.null(pages)) next
    rows <- parse_nba_injury_pdf_text(pages, team_full)
    if (is.null(rows)) next
    for (i in seq_len(nrow(rows))) {
      key <- paste(normalize_player_name(rows$player[i]), rows$reason[i])
      if (is.null(seen[[key]])) {
        seen[[key]] <- list(player=rows$player[i], status=rows$status[i],
          reason=rows$reason[i], first=d, last=d)
      } else {
        seen[[key]]$last <- d
        pri <- c(Out=5, Doubtful=4, Questionable=3, Probable=2, Available=1)
        if (pri[[rows$status[i]]] > pri[[seen[[key]]$status]])
          seen[[key]]$status <- rows$status[i]
      }
    }
  }
  if (!fetched) stop("No NBA injury report PDFs could be fetched for this window.", call.=FALSE)
  events <- lapply(seen, function(s) data.frame(
    date=s$first, type="other",
    status=if (s$status=="Questionable"||s$status=="Doubtful") "DTD" else NA_character_,
    notes=sprintf("%s — %s (official NBA injury report; first seen %s, last seen %s in sampled reports)",
      s$status, s$reason, format(s$first,"%Y-%m-%d"), format(s$last,"%Y-%m-%d")),
    team_nickname=unname(TEAM_NICKNAMES[team]),
    name_acquired=NA_character_,
    name_relinquished=normalize_player_name(s$player),
    ongoing_candidate=TRUE, stringsAsFactors=FALSE))
  events_df <- if (length(events)) do.call(rbind, events) else data.frame(
    date=as.Date(character(0)),type=character(0),status=character(0),
    notes=character(0),team_nickname=character(0),name_acquired=character(0),
    name_relinquished=character(0),ongoing_candidate=logical(0),
    stringsAsFactors=FALSE)
  rows <- data.frame(date=events_df$date, team_nickname=events_df$team_nickname,
    acquired=NA_character_, relinquished=events_df$name_relinquished,
    notes=events_df$notes, stringsAsFactors=FALSE)
  list(rows=rows, events=events_df, fetched=fetched, sampled=length(dates))
}
