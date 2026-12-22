library(testthat)
# airball_api is a plumber app, not an installed package; tests source
# R/v1.R directly. Run from the repo root: testthat::test_dir("tests/testthat")
test_dir("tests/testthat", reporter = "summary")
