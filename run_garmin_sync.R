# Place beside import_garmin.R and strava_fit_pipeline.R.
# Usage: Rscript run_garmin_sync.R YYYY-MM-DD DRIVE_FOLDER

.garmin_read_csv <- function(path) {
  utils::read.csv(path, colClasses = "character", na.strings = "",
                  check.names = FALSE, fileEncoding = "UTF-8")
}

.garmin_previous_snapshot <- function(drive_folder, files) {
  folders <- list.dirs(drive_folder, recursive = FALSE)
  snapshots <- folders[grepl("^garmin-[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}Z$", basename(folders))]
  seed <- file.path(dirname(drive_folder), "garmin-staging")
  candidates <- c(sort(snapshots, decreasing = TRUE), seed[dir.exists(seed)])
  for (folder in candidates) {
    sizes <- file.size(file.path(folder, files))
    if (!anyNA(sizes) && all(sizes > 0)) return(folder)
  }
  NULL
}

.run_garmin_sync <- function(start_date, drive_folder, script_folder, local_folder) {
  stamp <- format(Sys.time(), "%Y-%m-%d_%H%M%SZ", tz = "UTC")
  snapshot <- paste0("garmin-", stamp)
  log_path <- file.path(local_folder, "sync.log")

  log <- file(log_path, open = "at")
  sink(log)
  sink(log, type = "message")
  on.exit({
    sink(type = "message")
    sink()
    close(log)
  }, add = TRUE)

  writeLines(paste("Starting Garmin sync at", stamp), log)
  tryCatch({
    if (!dir.exists(drive_folder)) stop("The Google Drive folder is unavailable.")
    files <- c("garmin_manifest.csv", "strava_fit_activity_summary.csv",
               "strava_fit_laps_clean.csv", "strava_fit_mile_splits_clean.csv",
               "strava_fit_records_10s_clean.csv")
    previous <- .garmin_previous_snapshot(drive_folder, files)
    previous_ids <- character()
    if (!is.null(previous)) {
      old_manifest <- .garmin_read_csv(file.path(previous, files[1L]))
      old_summary <- .garmin_read_csv(file.path(previous, files[2L]))
      previous_ids <- old_manifest$garmin_activity_id
      if (!length(previous_ids) || anyNA(previous_ids) || anyDuplicated(previous_ids) ||
          !all(grepl("^[1-9][0-9]*$", previous_ids)) ||
          !identical(old_manifest$fit_file_id, paste0("garmin-", previous_ids)) ||
          anyDuplicated(old_summary$fit_file_id) ||
          !setequal(old_manifest$fit_file_id, old_summary$fit_file_id)) {
        stop("The previous Garmin snapshot has an invalid manifest or activity summary.")
      }
      writeLines(paste("Reusing", length(previous_ids), "previously processed activities."), log)
    }

    importer <- new.env()
    sys.source(file.path(script_folder, "import_garmin.R"), envir = importer)
    local_batch <- tempfile("garmin-batch-", tmpdir = local_folder)
    on.exit(unlink(local_batch, recursive = TRUE), add = TRUE)
    result <- importer$import_garmin(
      start_date, local_batch, parser_path = file.path(script_folder, "strava_fit_pipeline.R"),
      skip_activity_ids = previous_ids
    )
    if (is.null(result)) {
      writeLines("No new activities. The previous snapshot is still current.", log)
      return(TRUE)
    }

    local_paths <- file.path(local_batch, files)
    if (!is.null(previous)) {
      for (i in seq_along(files)) {
        old_rows <- .garmin_read_csv(file.path(previous, files[i]))
        new_rows <- .garmin_read_csv(local_paths[i])
        if (!identical(names(old_rows), names(new_rows))) {
          stop("The previous and new CSVs have different columns: ", files[i])
        }
        if (any(new_rows$fit_file_id %in% old_rows$fit_file_id)) {
          stop("The previous and new CSVs contain overlapping activities: ", files[i])
        }
        utils::write.csv(rbind(old_rows, new_rows), local_paths[i],
                         row.names = FALSE, na = "", fileEncoding = "UTF-8")
      }
    }
    sizes <- file.size(local_paths)
    if (anyNA(sizes) || any(sizes <= 0)) stop("The local import did not produce all five CSVs.")

    destination <- file.path(drive_folder, snapshot)
    pending <- tempfile("garmin-pending-", tmpdir = drive_folder)
    if (!dir.create(pending, showWarnings = FALSE)) {
      stop("Could not create a temporary snapshot folder in Google Drive.")
    }
    on.exit(unlink(pending, recursive = TRUE), add = TRUE)
    if (!all(file.copy(local_paths, pending)) ||
        !identical(sizes, file.size(file.path(pending, files)))) {
      stop("The five CSVs could not be copied to the Google Drive folder.")
    }
    if (file.exists(destination) || !file.rename(pending, destination)) {
      stop("Could not publish the completed Garmin snapshot.")
    }
    writeLines(paste0("Copied all five CSVs to ", snapshot, "."), log)
    TRUE
  }, error = function(error) {
    writeLines(paste("Garmin sync failed:", conditionMessage(error)), log)
    FALSE
  })
}

if (sys.nframe() == 0L) {
  args <- commandArgs(trailingOnly = TRUE)
  if (length(args) != 2L) stop("Usage: Rscript run_garmin_sync.R YYYY-MM-DD DRIVE_FOLDER")
  appdata <- Sys.getenv("LOCALAPPDATA")
  if (!nzchar(appdata)) stop("The Windows LOCALAPPDATA folder is unavailable.")
  local_folder <- file.path(appdata, "GarminImport")
  if (!dir.exists(local_folder) && !dir.create(local_folder, recursive = TRUE)) {
    stop("Could not create the local GarminImport folder.")
  }
  script_path <- sub("^--file=", "", grep("^--file=", commandArgs(), value = TRUE)[1L])
  ok <- .run_garmin_sync(args[1L], args[2L], dirname(script_path), local_folder)
  quit(save = "no", status = if (ok) 0L else 1L)
}
