# R/05_analysis.R
# Data for the Analysis page (analysis.qmd). Runs locally on the downloaded
# incidents (data/fire_incidents.csv) and the BigQuery annual summary
# (results/annual.csv), so it does not need the BigQuery tables.
#
#   1. Trend tests: fire counts (negative binomial regression) and area burned
#      (log-linear regression with Newey-West standard errors), as a linear
#      trend over 1950 to 2025 and as a comparison of 2010 to 2025 with
#      1950 to 2009.
#   2. Excess area burned: each season since 2010 compared with the 1950 to 2009
#      baseline.
#   3. Sensitivity analysis: the count comparison repeated for fires of at least
#      1, 10, 100, and 1,000 ha, which are less affected by changes in how small
#      fires are detected and reported.
#   4. Fire season timing: trends in the 5th, 50th, and 95th percentiles of
#      ignition date.
#   5. Lightning vs person-caused fires: risk of a fire reaching 10,000 ha.
#
# Outputs (results/): analysis_trends.csv, analysis_excess.csv,
#   analysis_sensitivity.csv, analysis_season.csv, analysis_season_trend.csv,
#   analysis_cause_risk.csv

library(readr)
library(dplyr)
library(tidyr)
library(purrr)
library(MASS, include.only = "glm.nb")

annual    <- read_csv("results/annual.csv", show_col_types = FALSE)
incidents <- read_csv("data/fire_incidents.csv", show_col_types = FALSE,
                      col_types = cols(.default = col_character())) |>
  filter(FIRE_TYPE == "Fire") |>
  mutate(fire_year = as.integer(FIRE_YEAR),
         size_ha   = as.numeric(CURRENT_SIZE),
         ignition  = as.Date(IGNITION_DATE, format = "%Y-%m-%d"))

baseline_end <- 2009   # baseline: 1950 to 2009; comparison: 2010 to 2025

# Newey-West (HAC) standard errors for a simple regression, Bartlett kernel.
# Written out by hand so no extra packages are needed.
nw_fit <- function(x, y, lag = 3) {
  X <- cbind(1, x)
  fit <- lm.fit(X, y)
  e <- fit$residuals
  XtX_inv <- solve(crossprod(X))
  S <- crossprod(X * e)
  for (l in seq_len(lag)) {
    w <- 1 - l / (lag + 1)
    G <- crossprod(X[(l + 1):length(e), , drop = FALSE] * e[(l + 1):length(e)],
                   X[1:(length(e) - l), , drop = FALSE] * e[1:(length(e) - l)])
    S <- S + w * (G + t(G))
  }
  V <- XtX_inv %*% S %*% XtX_inv
  c(est = unname(fit$coefficients[2]), se = sqrt(V[2, 2]))
}

nb_fit <- function(counts, x) {
  m <- glm.nb(counts ~ x)
  s <- summary(m)$coefficients
  c(est = s["x", "Estimate"], se = s["x", "Std. Error"])
}

ratio_row <- function(measure, model, comparison, fit) {
  tibble(measure, model, comparison,
         ratio = exp(fit[["est"]]),
         lower = exp(fit[["est"]] - 1.96 * fit[["se"]]),
         upper = exp(fit[["est"]] + 1.96 * fit[["se"]]))
}

# ---- 1. Trend tests ------------------------------------------------------------
decades <- (annual$fire_year - 1950) / 10
recent  <- as.integer(annual$fire_year > baseline_end)

trends <- bind_rows(
  ratio_row("Number of fires", "Negative binomial", "Per decade, 1950 to 2025",
            nb_fit(annual$n_fires, decades)),
  ratio_row("Number of fires", "Negative binomial", "2010 to 2025 vs 1950 to 2009",
            nb_fit(annual$n_fires, recent)),
  ratio_row("Area burned", "Log-linear, Newey-West", "Per decade, 1950 to 2025",
            nw_fit(decades, log(annual$area_burned_ha))),
  ratio_row("Area burned", "Log-linear, Newey-West", "2010 to 2025 vs 1950 to 2009",
            nw_fit(recent, log(annual$area_burned_ha)))
)

# The split year was chosen after looking at the data, so check other splits
split_check <- map_dfr(c(2010, 2016, 2020), function(y) {
  r <- as.integer(annual$fire_year >= y)
  bind_rows(
    ratio_row("Number of fires", "Negative binomial", paste0(y, " to 2025 vs 1950 to ", y - 1),
              nb_fit(annual$n_fires, r)),
    ratio_row("Area burned", "Log-linear, Newey-West", paste0(y, " to 2025 vs 1950 to ", y - 1),
              nw_fit(r, log(annual$area_burned_ha)))
  ) |> mutate(split_year = y)
})

write_csv(bind_rows(trends |> mutate(split_year = NA_integer_), split_check),
          "results/analysis_trends.csv")

# ---- 2. Excess area burned -----------------------------------------------------
base <- annual |> filter(fire_year <= baseline_end)
excess <- annual |>
  filter(fire_year > baseline_end) |>
  transmute(
    fire_year, area_burned_ha,
    expected_ha    = mean(base$area_burned_ha),
    obs_exp        = area_burned_ha / expected_ha,
    excess_ha      = area_burned_ha - expected_ha,
    pct_of_baseline_below = map_dbl(area_burned_ha, ~ 100 * mean(base$area_burned_ha < .x)),
    above_baseline_max    = area_burned_ha > max(base$area_burned_ha)
  )
write_csv(excess, "results/analysis_excess.csv")

# ---- 3. Sensitivity analysis: fire size thresholds ------------------------------
thresholds <- c(0, 1, 10, 100, 1000)
sens <- map_dfr(thresholds, function(t) {
  counts <- incidents |>
    filter(!is.na(size_ha), size_ha >= t) |>
    count(fire_year) |>
    right_join(annual |> dplyr::select(fire_year), by = "fire_year") |>
    mutate(n = coalesce(n, 0L)) |>
    arrange(fire_year)
  r <- as.integer(counts$fire_year > baseline_end)
  bind_rows(
    ratio_row("Number of fires", "Negative binomial", "Per decade, 1950 to 2025",
              nb_fit(counts$n, (counts$fire_year - 1950) / 10)),
    ratio_row("Number of fires", "Negative binomial", "2010 to 2025 vs 1950 to 2009",
              nb_fit(counts$n, r))
  ) |> mutate(min_size_ha = t, n_fires = sum(counts$n),
              mean_before = mean(counts$n[r == 0]), mean_after = mean(counts$n[r == 1]))
})
write_csv(sens, "results/analysis_sensitivity.csv")

# ---- 4. Fire season timing -----------------------------------------------------
# Ignition dates that are missing or fall outside the fire year are excluded.
season <- incidents |>
  filter(!is.na(ignition), as.integer(format(ignition, "%Y")) == fire_year) |>
  mutate(doy = as.integer(format(ignition, "%j"))) |>
  group_by(fire_year) |>
  summarise(n = n(),
            p05 = quantile(doy, 0.05), p50 = quantile(doy, 0.50), p95 = quantile(doy, 0.95),
            .groups = "drop") |>
  mutate(span = p95 - p05)
write_csv(season, "results/analysis_season.csv")

season_trend <- map_dfr(c("p05", "p50", "p95", "span"), function(v) {
  f <- nw_fit((season$fire_year - 1950) / 10, season[[v]])
  tibble(measure = v, days_per_decade = f[["est"]],
         lower = f[["est"]] - 1.96 * f[["se"]], upper = f[["est"]] + 1.96 * f[["se"]])
})
write_csv(season_trend, "results/analysis_season_trend.csv")

# ---- 5. Risk of reaching 10,000 ha, by cause -------------------------------------
risk <- incidents |>
  filter(FIRE_CAUSE %in% c("Lightning", "Person"), !is.na(size_ha)) |>
  group_by(cause = FIRE_CAUSE) |>
  summarise(fires = n(), large = sum(size_ha >= 10000), .groups = "drop") |>
  mutate(risk_per_1000 = 1000 * large / fires)
l <- risk |> filter(cause == "Lightning"); p <- risk |> filter(cause == "Person")
rr    <- (l$large / l$fires) / (p$large / p$fires)
se_rr <- sqrt(1 / l$large - 1 / l$fires + 1 / p$large - 1 / p$fires)
risk <- risk |> mutate(risk_ratio = if_else(cause == "Lightning", rr, 1),
                       lower = if_else(cause == "Lightning", exp(log(rr) - 1.96 * se_rr), NA_real_),
                       upper = if_else(cause == "Lightning", exp(log(rr) + 1.96 * se_rr), NA_real_))
write_csv(risk, "results/analysis_cause_risk.csv")

# ---- Console summary -----------------------------------------------------------
cat("\n==== Trend tests ====\n");            print(trends, width = Inf)
cat("\n==== Excess area since 2010 ====\n");  print(excess, n = Inf, width = Inf)
cat("\n==== Size-threshold sensitivity ====\n"); print(sens, width = Inf)
cat("\n==== Season timing trends (days per decade) ====\n"); print(season_trend)
cat("\n==== Risk of reaching 10,000 ha ====\n"); print(risk, width = Inf)
