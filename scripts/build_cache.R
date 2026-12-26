# Build the precomputed season cache in data/cache/.
# Past results never change, but engine fixes (venue table, local
# dates, phase marking) do change past-season rows: rebuild every
# season after such a fix. The daily GitHub Actions job rebuilds
# only the current season. For all of them run the workflow "Update
# season cache" by hand with the seasons, or here:
#   Rscript scripts/build_cache.R 2018 2019 ... 2026
# No arguments = current season only.
# Requires airball + hoopR (same stack as the API image).
suppressPackageStartupMessages({library(airball); library(hoopR)})
source("R/v1.R")        # map_player_logs(), airball_current_season()
source("R/injuries.R")  # check_injury_report()

args <- commandArgs(trailingOnly = TRUE)
seasons <- if (length(args)) as.integer(args) else airball_current_season()
dir.create("data/cache", recursive = TRUE, showWarnings = FALSE)
manifest_path <- "data/cache/manifest.json"
manifest <- if (file.exists(manifest_path))
  jsonlite::fromJSON(manifest_path, simplifyVector = FALSE) else list(seasons = list())
if (is.null(manifest$seasons)) manifest$seasons <- list()

write_csv <- function(df, path) {
  # Dates/times as ISO text; the API reader restores types by column.
  for (nm in names(df)) {
    if (inherits(df[[nm]], "POSIXct"))
      df[[nm]] <- format(df[[nm]], "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
    else if (inherits(df[[nm]], "Date"))
      df[[nm]] <- format(df[[nm]], "%Y-%m-%d")
  }
  utils::write.csv(df, path, row.names = FALSE, na = "")
  nrow(df)
}

for (season in seasons) {
  message("cache: season ", season)
  entry <- list()
  feats <- airball::nba_travel(start_season = season, end_season = season)
  entry$features <- list(
    file = sprintf("features_%d.csv", season),
    rows = write_csv(feats, file.path("data/cache", sprintf("features_%d.csv", season))),
    venue_table_version = attr(feats, "venue_table_version"))
  raw_logs <- hoopR::load_nba_stats_player_game_logs(seasons = season)
  logs <- map_player_logs(as.data.frame(raw_logs))
  entry$player_logs <- list(
    file = sprintf("player_logs_%d.csv", season),
    rows = write_csv(logs, file.path("data/cache", sprintf("player_logs_%d.csv", season))),
    logs_through = format(max(logs$game_date), "%Y-%m-%d"))
  # Injury report: the last version for every game, all statuses.
  report <- airball::nba_injury_report(season = season)
  check <- check_injury_report(report, logs, feats)
  message("cache: injury report ", season, ": ", check$out,
          " players out, ", check$out_but_played, " of them played; ",
          check$without_list, " of ", check$team_games,
          " team games without a list")
  if (!check$ok) {
    stop("The injury report does not match the box scores: ",
         paste(check$examples, collapse = "; "), call. = FALSE)
  }
  # TRUE, FALSE, or the last known answer when no PDF could be read.
  live_check <- attr(report, "live_check")
  if (is.na(live_check)) {
    live_check <- manifest$seasons[[as.character(season)]]$injury_report$live_check
  }
  entry$injury_report <- list(
    file = sprintf("injury_report_%d.csv", season),
    rows = write_csv(report, file.path("data/cache", sprintf("injury_report_%d.csv", season))),
    report_time = iso_utc(attr(report, "report_time")),
    live_check = live_check, out_but_played = check$out_but_played,
    without_list = check$without_list)
  entry$generated_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  manifest$seasons[[as.character(season)]] <- entry
}
manifest$generated_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
writeLines(jsonlite::toJSON(manifest, auto_unbox = TRUE, pretty = TRUE,
                            null = "null"), manifest_path)
message("cache: done, manifest at ", manifest_path)
