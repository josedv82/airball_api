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
  result <- tryCatch({
    if (nzchar(fixture)) {
      text <- paste(readLines(fixture, warn = FALSE), collapse = "\n")
      games <- airball::parse_schedule_cdn(text)
      list(features = airball::compute_travel_features(games),
           source_snapshot_id = "synthetic-fixture",
           is_provisional = TRUE)
    } else {
      list(features = airball::nba_travel(start_season = season,
                                          end_season = season),
           source_snapshot_id = NULL,  # [VERIFY] stamp from CDN cache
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
  result$venue_table_version <-
    attr(result$features, "venue_table_version") %||% NULL
  if (!nzchar(fixture)) {
    .feature_cache[[as.character(season)]] <-
      list(value = result, loaded_at = Sys.time())
  }
  result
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
  list(
    game_id = display_game_id(r$game_id_nba, r$game_id_espn),
    game_id_nba = chr_or_null(r$game_id_nba),
    game_id_espn = chr_or_null(r$game_id_espn),
    season = int_or_null(r$Season),
    season_phase = chr_or_null(r$season_phase),
    tipoff_utc = iso_utc(r$tipoff_utc),
    game_date_local = format(as.Date(r$Date), "%Y-%m-%d"),
    team = r$team_tricode,
    opponent = r$opponent_tricode,
    is_home = identical(r$Location, "Home"),
    is_neutral_site = isTRUE(r$is_neutral_site),
    venue_name = chr_or_null(r$Venue),
    venue_city = chr_or_null(r$City),
    venue_tz = chr_or_null(r$TZ),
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

# Leg totals are never partial sums (feature dictionary sections
# 5.6/7, same discipline as cumulative travel in airball): if any
# in-scope leg is missing the total is NULL + incomplete_window.
# A season opener (rest_reason "no_previous_game") has no inbound
# leg, so it is out of scope rather than a missing leg -- otherwise
# every season total would be null by construction.
leg_totals <- function(mine) {
  reason <- mine$rest_reason %||% rep(NA_character_, nrow(mine))
  in_scope <- is.na(reason) | reason != "no_previous_game"
  km <- mine$Distance_direct_km[in_scope]
  shift <- mine[["Shift (hrs)"]][in_scope]
  travel_incomplete <- anyNA(km)
  tz_incomplete <- anyNA(shift)
  list(
    total_travel_km = if (travel_incomplete) NULL
                      else round(sum(km), 1),
    total_travel_mi = if (travel_incomplete) NULL
                      else round(sum(km) * 0.621371, 1),
    total_travel_incomplete = travel_incomplete,
    total_travel_null_reason = if (travel_incomplete)
                                 "incomplete_window" else NULL,
    net_tz_shift_hours = if (tz_incomplete) NULL
                         else num_or_null(sum(shift)),
    net_tz_shift_incomplete = tz_incomplete,
    net_tz_shift_null_reason = if (tz_incomplete)
                                 "incomplete_window" else NULL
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
        from_lat = num_or_null(mine$Latitude[i - 1L]),
        from_lon = num_or_null(mine$Longitude[i - 1L]),
        to_city = chr_or_null(mine$City[i]),
        to_lat = num_or_null(mine$Latitude[i]),
        to_lon = num_or_null(mine$Longitude[i]),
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
        net_tz_shift_hours = totals$net_tz_shift_hours,
        net_tz_shift_incomplete = totals$net_tz_shift_incomplete,
        net_tz_shift_null_reason = totals$net_tz_shift_null_reason,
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
        "Total travel is unavailable: at least one inbound leg in this window is missing, and a partial sum is never presented as complete (incomplete_window)."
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
      net_tz_shift_hours = totals$net_tz_shift_hours,
      net_tz_shift_incomplete = totals$net_tz_shift_incomplete,
      net_tz_shift_null_reason = totals$net_tz_shift_null_reason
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

density_payload <- function(features, season, meta) {
  d <- airball::nba_density(features)
  rows <- lapply(seq_len(nrow(d)), function(i) {
    r <- d[i, ]
    list(game_id_nba = chr_or_null(r$game_id_nba),
         game_id_espn = chr_or_null(r$game_id_espn),
         season = int_or_null(r$Season),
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
         definition = "rest_days_calendar == 0.")
  )
  list(data = list(feature_set_version = FEATURE_SET_VERSION,
                   features = feats),
       meta = meta)
}
