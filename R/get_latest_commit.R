#' Get the latest default-branch commit
#'
#' Retrieve one row per repository configured on a `GitStats` object, without
#' downloading commit history or requiring a date range or matching files.
#'
#' @param gitstats A `GitStats` object.
#' @param on_error Either `"stop"` (default), to stop on a repository failure, or
#'   `"collect"`, to retain successful results and record per-repository failures.
#' @param max_tries Maximum attempts per HTTP request, including the first
#'   attempt. Defaults to three; use one to disable retries.
#' @param verbose Print progress messages. Defaults to `FALSE`.
#' @param progress Display a progress bar. Defaults to `TRUE`.
#' @return A tibble with character columns `repo_fullpath`, `api_url`, `githost`,
#'   `default_branch`, `commit_sha`, and `status`, a UTC `POSIXct` column
#'   `committed_date`, and a list column `error`. Status is `"ok"`, `"empty"`, or
#'   `"error"`. Empty repositories have `NA_character_` SHA and a typed missing
#'   timestamp. With `on_error = "collect"`, failed repositories have missing
#'   commit metadata and the original error condition in `error`; successful
#'   and empty rows contain `NULL` in `error`.
#' @details The SHA and committer timestamp come from the same REST default
#'   branch response on both GitHub and GitLab. This observes the branch head
#'   when the request is served; it is not necessarily the commit most recently
#'   authored or the repository's `last_activity_at`. Archived repositories are
#'   included. Empty repositories are detected before requesting branch commit
#'   details. No commit history or file content is downloaded.
#'
#'   Calls always fetch fresh metadata and run sequentially, independently of
#'   storage caches and `set_parallel()`. HTTP 429, 500, 502, 503, and 504 are
#'   retried using `httr2`'s exponential backoff (or `Retry-After` when supplied),
#'   up to `max_tries` attempts per request. Other HTTP errors are not retried.
#'   Connection failures follow the installed `httr2` version's retry policy.
#'   HTTP errors, including 404 and 409, are never
#'   interpreted as empty repositories. Errors while discovering repositories
#'   abort the call even in collect mode because the repository set is unknown.
#'
#'   Use `on_error = "collect"` for batches, retain the returned table, and
#'   inspect `result$error[result$status == "error"]`. HTTP conditions retain
#'   the response in `$resp`, so `httr2::resp_status(error$resp)` gives the status.
#'   Reconfigure a `GitStats` object with the failed `repo_fullpath` values to
#'   retry only those repositories on the corresponding host.
#'
#'   This function is independent of `get_files()`: repositories with no matching
#'   files still have a row here. Existing `get_files()` SHA metadata observes
#'   the branch head alongside file retrieval; it does not guarantee files were
#'   fetched at that immutable SHA. A separate `get_latest_commit()` call also
#'   cannot identify the exact revision used by an earlier file request.
#'   Existing `get_repos(fill_empty_sha = TRUE)` behavior is unchanged.
#' @examples
#' \dontrun{
#' gs <- create_gitstats() |>
#'   set_github_host(repos = c("r-world-devs/GitStats", "openpharma/visR"))
#' latest <- get_latest_commit(gs, on_error = "collect")
#' latest[latest$status != "error", ]
#' latest$error[latest$status == "error"]
#' }
#' @export
get_latest_commit <- function(gitstats, on_error = c("stop", "collect"),
                              max_tries = 3, verbose = FALSE, progress = TRUE) {
  start_time <- Sys.time()
  on_error <- match.arg(on_error)
  if (!is.numeric(max_tries) || length(max_tries) != 1L ||
        is.na(max_tries) || !is.finite(max_tries) || max_tries < 1 ||
        max_tries != floor(max_tries)) {
    cli::cli_abort("`max_tries` must be a positive whole number.")
  }
  latest_commit <- gitstats$get_latest_commit(
    on_error = on_error, max_tries = max_tries,
    verbose = verbose, progress = progress
  )
  end_time <- Sys.time()
  time_taken <- end_time - start_time
  cli::cli_alert_success("Data pulled in {round(time_taken, 1)} {attr(time_taken, 'units')}")
  return(latest_commit)
}

latest_commit_prototype <- function() {
  dplyr::tibble(
    repo_fullpath = character(), api_url = character(), githost = character(),
    default_branch = character(), commit_sha = character(),
    committed_date = as.POSIXct(character(), tz = "UTC"),
    status = character(), error = list()
  )
}

# Keep strict HTTP handling local to this API; legacy REST callers may expect
# error bodies as values instead of conditions.
latest_commit_request <- function(endpoint, token, max_tries) {
  request <- httr2::request(endpoint)
  if (!is.null(token) && !is.na(token) && nzchar(token)) {
    request <- httr2::req_auth_bearer_token(request, token)
  }
  request |>
    httr2::req_retry(
      max_tries = max_tries,
      is_transient = function(resp) {
        httr2::resp_status(resp) %in% c(429L, 500L, 502L, 503L, 504L)
      }
    ) |>
    httr2::req_perform() |>
    httr2::resp_body_json()
}

latest_commit_repo_endpoint <- function(api_url, host, repo) {
  repo <- url_decode(repo)
  path <- if (host == "GitLab") {
    paste0("/projects/", url_encode(repo))
  } else {
    paste0("/repos/", paste(vapply(strsplit(repo, "/", fixed = TRUE)[[1]],
                                   url_encode, character(1)), collapse = "/"))
  }
  paste0(api_url, path)
}

latest_commit_paginate <- function(endpoint, token, max_tries, since_id = FALSE) {
  result <- list()
  page <- 1L
  since <- 0
  repeat {
    query <- if (since_id) paste0("since=", since) else paste0("page=", page)
    batch <- latest_commit_request(
      paste0(endpoint, "?per_page=100&", query), token, max_tries
    )
    if (length(batch) == 0L) break
    result <- c(result, batch)
    page <- page + 1L
    if (since_id) since <- batch[[length(batch)]]$id
  }
  result
}

latest_commit_repositories <- function(api_url, host, orgs, repos, scope,
                                       token, max_tries) {
  paths <- url_decode(repos)
  if ("all" %in% scope) {
    endpoint <- paste0(api_url, if (host == "GitHub") "/repositories" else "/projects")
    repositories <- latest_commit_paginate(endpoint, token, max_tries, host == "GitHub")
    field <- if (host == "GitHub") "full_name" else "path_with_namespace"
    paths <- c(paths, purrr::map_chr(repositories, field))
  } else if ("org" %in% scope) {
    for (org in orgs) {
      owner_type <- attr(org, "type") %||% "organization"
      owner_path <- if (owner_type == "user") {
        "/users/"
      } else if (host == "GitHub") {
        "/orgs/"
      } else {
        "/groups/"
      }
      suffix <- if (host == "GitHub") "/repos" else "/projects"
      endpoint <- paste0(api_url, owner_path, url_encode(url_decode(org)), suffix)
      repositories <- latest_commit_paginate(endpoint, token, max_tries)
      field <- if (host == "GitHub") "full_name" else "path_with_namespace"
      paths <- c(paths, purrr::map_chr(repositories, field))
    }
  }
  unique(paths)
}

latest_commit_row <- function(repo, api_url, host, token, max_tries, on_error) {
  endpoint <- latest_commit_repo_endpoint(api_url, host, repo)
  row <- dplyr::tibble(
    repo_fullpath = url_decode(repo), api_url = endpoint, githost = host,
    default_branch = NA_character_, commit_sha = NA_character_,
    committed_date = as.POSIXct(NA_character_, tz = "UTC"),
    status = "empty", error = list(NULL)
  )
  tryCatch({
    repository <- latest_commit_request(endpoint, token, max_tries)
    row$default_branch <- repository$default_branch %||% NA_character_
    if (host == "GitLab") {
      empty <- isTRUE(repository$empty_repo)
    } else {
      # GitHub reports a default branch name even for an empty repository.
      branches <- latest_commit_request(paste0(endpoint, "/branches?per_page=1"),
                                        token, max_tries)
      empty <- length(branches) == 0L
    }
    if (empty) return(row)
    if (is.na(row$default_branch) || !nzchar(row$default_branch)) {
      cli::cli_abort("No default branch returned for {.val {repo}}.")
    }
    branch_path <- if (host == "GitHub") "/branches/" else "/repository/branches/"
    branch <- latest_commit_request(
      paste0(endpoint, branch_path, url_encode(row$default_branch)), token, max_tries
    )
    sha <- if (host == "GitHub") branch$commit$sha else branch$commit$id
    date <- if (host == "GitHub") {
      branch$commit$commit$committer$date
    } else {
      branch$commit$committed_date
    }
    if (!is.character(sha) || length(sha) != 1L || is.na(sha) || !nzchar(sha) ||
          !is.character(date) || length(date) != 1L || is.na(date)) {
      cli::cli_abort("Incomplete branch commit metadata for {.val {repo}}.")
    }
    date <- lubridate::ymd_hms(date, tz = "UTC", quiet = TRUE)
    if (is.na(date)) cli::cli_abort("Invalid commit timestamp for {.val {repo}}.")
    row$commit_sha <- sha
    row$committed_date <- date
    row$status <- "ok"
    row
  }, error = function(error) {
    if (on_error == "stop") stop(error)
    row$status <- "error"
    row$error <- list(error)
    row
  })
}
