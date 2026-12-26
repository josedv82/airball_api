# Injury report for /v1, on top of airball::nba_injury_report().
#
# One list per team per game: the last version of the league's
# official report for that game. airball does the reading; this file
# loads, caches and reshapes. Rules honoured here: a team that has
# not filed is `filed: false` (unknown), never an empty list that
# reads as "nobody is out".

.report_cache <- new.env(parent = emptyenv())

# Seconds a current-season table is served before the NBA's report is
# looked at again. The NBA publishes a new one every 15 minutes.
REPORT_TTL <- 600

# The season's report rows. Past seasons come from data/cache/. The
# current one starts from the cached table and adds what the NBA has
# published since, as long as the last daily build found that airball
# reads the NBA's PDF exactly like the archive (`live_check` in the
# manifest). If that fails the cached table is served as it is: every
# game carries its own report_time, so its age is visible.
load_injury_report <- function(season, request_id) {
  key <- as.character(season)
  now <- Sys.time()
  current <- season >= airball_current_season()
  hit <- .report_cache[[key]]
  if (!is.null(hit) &&
      (!current ||
         as.numeric(difftime(now, hit$loaded_at, units = "secs")) <
           REPORT_TTL)) {
    return(hit$value)
  }
  cached <- read_cached_table("injury_report", season)
  for (nm in c("Player", "PlayerID", "Status", "Reason", "Type")) {
    # No value is "" in the csv. A list without players has them.
    blank <- !is.na(cached$data[[nm]]) & cached$data[[nm]] == ""
    if (any(blank)) cached$data[[nm]][blank] <- NA
  }
  rows <- if (!is.null(hit)) hit$value$rows else cached$data
  # Without a cached table airball makes that check itself.
  trusted <- is.null(rows) || isTRUE(cached$entry$live_check)
  if (is.null(rows) || current) {
    message("airball_api: reading injury report for season ", season,
            " (request ", request_id, ")")
    fresh <- tryCatch(
      airball::nba_injury_report(
        season = season, previous = rows, live = current && trusted),
      error = function(e) e)
    if (inherits(fresh, "error")) {
      message("load_injury_report failed: ", conditionMessage(fresh))
      if (is.null(rows)) {
        return(v1_error(502, "upstream_unavailable",
                        "Injury report source failed; retry later.",
                        request_id))
      }
    } else {
      rows <- fresh
    }
  }
  rows$PlayerID <- as.character(rows$PlayerID)
  result <- list(
    rows = rows, report_time = max(rows$ReportTime),
    source_snapshot_id = paste0("injury-report-", season, "-",
                                iso_utc(max(rows$ReportTime))))
  .report_cache[[key]] <- list(value = result, loaded_at = now)
  result
}

# For /v1/health: how new the report is, and whether the daily build
# found that the PDF reader and the archive agree.
injury_status <- function(season = airball_current_season()) {
  hit <- .report_cache[[as.character(season)]]
  entry <- cache_manifest()$seasons[[as.character(season)]]$injury_report
  list(season = as.integer(season),
       report_time = if (!is.null(hit)) iso_utc(hit$value$report_time)
                     else entry$report_time %||% NA_character_,
       live_check = entry$live_check %||% NA)
}

injury_meta <- function(request_id, loaded, season) {
  meta <- v1_meta(request_id, loaded$source_snapshot_id,
                  is_provisional = season >= airball_current_season())
  meta$data_source <- "NBA official injury reports (sportsdataverse archive and the NBA's PDFs), via airball"
  meta
}

# The report against the box scores: a player listed out cannot have
# played, and every played game needs a list for both teams. The daily
# build stops, and yesterday's file stays, when this does not hold.
check_injury_report <- function(rows, logs, features) {
  played <- paste(logs$player_id, as.Date(logs$game_date))[
    which(logs$minutes > 0)]
  out <- rows[which(rows$Status == "Out"), ]
  wrong <- out[paste(out$PlayerID, out$Date) %in% played, ]
  done <- features[!is.na(features$score_for), ]
  done <- done[as.Date(done$Date) >= min(rows$Date), ]
  no_list <- setdiff(paste(as.Date(done$Date), done$team_tricode),
                     paste(rows$Date, rows$Team)[rows$Filed])
  list(out = nrow(out), out_but_played = nrow(wrong),
       team_games = nrow(done), without_list = length(no_list),
       ok = nrow(out) > 0L && nrow(wrong) <= 0.005 * nrow(out) &&
         length(no_list) <= 0.05 * nrow(done),
       examples = utils::head(paste(wrong$Date, wrong$Team,
                                    wrong$Player), 5L))
}

# --- payloads --------------------------------------------------------------

INJURY_CAVEATS <- list(
  "The last version of the NBA's official injury report for each game, as reported by the teams. Not medical records.",
  "filed = false means the team has not sent its report for that game yet: the list is unknown, not empty.",
  "type is injury (injury or illness), rest, personal, suspension, g_league or other. Players on G League duty are listed by the league but are not hurt.",
  "out_since and missed_before are for players who are out: the first game of this absence, and how many games in a row he had missed before this one.")

# One element per team-game, with its players as a table.
injury_games <- function(rows) {
  key <- paste(rows$Date, rows$Team)
  listed <- !is.na(rows$Player)
  players <- data.frame(
    player_id = rows$PlayerID, player = rows$Player,
    status = rows$Status, reason = rows$Reason, type = rows$Type,
    out_since = format(rows$OutSince, "%Y-%m-%d"),
    missed_before = rows$MissedBefore, stringsAsFactors = FALSE)
  by <- split(which(listed), factor(key[listed], unique(key)))
  first <- match(names(by), key)
  lapply(seq_along(by), function(i) {
    r <- rows[first[i], ]
    p <- players[by[[i]], , drop = FALSE]
    rownames(p) <- NULL
    list(date = format(r$Date, "%Y-%m-%d"), team = r$Team,
         opponent = r$Opponent, is_home = r$Location == "Home",
         filed = r$Filed, report_time = iso_utc(r$ReportTime),
         source = r$Source,
         players = if (nrow(p)) p else list())
  })
}

injury_report_payload <- function(loaded, season, meta, team = NULL,
                                  date = NULL) {
  rows <- loaded$rows
  if (!is.null(team)) rows <- rows[rows$Team == team, ]
  if (!is.null(date)) rows <- rows[rows$Date == date, ]
  games <- injury_games(rows)
  list(data = list(
    season = as.integer(season), team = team %||% NA_character_,
    date = if (is.null(date)) NA_character_ else format(date, "%Y-%m-%d"),
    report_time = iso_utc(loaded$report_time),
    games_count = length(games), games = games,
    caveats = INJURY_CAVEATS), meta = meta)
}

# Who is out now: for each team the newest game it has filed for.
# `next_game` says whether that game is still to come.
injury_current_payload <- function(loaded, meta, team = NULL,
                                   today = as.Date(format(
                                     Sys.time(), "%Y-%m-%d",
                                     tz = "America/New_York"))) {
  rows <- loaded$rows
  if (!is.null(team)) rows <- rows[rows$Team == team, ]
  filed <- rows[rows$Filed, ]
  last <- tapply(as.numeric(filed$Date), filed$Team, max)
  filed <- filed[as.numeric(filed$Date) == last[filed$Team], ]
  waiting <- rows[!rows$Filed & rows$Date >= today, ]
  games <- lapply(injury_games(filed), function(g) {
    later <- waiting[waiting$Team == g$team &
                       waiting$Date > as.Date(g$date), ]
    g$next_game <- as.Date(g$date) >= today
    g$not_filed_yet <- if (nrow(later)) {
      format(min(later$Date), "%Y-%m-%d")
    } else NA_character_
    g
  })
  games <- games[order(vapply(games, `[[`, "", "team"))]
  list(data = list(
    team = team %||% NA_character_,
    report_time = iso_utc(loaded$report_time),
    teams_count = length(games), teams = games,
    caveats = c(INJURY_CAVEATS, list(
      "next_game = false: the team has not filed for a coming game, so this is the list of its last one. not_filed_yet names the next game on the report without a list."))),
    meta = meta)
}

# --- the `injuries` part of the players road-trip payload -------------------

# Listings of one team in a window, one row per absence (or per
# reason, for players who were listed but not out).
injury_window <- function(loaded, team, window_start, window_end) {
  if (is.null(loaded) || is_v1_error(loaded)) return(NULL)
  r <- loaded$rows
  r <- r[r$Team == team & !is.na(r$Player) & r$Date <= window_end &
           r$Date >= window_start & r$Type != "g_league" &
           r$Status %in% c("Out", "Doubtful", "Questionable"), ]
  r <- r[order(r$Date), ]
  out <- r$Status == "Out"
  r$first <- r$Date
  r$first[out] <- r$OutSince[out]
  key <- paste(ifelse(is.na(r$PlayerID), r$Player, r$PlayerID), out,
               ifelse(out, format(r$first), r$Reason))
  ends <- !duplicated(key, fromLast = TRUE)
  last <- r[ends, ]
  last$first <- r$first[match(key[ends], key)]
  last$games <- as.integer(table(key)[key[ends]])
  last[order(last$first, last$Player), ]
}

# The entries of one player. Field names are those this route has
# always had; status is the league's own word.
player_listings <- function(window, player_id, window_start) {
  if (is.null(window)) return(list())
  mine <- window[window$PlayerID %in% player_id, ]
  lapply(seq_len(nrow(mine)), function(i) {
    r <- mine[i, ]
    first <- format(r$first, "%Y-%m-%d")
    last <- format(r$Date, "%Y-%m-%d")
    list(date = first, last_date = last, type = r$Type,
         status = r$Status, reason = r$Reason,
         games_in_window = r$games,
         description = sprintf(
           "%s \u2014 %s (official NBA injury report; first seen %s, last seen %s)",
           r$Status, r$Reason, first, last),
         ongoing_at_window_start = r$first < window_start)
  })
}

injury_window_block <- function(loaded, window, roster_ids,
                                window_start, window_end) {
  ok <- !is.null(window)
  absent <- if (ok) window[!window$PlayerID %in% roster_ids, ]
  ids <- if (ok) unique(absent$PlayerID)
  list(
    source = "NBA official injury reports, via airball",
    coverage = list(
      from = format(window_start, "%Y-%m-%d"),
      to = format(window_end, "%Y-%m-%d"), available = ok,
      report_time = if (ok) iso_utc(loaded$report_time)
                    else NA_character_,
      note = if (ok) "The last version of the report for each game."
             else paste("The injury report could not be read. Empty",
                        "lists mean unknown, not no injuries.")),
    not_on_roster_yet = lapply(ids, function(id) list(
      player_id = id,
      player = absent$Player[match(id, absent$PlayerID)],
      injuries = player_listings(absent, id, window_start))),
    caveats = c(INJURY_CAVEATS[1], list(
      "not_on_roster_yet: players on the report who have not appeared for this team this season, so they are not in `players`.",
      "If coverage.available is false, injury status for this window is unknown; do not read empty lists as no injuries.")))
}
