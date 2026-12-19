# =============================================================================
# Toronto business licences: trend, structural-break and shock analysis
# BY CATEGORY GROUP (7 groups). Same methods as analysis.R, applied to each group:
#   * joinpoint (segmented) trend on log(1+y), number of breaks chosen by BIC,
#     slope changes tested with OLS, HAC and negative-binomial LR tests;
#   * forward Sup-LR shock scan (one-year pulse, two-year pulse, permanent step)
#     in an NB GLM with parametric-bootstrap p-values;
#   * known-date COVID tests (temporary dip vs level / trend change).
#
# Run from the project folder:
#   Rscript structural_break_analysis/category_analysis.R
# Writes structural_break_analysis/category_results.json
# =============================================================================
suppressPackageStartupMessages({
  library(readr); library(MASS); library(segmented); library(lmtest)
  library(sandwich); library(jsonlite)
})
set.seed(20261118)
out_dir <- "structural_break_analysis"
sink(file.path(out_dir, "category_log.txt"), split = TRUE)
B <- 199                                       # bootstrap replicates per search step
MINSEG <- 6                                    # minimum years per trend segment

# -----------------------------------------------------------------------------
# 1. Category groups (extends the 6 groups of business_directory/build_directory.py;
#    "Permits & signs" is split out of the catch-all, first match wins)
# -----------------------------------------------------------------------------
GROUPS <- list(
  "Food & drink"         = "\\bEATING|FOOD|CAFE|REFRESHMENT|ICE CREAM",
  "Personal care"        = "PERSONAL SERVICES|HOLISTIC|BODY RUB|BATH HOUSE",
  "Trades & contractors" = "RENOVATOR|PLUMB|HEATING|DRAIN|PAVING|INSULATION|CHIMNEY|BUILDING CLEANER",
  "Vehicles & transport" = "GARAGE|PARKING|DRIVE-SELF|DRIVING|TAXICAB|LIMOUSINE|TRANSPORTATION|TOW|PEDICAB|BOATS FOR HIRE|AUTO SERVICE|MOTOR VEHICLE RACING",
  "Entertainment"        = "AMUSEMENT|ENTERTAINMENT|ASSEMBLY|BILLIARD|BOWLING|THEATRE|CARNIVAL|CIRCUS|SWIMMING POOL",
  "Permits & signs"      = "NOISE EXEMPTION|SIGN|MARKETING DISPLAY|ADVERTISING|BILL DISTRIBUTOR|CLOTHING DROP BOX",
  "Shops & services"     = ".")
group_of <- function(cat) {
  out <- rep("Shops & services", length(cat)); done <- rep(FALSE, length(cat))
  for (g in names(GROUPS)) {
    hit <- !done & grepl(GROUPS[[g]], cat)
    out[hit] <- g; done <- done | hit
  }
  out
}

raw <- read_csv("Business licences data.csv", col_types = cols(.default = "c"), progress = FALSE)
issued   <- as.Date(raw$Issued)
snapshot <- max(as.Date(raw$`Last Record Update`), na.rm = TRUE)
ok  <- !is.na(issued) & issued <= snapshot & !is.na(raw$Category)
grp <- group_of(raw$Category[ok]); yr <- as.integer(format(issued[ok], "%Y"))
years <- 1946:as.integer(format(snapshot, "%Y"))
expo_last <- as.numeric(snapshot - as.Date(paste0(max(years), "-01-01")) + 1) / 365

map <- unique(data.frame(category = raw$Category[ok], group = grp))
map$n <- as.integer(table(raw$Category[ok])[map$category])
map <- map[order(map$group, -map$n), ]
cat("Category -> group mapping\n"); print(aggregate(n ~ group, map, sum))

# -----------------------------------------------------------------------------
# 2. Helpers
# -----------------------------------------------------------------------------
lrt <- function(m1, m0, k) { s <- 2 * (as.numeric(logLik(m1)) - as.numeric(logLik(m0)))
  c(LR = s, df = k, p = pchisq(s, k, lower.tail = FALSE)) }
safe <- function(expr) tryCatch(expr, error = function(e) NULL)

analyse_group <- function(g) {
  cat("\n=============================", g, "=============================\n")
  cnt <- as.integer(table(factor(yr[grp == g], levels = years)))
  full <- years < max(years)
  # Sample starts at the first non-zero year from which the group averages >= 3
  # licences a year over that year and the next two (avoids runs of structural zeros).
  yc <- cnt[full]
  fwd <- sapply(seq_along(yc), function(i) mean(yc[i:min(i + 2, length(yc))]))
  first <- years[which(yc > 0 & fwd >= 3)[1]]
  df <- data.frame(year = years[full], y = cnt[full]); df <- df[df$year >= first, ]
  df$t <- df$year - min(df$year) + 1; df$ly <- log(df$y + 1); n <- nrow(df)
  pulse <- function(yy) as.numeric(df$year == yy)
  step  <- function(yy) as.numeric(df$year >= yy)
  hinge <- function(yy) pmax(df$year - yy + 1, 0)
  P <- cbind(p2020 = pulse(2020), p2021 = pulse(2021))
  if (1957 %in% df$year) P <- cbind(P, p1957 = pulse(1957))
  df <- cbind(df, P)

  # --- dispersion ---------------------------------------------------------
  pois0 <- glm(y ~ poly(t, 3), family = poisson, data = df)
  disp  <- sum(residuals(pois0, "pearson")^2) / df.residual(pois0)

  # --- joinpoint trend: K by BIC -----------------------------------------
  fml  <- as.formula(paste("ly ~ t +", paste(colnames(P), collapse = " + ")))
  base <- lm(fml, data = df)
  Kmax <- min(4, floor(n / MINSEG) - 1)
  bic  <- rep(NA_real_, Kmax + 1); fits <- list(base)
  bic[1] <- -2 * as.numeric(logLik(base)) + (length(coef(base)) + 1) * log(n)
  for (K in seq_len(Kmax)) {
    f <- safe(segmented(base, seg.Z = ~t, npsi = K,
                        control = seg.control(n.boot = 30, it.max = 50, display = FALSE)))
    # keep only fits whose segments are all at least MINSEG years long
    seg_ok <- !is.null(f) && !is.null(f$psi) && nrow(f$psi) == K &&
      all(diff(c(0.5, sort(f$psi[, 2]), n + 0.5)) >= MINSEG)
    if (seg_ok) {
      bic[K + 1] <- -2 * as.numeric(logLik(f)) + (length(coef(f)) + K + 1) * log(n)
      fits[[K + 1]] <- f
    }
  }
  K <- which.min(bic) - 1; fit <- fits[[K + 1]]
  davies <- safe(davies.test(base, ~t, k = 15)$p.value)

  if (K > 0) {
    psi <- sort(fit$psi[, 2]); psi_se <- fit$psi[order(fit$psi[, 2]), 3]
    ci  <- safe(confint(fit)); ci <- if (is.null(ci)) cbind(psi, NA, NA) else ci[order(ci[, 1]), , drop = FALSE]
    H <- sapply(psi, function(p) pmax(df$t - p, 0)); H <- matrix(H, nrow = n); colnames(H) <- paste0("U", 1:K)
    sl <- slope(fit)$t
  } else {
    psi <- psi_se <- numeric(0); ci <- matrix(numeric(0), 0, 3); H <- matrix(numeric(0), n, 0)
    b <- coef(base)["t"]; se <- sqrt(vcov(base)["t", "t"])
    sl <- cbind(b, se, NA, b - qt(.975, base$df.residual) * se, b + qt(.975, base$df.residual) * se)
  }
  # design as a data frame so K = 0, 1, 2, ... all work the same way
  dd <- data.frame(ly = df$ly, y = df$y, t = df$t, H, P, check.names = FALSE)
  hn <- colnames(H); pn <- colnames(P)
  rhs <- function(h) paste(c("t", h, pn), collapse = " + ")
  fix_lm <- lm(as.formula(paste("ly ~", rhs(hn))), data = dd)
  ols <- coeftest(fix_lm); hac <- coeftest(fix_lm, vcov = NeweyWest(fix_lm, prewhite = FALSE, adjust = TRUE))
  nb_seg <- safe(glm.nb(as.formula(paste("y ~", rhs(hn))), data = dd))
  nb_p <- if (K > 0 && !is.null(nb_seg)) sapply(1:K, function(k) {
    m0 <- safe(glm.nb(as.formula(paste("y ~", rhs(hn[-k]))), data = dd))
    if (is.null(m0)) NA else lrt(nb_seg, m0, 1)["p"] }) else numeric(0)
  yrs <- psi + min(df$year) - 1
  seg_names <- if (K > 0) c(sprintf("%d–%d", min(df$year), floor(yrs[1])),
                            if (K > 1) sprintf("%d–%d", ceiling(yrs[-K]), floor(yrs[-1])),
                            sprintf("%d–%d", ceiling(yrs[K]), max(df$year))) else
                 sprintf("%d–%d", min(df$year), max(df$year))
  trend_log <- drop(cbind(1, df$t, H) %*% coef(fix_lm)[1:(2 + K)])

  # --- shock scan (NB, Sup-LR, parametric bootstrap) ---------------------
  X_trend <- cbind(1, df$t, H)
  nb_ll <- function(yv, X, th) {
    f <- glm.fit(X, yv, family = negative.binomial(th), control = list(maxit = 50))
    sum(dnbinom(yv, size = th, mu = f$fitted.values, log = TRUE))
  }
  Zof <- function(type, yy) switch(type, pulse = pulse(yy), step = step(yy),
                                   pulse2 = as.numeric(df$year %in% c(yy, yy + 1)))
  scan <- function(yv, X0, th, type, cand) {
    l0 <- nb_ll(yv, X0, th)
    sapply(cand, function(yy) 2 * (nb_ll(yv, cbind(X0, Zof(type, yy)), th) - l0))
  }
  forward <- function(type, cand, X0, max_iter = 4) {
    chosen <- c(); tab <- list(); prof <- NULL
    for (it in 1:max_iter) {
      m0 <- safe(glm.nb(df$y ~ X0 - 1)); if (is.null(m0)) break
      th <- min(m0$theta, 1e4); mu0 <- fitted(m0)
      cand_it <- setdiff(cand, chosen); if (!length(cand_it)) break
      lr <- suppressWarnings(scan(df$y, X0, th, type, cand_it)); lr[!is.finite(lr)] <- 0
      best <- which.max(lr)
      bmax <- replicate(B, { ys <- rnbinom(n, size = th, mu = mu0)
        v <- suppressWarnings(scan(ys, X0, th, type, cand_it)); max(v[is.finite(v)], 0) })
      pb <- (1 + sum(bmax >= lr[best])) / (B + 1)
      Zb <- Zof(type, cand_it[best])
      m1 <- safe(glm.nb(df$y ~ cbind(X0, Zb) - 1))
      eff <- if (is.null(m1)) NA else 100 * (exp(tail(coef(m1), 1)) - 1)
      tab[[it]] <- data.frame(step = it, year = cand_it[best], LR = lr[best],
                              p_naive = pchisq(lr[best], 1, lower.tail = FALSE),
                              p_boot = pb, effect_pct = unname(eff))
      if (it == 1) prof <- data.frame(year = cand_it, LR = lr)
      cat(sprintf("  %-6s step %d: %d  LR = %6.2f  p_boot = %.3f  effect = %+.0f%%\n",
                  type, it, cand_it[best], lr[best], pb, eff))
      if (pb > 0.05) break
      chosen <- c(chosen, cand_it[best]); X0 <- cbind(X0, Zb)
    }
    list(table = do.call(rbind, tab), selected = chosen, profile = prof)
  }
  cand_all  <- df$year[-1]
  cand_trim <- df$year[df$year >= min(df$year) + 3 & df$year <= 2022]
  sh_pulse <- forward("pulse", cand_all, X_trend)
  X_pul <- if (length(sh_pulse$selected)) cbind(X_trend, sapply(sh_pulse$selected, pulse)) else X_trend
  sh_pulse2 <- forward("pulse2", setdiff(df$year[-c(1, n)], c(sh_pulse$selected, sh_pulse$selected - 1)), X_pul)
  X_sh <- if (length(sh_pulse2$selected)) cbind(X_pul, sapply(sh_pulse2$selected,
            function(yy) as.numeric(df$year %in% c(yy, yy + 1)))) else X_pul
  sh_step <- forward("step", setdiff(cand_trim, sh_pulse$selected), X_sh)

  # --- COVID known-date tests --------------------------------------------
  keep <- setdiff(sh_pulse$selected, 2020:2021)
  keep2 <- setdiff(sh_pulse2$selected, 2019:2021)
  Xc <- cbind(X_trend, if (length(keep)) sapply(keep, pulse),
              if (length(keep2)) sapply(keep2, function(yy) as.numeric(df$year %in% c(yy, yy + 1))))
  fitnb <- function(extra) safe(glm.nb(df$y ~ (if (is.null(extra)) Xc else cbind(Xc, extra)) - 1))
  cv <- list(none = fitnb(NULL), temp = fitnb(cbind(pulse(2020), pulse(2021))),
             level = fitnb(step(2020)), level_tr = fitnb(cbind(step(2020), hinge(2020))),
             temp_lvl = fitnb(cbind(pulse(2020), pulse(2021), step(2022))),
             temp_lvltr = fitnb(cbind(pulse(2020), pulse(2021), step(2022), hinge(2022))))
  ok_cv <- !sapply(cv, is.null)
  covid <- list(
    aic = sapply(cv, function(m) if (is.null(m)) NA else AIC(m)),
    bic = sapply(cv, function(m) if (is.null(m)) NA else BIC(m)),
    temp_vs_none   = if (all(ok_cv[c("temp", "none")])) lrt(cv$temp, cv$none, 2) else NA,
    level_vs_none  = if (all(ok_cv[c("level", "none")])) lrt(cv$level, cv$none, 1) else NA,
    leveltr_vs_none = if (all(ok_cv[c("level_tr", "none")])) lrt(cv$level_tr, cv$none, 2) else NA,
    persist_level  = if (all(ok_cv[c("temp_lvl", "temp")])) lrt(cv$temp_lvl, cv$temp, 1) else NA,
    persist_leveltr = if (all(ok_cv[c("temp_lvltr", "temp")])) lrt(cv$temp_lvltr, cv$temp, 2) else NA,
    temp_pct = if (ok_cv["temp"]) 100 * (exp(unname(tail(coef(cv$temp), 2))) - 1) else c(NA, NA),
    step22_pct = if (ok_cv["temp_lvl"]) 100 * (exp(unname(tail(coef(cv$temp_lvl), 1))) - 1) else NA)
  covid$best <- names(which.min(covid$aic))

  # --- residual autocorrelation of the final NB model ---------------------
  m_fin <- safe(glm.nb(df$y ~ X_sh - 1))
  lb <- if (is.null(m_fin)) NA else Box.test(residuals(m_fin, "pearson"), lag = 5, type = "Ljung-Box")$p.value

  print(data.frame(segment = seg_names, pct = round(100 * (exp(sl[, 1]) - 1), 1)))
  cat("  K =", K, " breaks:", round(yrs, 1), " COVID best:", covid$best, "\n")

  list(group = g, start = min(df$year), n = n, total = sum(cnt), y2026 = tail(cnt, 1),
       y2026_annualised = tail(cnt, 1) / expo_last,
       dispersion = disp, theta = if (is.null(nb_seg)) NA else nb_seg$theta,
       df = df[, c("year", "y", "ly")], trend_log = trend_log,
       bic = bic, K = K, davies_p = davies,
       psi_year = yrs, psi_se = psi_se, psi_lo = ci[, 2] + min(df$year) - 1, psi_hi = ci[, 3] + min(df$year) - 1,
       segments = seg_names, slope = sl[, 1], slope_lo = sl[, 4], slope_hi = sl[, 5],
       slope_pct = 100 * (exp(sl[, 1]) - 1),
       change_pp = if (K > 0) 100 * ols[hn, 1] else numeric(0),
       change_p_ols = if (K > 0) ols[hn, 4] else numeric(0),
       change_p_hac = if (K > 0) hac[hn, 4] else numeric(0),
       change_p_nb = unname(nb_p),
       shocks = list(pulse = sh_pulse, pulse2 = sh_pulse2, step = sh_step),
       covid = covid, ljung_box = lb)
}

res <- lapply(setNames(names(GROUPS), names(GROUPS)), analyse_group)
out <- list(snapshot = as.character(snapshot), B = B, minseg = MINSEG, groups = names(GROUPS),
            patterns = GROUPS, mapping = map, results = res)
writeLines(toJSON(out, auto_unbox = TRUE, digits = 6, na = "null"), file.path(out_dir, "category_results.json"))
cat("\nWrote", file.path(out_dir, "category_results.json"), "\n")
sink()
