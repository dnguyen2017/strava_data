# R >= 4.1. Install httr2 and keyring, then run the parser's setup.R once.
# Save the Garmin key with keyring::key_set("garmin-api-key").
# Usage: Rscript import_garmin.R YYYY-MM-DD NEW_OUTPUT_DIR
# Choose a private output directory outside your Git checkout.

.garmin_url <- "https://personal.connectapi.garmin.com"

.garmin_token <- function() {
  key <- keyring::key_get("garmin-api-key")
  token <- httr2::request(paste0(
    .garmin_url, "/personalapitoken-service/personal-api/personal-api-key/token"
  )) |>
    httr2::req_method("POST") |>
    httr2::req_headers(Authorization = paste("ApiKey", key)) |>
    httr2::req_timeout(30) |>
    httr2::req_perform() |>
    httr2::resp_body_string() |>
    trimws()
  if (!nzchar(token)) stop("Garmin returned an empty access token.")
  token
}

.garmin_request <- function(path, token) {
  httr2::request(paste0(.garmin_url, path)) |>
    httr2::req_auth_bearer_token(token) |>
    httr2::req_timeout(90) |>
    httr2::req_retry(max_tries = 3)
}

.garmin_page <- function(token, start_date, offset) {
  .garmin_request("/activitylist-service/activities/search/activities", token) |>
    httr2::req_headers(Accept = "*/*") |>
    httr2::req_url_query(
      start = offset, limit = 20L, startDate = start_date, activityType = "running"
    ) |>
    httr2::req_perform() |>
    httr2::resp_body_json(simplifyVector = FALSE)
}

.garmin_activity_row <- function(activity) {
  id <- activity$activityId
  if (is.numeric(id)) {
    if (length(id) != 1L || !is.finite(id) || id != trunc(id) || id >= 2^53) {
      stop("Garmin returned an activity ID that cannot be represented exactly.")
    }
    id <- sprintf("%.0f", id)
  }
  if (!is.character(id) || length(id) != 1L || !grepl("^[1-9][0-9]*$", id)) {
    stop("Garmin's activity listing is missing a valid activity ID.")
  }
  data.frame(
    garmin_activity_id = id,
    fit_file_id = paste0("garmin-", id),
    activity_name = if (is.null(activity$activityName)) NA_character_ else activity$activityName,
    activity_type = if (is.null(activity$activityType$typeKey)) NA_character_ else activity$activityType$typeKey
  )
}

.garmin_list <- function(token, start_date) {
  offset <- 0L
  pages <- list()
  seen_ids <- character()
  repeat {
    page <- .garmin_page(token, start_date, offset)
    if (!is.list(page) || !is.null(names(page))) {
      stop("Garmin returned an unexpected activity listing.")
    }
    if (!length(page)) break
    rows <- do.call(rbind, lapply(page, .garmin_activity_row))
    new_rows <- !duplicated(rows$garmin_activity_id) & !(rows$garmin_activity_id %in% seen_ids)
    if (!any(new_rows)) stop("Garmin repeated a page of activities. Retry the import.")
    pages[[length(pages) + 1L]] <- rows[new_rows, , drop = FALSE]
    seen_ids <- c(seen_ids, rows$garmin_activity_id[new_rows])
    offset <- offset + length(page)
  }
  if (!length(pages)) stop("Garmin returned no runs for the requested start date.")
  do.call(rbind, pages)
}

.garmin_download_fit <- function(token, activity_id, fit_path, archive_path) {
  .garmin_request(paste0("/download-service/files/activity/", activity_id), token) |>
    httr2::req_headers(Accept = "application/zip, application/x-zip-compressed, application/octet-stream") |>
    httr2::req_perform(path = archive_path) |>
    invisible()

  .garmin_extract_fit(archive_path, fit_path)
}

.garmin_extract_fit <- function(archive_path, fit_path) {
  members <- utils::unzip(archive_path, list = TRUE)$Name
  fit_member <- members[grepl("[.]fit$", members, ignore.case = TRUE)]
  if (length(fit_member) != 1L) stop("Expected exactly one FIT file in the Garmin download.")

  # Read the member directly so the archive cannot choose its destination path.
  input <- unz(archive_path, fit_member, open = "rb")
  on.exit(close(input), add = TRUE)
  output <- file(fit_path, open = "wb")
  on.exit(close(output), add = TRUE)
  repeat {
    bytes <- readBin(input, "raw", n = 65536L)
    if (!length(bytes)) break
    writeBin(bytes, output)
  }
}

import_garmin <- function(start_date, output_dir, parser_path = "strava_fit_pipeline.R",
                          skip_activity_ids = character()) {
  date_text <- as.character(start_date)
  date <- as.Date(date_text, format = "%Y-%m-%d")
  if (length(date) != 1L || is.na(date) || format(date, "%Y-%m-%d") != date_text) {
    stop("Use a start date in YYYY-MM-DD format.")
  }
  output_dir <- path.expand(output_dir)
  parent <- normalizePath(dirname(output_dir), mustWork = TRUE)
  output_dir <- file.path(parent, basename(output_dir))
  if (file.exists(output_dir)) stop("Choose a new output directory. The path already exists.")

  parser <- new.env()
  sys.source(parser_path, envir = parser)
  work_dir <- tempfile("garmin-import-", tmpdir = parent)
  if (!dir.create(work_dir, mode = "0700")) stop("Could not create the staging directory.")
  on.exit(unlink(work_dir, recursive = TRUE), add = TRUE)
  fit_dir <- file.path(work_dir, "fit")
  if (!dir.create(fit_dir)) stop("Could not create the temporary FIT directory.")

  token <- .garmin_token()
  manifest <- .garmin_list(token, date_text)
  manifest <- manifest[!(manifest$garmin_activity_id %in% skip_activity_ids), , drop = FALSE]
  if (!nrow(manifest)) {
    message("No new Garmin activities to process.")
    return(invisible(NULL))
  }
  archive_path <- file.path(work_dir, "activity.zip")
  for (i in seq_len(nrow(manifest))) {
    message("Downloading activity ", i, " of ", nrow(manifest))
    .garmin_download_fit(token, manifest$garmin_activity_id[i],
                         file.path(fit_dir, paste0(manifest$fit_file_id[i], ".fit")), archive_path)
  }

  parsed_dir <- file.path(work_dir, "parsed")
  tryCatch(
    parser$process_strava(input = fit_dir, output_dir = parsed_dir, strict = TRUE),
    error = function(error) {
      log_path <- file.path(parsed_dir, "fit_parse_log.csv")
      if (file.exists(log_path)) {
        log <- utils::read.csv(log_path, colClasses = "character")
        failures <- log$error[log$status == "error"]
        if (length(failures)) {
          stop(length(failures), " FIT file(s) failed. First parser error: ", failures[1L],
               call. = FALSE)
        }
      }
      stop(error)
    }
  )
  summary <- utils::read.csv(file.path(parsed_dir, "strava_fit_activity_summary.csv"),
                             colClasses = "character")
  if (anyDuplicated(summary$fit_file_id) || !setequal(summary$fit_file_id, manifest$fit_file_id)) {
    stop("Parsed activities do not match the Garmin manifest.")
  }
  manifest$activity_date_utc <- summary$activity_date_utc[match(manifest$fit_file_id, summary$fit_file_id)]

  output_names <- c("activity_summary", "laps_clean", "mile_splits_clean", "records_10s_clean")
  csv_names <- paste0("strava_fit_", output_names, ".csv")
  staged_dir <- file.path(work_dir, "publish")
  if (!dir.create(staged_dir) || !all(file.copy(file.path(parsed_dir, csv_names), staged_dir))) {
    stop("Could not stage all four parser outputs.")
  }
  utils::write.csv(manifest, file.path(staged_dir, "garmin_manifest.csv"),
                   row.names = FALSE, na = "", fileEncoding = "UTF-8")
  if (file.exists(output_dir) || !file.rename(staged_dir, output_dir)) {
    stop("Could not publish the batch to the new output directory.")
  }
  message("Staged ", nrow(manifest), " Garmin activities.")
  invisible(output_dir)
}

if (sys.nframe() == 0L) {
  args <- commandArgs(trailingOnly = TRUE)
  usage <- "Usage: Rscript import_garmin.R YYYY-MM-DD NEW_OUTPUT_DIR"
  if (!length(args) || args[1L] %in% c("-h", "--help")) {
    cat(usage, "\n")
  } else {
    if (length(args) != 2L) stop(usage)
    script_path <- sub("^--file=", "", grep("^--file=", commandArgs(), value = TRUE)[1L])
    import_garmin(args[1L], args[2L], file.path(dirname(script_path), "strava_fit_pipeline.R"))
  }
}
