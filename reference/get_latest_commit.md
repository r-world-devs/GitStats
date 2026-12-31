# Get the latest default-branch commit

Retrieve one row per repository configured on a `GitStats` object,
without downloading commit history or requiring a date range or matching
files.

## Usage

``` r
get_latest_commit(
  gitstats,
  on_error = c("stop", "collect"),
  max_tries = 3,
  verbose = FALSE,
  progress = TRUE
)
```

## Arguments

- gitstats:

  A `GitStats` object.

- on_error:

  Either `"stop"` (default), to stop on a repository failure, or
  `"collect"`, to retain successful results and record per-repository
  failures.

- max_tries:

  Maximum attempts per HTTP request, including the first attempt.
  Defaults to three; use one to disable retries.

- verbose:

  Print progress messages. Defaults to `FALSE`.

- progress:

  Display a progress bar. Defaults to `TRUE`.

## Value

A tibble with character columns `repo_fullpath`, `api_url`, `githost`,
`default_branch`, `commit_sha`, and `status`, a UTC `POSIXct` column
`committed_date`, and a list column `error`. Status is `"ok"`,
`"empty"`, or `"error"`. Empty repositories have `NA_character_` SHA and
a typed missing timestamp. With `on_error = "collect"`, failed
repositories have missing commit metadata and the original error
condition in `error`; successful and empty rows contain `NULL` in
`error`.

## Details

The SHA and committer timestamp come from the same REST default branch
response on both GitHub and GitLab. This observes the branch head when
the request is served; it is not necessarily the commit most recently
authored or the repository's `last_activity_at`. Archived repositories
are included. Empty repositories are detected before requesting branch
commit details. No commit history or file content is downloaded.

Calls always fetch fresh metadata and run sequentially, independently of
storage caches and
[`set_parallel()`](https://r-world-devs.github.io/GitStats/reference/set_parallel.md).
HTTP 429, 500, 502, 503, and 504 are retried using `httr2`'s exponential
backoff (or `Retry-After` when supplied), up to `max_tries` attempts per
request. Other HTTP errors are not retried. Connection failures follow
the installed `httr2` version's retry policy. HTTP errors, including 404
and 409, are never interpreted as empty repositories. Errors while
discovering repositories abort the call even in collect mode because the
repository set is unknown.

Use `on_error = "collect"` for batches, retain the returned table, and
inspect `result$error[result$status == "error"]`. HTTP conditions retain
the response in `$resp`, so `httr2::resp_status(error$resp)` gives the
status. Reconfigure a `GitStats` object with the failed `repo_fullpath`
values to retry only those repositories on the corresponding host.

This function is independent of
[`get_files()`](https://r-world-devs.github.io/GitStats/reference/get_files.md):
repositories with no matching files still have a row here. Existing
[`get_files()`](https://r-world-devs.github.io/GitStats/reference/get_files.md)
SHA metadata observes the branch head alongside file retrieval; it does
not guarantee files were fetched at that immutable SHA. A separate
`get_latest_commit()` call also cannot identify the exact revision used
by an earlier file request. Existing `get_repos(fill_empty_sha = TRUE)`
behavior is unchanged.

## Examples

``` r
if (FALSE) { # \dontrun{
gs <- create_gitstats() |>
  set_github_host(repos = c("r-world-devs/GitStats", "openpharma/visR"))
latest <- get_latest_commit(gs, on_error = "collect")
latest[latest$status != "error", ]
latest$error[latest$status == "error"]
} # }
```
