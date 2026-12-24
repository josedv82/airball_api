# Build the precomputed season cache in data/cache/.
# Past results never change, but engine fixes (venue table, local
# dates, phase marking) do change past-season rows: rebuild every
# season after such a fix. The daily GitHub Actions job rebuilds
# only the current season; a push touching this script rebuilds
# 2018-2026 (see .github/workflows/update-cache.yml). Run manually for a backfill:
#   Rscript scripts/build_cache.R 2018 2019 ... 2026
# No arguments = current season only.
# Requires airball + hoopR (same stack as the API image).
suppressPackageStartupMessages({library(airball); library(hoopR)})
source("R/v1.R")  # map_player_logs(), airball_current_season()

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
  # Injuries: official-report spells for the season window.
  inj <- airball::nba_injuries(
    start_date = sprintf("%d-10-01", season),
    end_date = sprintf("%d-06-30", season + 1L))
  if (!is.data.frame(inj)) inj <- data.frame()
  entry$injuries <- list(
    file = sprintf("injuries_%d.csv", season),
    rows = write_csv(inj, file.path("data/cache", sprintf("injuries_%d.csv", season))))
  entry$generated_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  manifest$seasons[[as.character(season)]] <- entry
}
manifest$generated_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
writeLines(jsonlite::toJSON(manifest, auto_unbox = TRUE, pretty = TRUE,
                            null = "null"), manifest_path)
message("cache: done, manifest at ", manifest_path)
