latest_response <- function(body, status = 200L) {
  httr2::response(
    status_code = status,
    headers = list(`content-type` = "application/json"),
    body = charToRaw(jsonlite::toJSON(body, auto_unbox = TRUE, null = "null"))
  )
}

latest_fixture <- function(host, date = "2026-01-02T03:04:05+02:00", archived = FALSE) {
  repository <- list(default_branch = "release/main", archived = archived)
  if (host == "GitLab") repository$empty_repo <- FALSE
  branch <- if (host == "GitHub") {
    list(commit = list(sha = "head-sha", commit = list(
      author = list(date = "2000-01-01T00:00:00Z"),
      committer = list(date = date)
    )))
  } else {
    list(commit = list(id = "head-sha", committed_date = date,
                       authored_date = "2000-01-01T00:00:00Z"))
  }
  list(repository = repository, branch = branch)
}

latest_mock <- function(host, fixture = latest_fixture(host), repo_status = 200L,
                        branch_status = 200L, empty = FALSE) {
  requests <- character()
  mock <- function(req) {
    requests <<- c(requests, req$url)
    if (grepl("/branches\\?", req$url)) {
      return(latest_response(if (empty) list() else list(list(name = "release/main"))))
    }
    if (grepl("/branches/", req$url)) {
      return(latest_response(fixture$branch, branch_status))
    }
    repository <- fixture$repository
    if (host == "GitLab") repository$empty_repo <- empty
    latest_response(repository, repo_status)
  }
  list(mock = mock, requests = function() requests)
}

for (platform in c("GitHub", "GitLab")) {
  local({
    host <- platform
    api <- if (host == "GitHub") "https://api.github.com" else "https://gitlab.com/api/v4"
    test_that(paste(host, "returns paired commit metadata, including archived repositories"), {
      for (archived in c(FALSE, TRUE)) {
        fixture <- latest_fixture(host, archived = archived)
        mocked <- latest_mock(host, fixture)
        withr::local_options(httr2_mock = mocked$mock)
        row <- latest_commit_row("group/sub/repo", api, host, NULL, 1, "stop")
        expect_identical(row$commit_sha, "head-sha")
        expect_equal(row$committed_date, as.POSIXct("2026-01-02 01:04:05", tz = "UTC"))
        expect_identical(attr(row$committed_date, "tzone"), "UTC")
        expect_identical(row$status, "ok")
        expect_identical(row$error, list(NULL))
        expect_identical(row$default_branch, "release/main")
        expect_match(tail(mocked$requests(), 1), "branches/release%2Fmain$")
        expect_false(any(grepl("commits|contents|files", mocked$requests())))
      }
    })

    test_that(paste(host, "returns typed missing metadata without requesting a nonexistent commit"), {
      mocked <- latest_mock(host, empty = TRUE)
      withr::local_options(httr2_mock = mocked$mock)
      row <- latest_commit_row("org/empty", api, host, NULL, 1, "stop")
      expect_identical(row$commit_sha, NA_character_)
      expect_identical(row$committed_date, as.POSIXct(NA_character_, tz = "UTC"))
      expect_identical(row$status, "empty")
      expect_identical(row$error, list(NULL))
      expect_false(any(grepl("/branches/", mocked$requests())))
    })

    test_that(paste(host, "does not mistake HTTP errors for empty repositories"), {
      for (status in c(401L, 403L, 404L, 409L, 500L)) {
        mocked <- latest_mock(host, repo_status = status)
        withr::local_options(httr2_mock = mocked$mock)
        row <- latest_commit_row("org/repo", api, host, NULL, 1, "collect")
        expect_identical(row$status, "error")
        expect_s3_class(row$error[[1]], "httr2_http")
        expect_identical(httr2::resp_status(row$error[[1]]$resp), status)
        expect_identical(row$commit_sha, NA_character_)
        expect_error(latest_commit_row("org/repo", api, host, NULL, 1, "stop"),
                     class = "httr2_http")
      }
      mocked <- latest_mock(host, branch_status = 404L)
      withr::local_options(httr2_mock = mocked$mock)
      row <- latest_commit_row("org/repo", api, host, NULL, 1, "collect")
      expect_identical(row$status, "error")
      expect_identical(row$default_branch, "release/main")
      expect_identical(row$commit_sha, NA_character_)
    })

    test_that(paste(host, "retries transient failures and retains persistent failures"), {
      for (status in c(429L, 500L, 502L, 503L, 504L)) {
        mocked <- latest_mock(host)
        calls <- 0L
        testthat::local_mocked_bindings(req_perform1 = function(req, ...) {
          calls <<- calls + 1L
          if (calls == 1L) {
            response <- latest_response(list(message = "Try again"), status)
            response$headers[["retry-after"]] <- "0"
            return(response)
          }
          mocked$mock(req)
        }, .package = "httr2")
        row <- latest_commit_row("org/repo", api, host, NULL, 2, "collect")
        expect_identical(row$status, "ok")
        expect_equal(calls, length(mocked$requests()) + 1L)
      }
      calls <- 0L
      testthat::local_mocked_bindings(req_perform1 = function(req, ...) {
        calls <<- calls + 1L
        response <- latest_response(list(message = "Unavailable"), 503L)
        response$headers[["retry-after"]] <- "0"
        response
      }, .package = "httr2")
      row <- latest_commit_row("org/repo", api, host, NULL, 2, "collect")
      expect_equal(calls, 2L)
      expect_identical(row$status, "error")
      expect_s3_class(row$error[[1]], "httr2_http_503")
    })

    test_that(paste(host, "rejects missing or invalid commit timestamps"), {
      for (date in c("invalid", NA_character_)) {
        mocked <- latest_mock(host, latest_fixture(host, date = date))
        withr::local_options(httr2_mock = mocked$mock)
        row <- latest_commit_row("org/repo", api, host, NULL, 1, "collect")
        expect_identical(row$status, "error")
        expect_identical(row$commit_sha, NA_character_)
        expect_true(is.na(row$committed_date))
      }
    })

    test_that(paste(host, "normalizes negative offsets and fractional seconds"), {
      mocked <- latest_mock(host, latest_fixture(host, "2026-01-01T22:34:05.125-02:30"))
      withr::local_options(httr2_mock = mocked$mock)
      row <- latest_commit_row("org/repo", api, host, NULL, 1, "stop")
      expect_equal(row$committed_date,
                   as.POSIXct("2026-01-02 01:04:05", tz = "UTC") + 0.125)
    })

    test_that(paste(host, "retains connection failures as errors"), {
      withr::local_options(httr2_mock = function(req) stop("Connection failed"))
      row <- latest_commit_row("org/repo", api, host, NULL, 1, "collect")
      expect_identical(row$status, "error")
      expect_match(conditionMessage(row$error[[1]]), "Connection failed")
    })
  })
}

test_that("public API combines hosts and retains results when some repositories fail", {
  gs <- create_test_gitstats(hosts = 2)
  hosts <- gs$.__enclos_env__$private$hosts
  for (host in hosts) {
    host$.__enclos_env__$private$orgs <- NULL
    host$.__enclos_env__$private$searching_scope <- "repo"
    host$.__enclos_env__$private$repos_fullnames <- c("org/ok", "org/missing", "org/empty")
  }
  withr::local_options(httr2_mock = function(req) {
    platform <- if (grepl("github", req$url)) "GitHub" else "GitLab"
    if (grepl("missing", req$url)) return(latest_response(list(), 404L))
    latest_mock(platform, empty = grepl("empty", req$url))$mock(req)
  })
  result <- get_latest_commit(gs, on_error = "collect", max_tries = 1, progress = FALSE)
  expect_equal(nrow(result), 6L)
  expect_identical(result$status, rep(c("ok", "error", "empty"), 2))
  expect_identical(result$githost, rep(c("GitHub", "GitLab"), each = 3))
  expect_identical(names(result), names(latest_commit_prototype()))
  expect_error(get_latest_commit(gs, max_tries = 1, progress = FALSE), class = "httr2_http")
})

test_that("latest commit retrieval is independent of file matches and caches", {
  gs <- create_test_gitstats(hosts = 1)
  private <- gs$.__enclos_env__$private$hosts[[1]]$.__enclos_env__$private
  private$orgs <- NULL
  private$repos_fullnames <- "org/repo"
  private$searching_scope <- "repo"
  gs$.__enclos_env__$private$storage_backend$save("files", data.frame())
  gs$.__enclos_env__$private$storage_backend$save("repositories", data.frame())
  mocked <- latest_mock("GitHub")
  withr::local_options(httr2_mock = mocked$mock)
  result <- get_latest_commit(gs, max_tries = 1, progress = FALSE)
  expect_identical(result$status, "ok")
  expect_identical(result$commit_sha, "head-sha")
  expect_false(any(grepl("files|contents", mocked$requests())))
})

test_that("repository discovery paginates, deduplicates and propagates errors", {
  requests <- character()
  withr::local_options(httr2_mock = function(req) {
    requests <<- c(requests, req$url)
    page <- sub(".*page=", "", req$url)
    if (page == "1") return(latest_response(list(list(full_name = "org/one"))))
    if (page == "2") return(latest_response(list(list(full_name = "org/two"))))
    latest_response(list())
  })
  expect_equal(latest_commit_repositories("https://api.github.com", "GitHub",
                                          list("org"), "org/one", c("org", "repo"), NULL, 1),
               c("org/one", "org/two"))
  expect_length(requests, 3L)
  gs <- create_test_gitstats(hosts = 1)
  withr::local_options(httr2_mock = function(req) latest_response(list(), 403L))
  expect_error(get_latest_commit(gs, on_error = "collect", max_tries = 1), class = "httr2_http_403")
})

test_that("GitLab discovery supports nested groups and user projects", {
  requests <- character()
  withr::local_options(httr2_mock = function(req) {
    requests <<- c(requests, req$url)
    if (grepl("page=1$", req$url)) {
      return(latest_response(list(list(path_with_namespace = "group/sub/repo"))))
    }
    latest_response(list())
  })
  for (owner in list("group/sub", structure("user", type = "user"))) {
    paths <- latest_commit_repositories("https://gitlab.com/api/v4", "GitLab",
                                         list(owner), NULL, "org", NULL, 1)
    expect_identical(paths, "group/sub/repo")
  }
  expect_match(requests[1], "/groups/group%2Fsub/projects")
  expect_match(requests[3], "/users/user/projects")
})

test_that("host-wide discovery uses GitHub's ID cursor and GitLab's pages", {
  for (host in c("GitHub", "GitLab")) {
    requests <- character()
    withr::local_options(httr2_mock = function(req) {
      requests <<- c(requests, req$url)
      if (length(requests) > 1L) return(latest_response(list()))
      latest_response(list(list(id = 42L, full_name = "org/repo",
                                 path_with_namespace = "org/repo")))
    })
    paths <- latest_commit_repositories("https://example.test/api", host,
                                         NULL, NULL, "all", NULL, 1)
    expect_identical(paths, "org/repo")
    expect_match(requests[2], if (host == "GitHub") "since=42$" else "page=2$")
  }
})

test_that("empty selections have a stable schema and arguments are validated", {
  gs <- create_test_gitstats(hosts = 1)
  withr::local_options(httr2_mock = function(req) latest_response(list()))
  expect_identical(get_latest_commit(gs, max_tries = 1, progress = FALSE), latest_commit_prototype())
  for (value in list(0, -1, 1.5, NA, Inf, "3", numeric())) {
    expect_error(get_latest_commit(gs, max_tries = value), "positive whole number")
  }
  expect_error(get_latest_commit(gs, on_error = "ignore"), "arg")
  expect_error(get_latest_commit(create_gitstats()), "hosts")
})
