file_batch_engine <- function(host, respond) {
  requests <- list()
  mock_class <- R6::R6Class(
    inherit = if (host == "GitHub") EngineGraphQLGitHub else EngineGraphQLGitLab,
    public = list(gql_response = function(gql_query, vars, verbose) {
      requests[[length(requests) + 1L]] <<- list(query = gql_query, vars = vars)
      respond(vars)
    })
  )
  engine <- mock_class$new("https://example.test/graphql", NULL)
  list(engine = engine, requests = function() requests)
}

github_batch_fixture <- function(vars) {
  repository <- list(
    repo_id = "repo-id", repo_name = vars$repo,
    repo_url = "https://example.test/org/repo",
    defaultBranchRef = list(target = list(oid = "head-sha"))
  )
  for (alias in setdiff(names(vars), c("org", "repo"))) {
    path <- sub("^release/main:", "", vars[[alias]])
    repository[alias] <- list(if (path == "missing.md") NULL else list(
      text = paste("content", path), byteSize = 42L, oid = paste0("blob-", path)
    ))
  }
  list(data = list(repository = repository))
}

gitlab_batch_fixture <- function(paths) {
  list(data = list(project = list(
    name = "Display name", path = "repo", id = "gid://gitlab/Project/123",
    webUrl = "https://example.test/org/repo",
    repository = list(
      lastCommit = list(sha = "head-sha"),
      blobs = list(nodes = lapply(setdiff(paths, "missing.md"), function(path) {
        list(path = path, rawBlob = paste("content", path), size = 42L,
             oid = paste0("blob-", path))
      }))
    )
  )))
}

file_batch_fetch <- function(engine, host, paths, from_tree = FALSE, verbose = FALSE) {
  structure <- if (from_tree) list(org = list(repo = paths)) else NULL
  if (host == "GitHub") {
    engine$get_files_from_org(
      org = "org", owner_type = "organization",
      repos_data = list(paths = "repo", def_branches = "release/main"),
      file_paths = if (from_tree) NULL else paths,
      host_files_structure = structure, verbose = verbose
    )
  } else {
    engine$get_files_from_org_per_repo(
      org = "org", owner_type = "organization", repos_data = list(paths = "repo"),
      file_paths = if (from_tree) NULL else paths,
      host_files_structure = structure, verbose = verbose
    )
  }
}

test_that("GitHub batches blobs and preserves paths, content, and metadata", {
  paths <- c(sprintf("src/file%02d.R", 1:40), "missing.md", 'dir/a"b\\c.md')
  for (from_tree in c(FALSE, TRUE)) {
    mocked <- file_batch_engine("GitHub", github_batch_fixture)
    result <- file_batch_fetch(mocked$engine, "GitHub", paths, from_tree)
    requests <- mocked$requests()
    expect_length(requests, 3L)
    expect_equal(vapply(requests, function(x) length(x$vars) - 2L, integer(1)),
                 c(20L, 20L, 2L))
    expect_identical(unlist(lapply(requests, function(x) x$vars[-(1:2)]),
                            use.names = FALSE), paste0("release/main:", paths))
    for (request in requests) {
      expect_false(grepl("src/file", request$query, fixed = TRUE))
      for (alias in names(request$vars)[-(1:2)]) {
        expect_match(request$query, paste0("$", alias, ": String!"), fixed = TRUE)
        expect_match(request$query, paste0(alias, ": object(expression: $", alias, ")"),
                     fixed = TRUE)
      }
      expect_equal(stringr::str_count(request$query, "repo_id: id"), 1L)
    }
    table <- mocked$engine$prepare_files_table(result, "org")
    expected_paths <- setdiff(paths, "missing.md")
    expect_identical(table$file_path, expected_paths)
    expect_identical(table$file_content, paste("content", expected_paths))
    expect_identical(table$file_id, paste0("blob-", expected_paths))
    expect_true(all(table$file_size == 42L))
    expect_true(all(table$commit_sha == "head-sha"))
    expect_true(all(table$repo_name == "repo"))
    expect_true(all(table$repo_id == "repo-id"))
  }
})

test_that("GitHub makes five content requests for 100 files", {
  mocked <- file_batch_engine("GitHub", github_batch_fixture)
  result <- file_batch_fetch(mocked$engine, "GitHub", sprintf("file%d.R", 1:100))
  expect_length(mocked$requests(), 5L)
  expect_equal(nrow(mocked$engine$prepare_files_table(result, "org")), 100L)
})

test_that("empty file selections make no content requests", {
  for (host in c("GitHub", "GitLab")) {
    mocked <- file_batch_engine(host, function(vars) stop("Unexpected request"))
    file_batch_fetch(mocked$engine, host, character(), from_tree = TRUE)
    expect_length(mocked$requests(), 0L)
  }
})

test_that("GitLab retains successful multi-file responses without metadata refetches", {
  paths <- c("README.md", "R/main.R", "missing.md")
  for (from_tree in c(FALSE, TRUE)) {
    mocked <- file_batch_engine("GitLab", function(vars) gitlab_batch_fixture(vars$file_paths))
    result <- file_batch_fetch(mocked$engine, "GitLab", paths, from_tree)
    expect_length(mocked$requests(), 1L)
    expect_identical(result[[1]], gitlab_batch_fixture(paths))
    table <- mocked$engine$prepare_files_table(result, "org")
    expect_identical(table$file_path, paths[1:2])
    expect_identical(table$file_content, paste("content", paths[1:2]))
    expect_identical(table$repo_name, rep("repo", 2L))
  }
})

test_that("GitLab recursively splits only rejected batches and reuses all successes", {
  paths <- sprintf("file%d.R", 1:9)
  for (from_tree in c(FALSE, TRUE)) {
    mocked <- file_batch_engine("GitLab", function(vars) {
      if (length(vars$file_paths) > 2L) {
        return(set_graphql_error_class(list(errors = list(list(message = "Query has complexity 999")))))
      }
      gitlab_batch_fixture(vars$file_paths)
    })
    expect_message(
      result <- file_batch_fetch(mocked$engine, "GitLab", paths, from_tree, verbose = TRUE),
      "Splitting batch of 9 files after query complexity error"
    )
    batches <- lapply(mocked$requests(), function(x) x$vars$file_paths)
    expect_identical(lengths(batches), c(9L, 5L, 3L, 2L, 1L, 2L, 4L, 2L, 2L))
    expect_identical(unlist(batches[lengths(batches) <= 2L], use.names = FALSE), paths)
    expect_identical(result[[1]], gitlab_batch_fixture(paths))
    table <- mocked$engine$prepare_files_table(result, "org")
    expect_identical(table$file_path, paths)
    expect_true(all(table$commit_sha == "head-sha"))
  }
})

test_that("GitLab stops at single-file errors and retains successful siblings", {
  failure <- set_graphql_error_class(list(errors = list(list(message = "Query has complexity 999"))))
  mocked <- file_batch_engine("GitLab", function(vars) {
    if ("bad.R" %in% vars$file_paths) return(failure)
    gitlab_batch_fixture(vars$file_paths)
  })
  result <- file_batch_fetch(mocked$engine, "GitLab", c("bad.R", "good.R"))
  expect_length(mocked$requests(), 3L)
  expect_identical(result[[1]]$errors, failure$errors)
  expect_s3_class(result[[1]], "graphql_complexity_error")
  table <- mocked$engine$prepare_files_table(result, "org")
  expect_identical(table$file_path, "good.R")

  mocked <- file_batch_engine("GitLab", function(vars) failure)
  result <- file_batch_fetch(mocked$engine, "GitLab", "bad.R")
  expect_length(mocked$requests(), 1L)
  expect_identical(result[[1]], failure)

  mocked <- file_batch_engine("GitLab", function(vars) failure)
  result <- file_batch_fetch(mocked$engine, "GitLab", c("bad.R", "also-bad.R"))
  expect_length(mocked$requests(), 3L)
  expect_length(result[[1]]$errors, 2L)
  expect_s3_class(result[[1]], "graphql_complexity_error")
})

test_that("GitLab does not split other GraphQL errors or swallow transport failures", {
  failure <- set_graphql_error_class(list(errors = list(list(message = "Access denied"))))
  mocked <- file_batch_engine("GitLab", function(vars) failure)
  result <- file_batch_fetch(mocked$engine, "GitLab", c("a.R", "b.R"))
  expect_length(mocked$requests(), 1L)
  expect_identical(result[[1]], failure)
  mocked <- file_batch_engine("GitLab", function(vars) stop("HTTP failure"))
  expect_error(file_batch_fetch(mocked$engine, "GitLab", c("a.R", "b.R")), "HTTP failure")
  expect_length(mocked$requests(), 1L)
})
