# =============================================================================
# Toronto business licences: trend, structural-break and shock analysis
# Annual counts of licences by year of "Issued" date.
#
# Run from the project folder:
#   Rscript structural_break_analysis/analysis.R
# Writes structural_break_analysis/results.json (read by the report page)
# and structural_break_analysis/analysis_log.txt
# =============================================================================
suppressPackageStartupMessages({
  library(readr); library(MASS); library(strucchange); library(segmented)
  library(changepoint); library(tseries); library(urca); library(lmtest)
  library(sandwich); library(tsoutliers); library(forecast); library(jsonlite)
})
set.seed(20261116)
out_dir <- "structural_break_analysis"
dir.create(out_dir, showWarnings = FALSE)
sink(file.path(out_dir, "analysis_log.txt"), split = TRUE)
R <- list()                                  # everything that goes to JSON

# -----------------------------------------------------------------------------
# 1. Data
# -----------------------------------------------------------------------------
raw <- read_csv("Business licences data.csv", col_types = cols(.default = "c"),
                progress = FALSE)
issued   <- as.Date(raw$Issued)
snapshot <- max(as.Date(raw$`Last Record Update`), na.rm = TRUE)   # extract date
n_future <- sum(issued > snapshot, na.rm = TRUE)
issued_ok <- issued[!is.na(issued) & issued <= snapshot]
yr <- as.integer(format(issued_ok, "%Y"))
years <- 1946:as.integer(format(snapshot, "%Y"))
cnt <- as.integer(table(factor(yr, levels = years)))
jan1 <- as.integer(table(factor(yr[format(issued_ok, "%m-%d") == "01-01"], levels = years)))
expo <- rep(1, length(years))
expo[length(years)] <- as.numeric(snapshot - as.Date(paste0(max(years), "-01-01")) + 1) / 365

R$data <- list(rows = nrow(raw), missing_issued = sum(is.na(issued)),
               future_dated_dropped = n_future, snapshot = as.character(snapshot),
               years = years, count = cnt, jan1 = jan1, exposure = round(expo, 4))
cat("Snapshot:", as.character(snapshot), " partial-year exposure:", round(tail(expo, 1), 3), "\n")

# Estimation sample = complete calendar years 1946-2025 (n = 80).
full <- years < max(years)
df <- data.frame(year = years[full], y = cnt[full])
df$t  <- df$year - min(df$year) + 1
df$ly <- log(df$y + 1)                       # log(1+y): early years contain zeros
n <- nrow(df)
pulse <- function(yr) as.numeric(df$year == yr)
step  <- function(yr) as.numeric(df$year >= yr)
hinge <- function(yr) pmax(df$year - yr + 1, 0)   # 1 in yr, 2 next year, ...

# -----------------------------------------------------------------------------
# 2. Count distribution: Poisson vs negative binomial
# -----------------------------------------------------------------------------
pois0 <- glm(y ~ poly(t, 3), family = poisson, data = df)
nb0   <- glm.nb(y ~ poly(t, 3), data = df)
disp  <- sum(residuals(pois0, "pearson")^2) / df.residual(pois0)
lr_nb <- 2 * (as.numeric(logLik(nb0)) - as.numeric(logLik(pois0)))
R$dispersion <- list(pearson_dispersion = disp, lr_nb_vs_poisson = lr_nb,
                     p = 0.5 * pchisq(lr_nb, 1, lower.tail = FALSE),  # boundary chi-bar
                     theta = nb0$theta)
cat("\nPearson dispersion (Poisson):", round(disp, 1), " LR NB vs Poisson:", round(lr_nb, 1), "\n")

# -----------------------------------------------------------------------------
# 3. Unit-root / stationarity tests on log(1+y)
# -----------------------------------------------------------------------------
adf  <- ur.df(df$ly, type = "trend", selectlags = "AIC", lags = 4)
kpss <- ur.kpss(df$ly, type = "tau", lags = "short")
pp   <- ur.pp(df$ly, type = "Z-tau", model = "trend", lags = "short")
za   <- ur.za(df$ly, model = "both", lag = 2)
R$unit_root <- list(
  adf  = list(stat = unname(adf@teststat[1]), cv5 = unname(adf@cval[1, "5pct"]),
              cv1 = unname(adf@cval[1, "1pct"]), cv10 = unname(adf@cval[1, "10pct"])),
  kpss = list(stat = unname(kpss@teststat), cv5 = unname(kpss@cval[1, "5pct"]),
              cv1 = unname(kpss@cval[1, "1pct"]), cv10 = unname(kpss@cval[1, "10pct"])),
  pp   = list(stat = unname(pp@teststat), cv5 = unname(pp@cval[1, "5pct"]),
              cv1 = unname(pp@cval[1, "1pct"]), cv10 = unname(pp@cval[1, "10pct"])),
  za   = list(stat = unname(za@teststat), cv5 = unname(za@cval[2]), cv1 = unname(za@cval[1]),
              cv10 = unname(za@cval[3]), break_year = df$year[za@bpoint]))
print(R$unit_root)

# -----------------------------------------------------------------------------
# 4. Joinpoint (continuous piecewise-linear) trend: the "5 slopes"
#    log(1+y) = a + b*t + sum_k d_k (t - psi_k)+  + pulses for known artefacts
# -----------------------------------------------------------------------------
df$p1957 <- pulse(1957); df$p2020 <- pulse(2020); df$p2021 <- pulse(2021)
base_lm <- lm(ly ~ t + p1957 + p2020 + p2021, data = df)

# 4a. How many breakpoints? BIC over K = 0..6 (and score-test sequence)
bic_tab <- data.frame(K = 0:6, BIC = NA_real_, psi = NA_character_)
fits <- list()
for (K in 0:6) {
  f <- if (K == 0) base_lm else tryCatch(
    segmented(base_lm, seg.Z = ~t, npsi = K,
              control = seg.control(n.boot = 50, it.max = 50, display = FALSE)),
    error = function(e) NULL)
  if (!is.null(f) && (K == 0 || !is.null(f$psi))) {
    k_used <- if (K == 0) 0 else nrow(f$psi)
    # BIC with breakpoints counted as parameters
    bic_tab$BIC[K + 1] <- -2 * as.numeric(logLik(f)) + (length(coef(f)) + k_used + 1) * log(n)
    if (K > 0) bic_tab$psi[K + 1] <- paste(round(f$psi[, 2] + min(df$year) - 1, 1), collapse = ", ")
    fits[[K + 1]] <- f
  }
}
print(bic_tab)
K_bic <- bic_tab$K[which.min(bic_tab$BIC)]
# cross-check with segmented's own BIC-based selection (score-test route only allows K <= 2)
sel_score <- tryCatch(selgmented(base_lm, seg.Z = ~t, Kmax = 6, type = "bic",
                                 msg = FALSE, return.fit = FALSE),
                      error = function(e) NULL)
K_score <- if (is.null(sel_score)) NA else sel_score$npsi
davies <- davies.test(base_lm, ~t, k = 20)
cat("K by BIC:", K_bic, " K by sequential score test:", K_score,
    " Davies p:", format.pval(davies$p.value), "\n")

# 4b. The 4-breakpoint (5-slope) model the user sees
seg4 <- fits[[5]]
psi4 <- seg4$psi[, 2]; psi4_se <- seg4$psi[, 3]
psi_year <- psi4 + min(df$year) - 1
sl <- slope(seg4)$t
ci_psi <- confint(seg4)
print(summary(seg4)); print(sl)

# Slope-change (hinge) Wald tests with OLS and HAC (Newey-West) SEs,
# breakpoints held at their estimates.
H <- sapply(psi4, function(p) pmax(df$t - p, 0)); colnames(H) <- paste0("U", 1:4)
fix_lm <- lm(ly ~ t + H + p1957 + p2020 + p2021, data = df)
ols_ct <- coeftest(fix_lm)
hac_ct <- coeftest(fix_lm, vcov = NeweyWest(fix_lm, prewhite = FALSE, adjust = TRUE))
# LR / F test of dropping each breakpoint: K=4 vs best K=3 after re-estimating psi
drop_tests <- lapply(1:4, function(k) {
  start <- psi4[-k]
  f3 <- tryCatch(segmented(base_lm, seg.Z = ~t, psi = list(t = start),
                           control = seg.control(it.max = 50, display = FALSE)),
                 error = function(e) NULL)
  if (is.null(f3)) return(c(F = NA, p = NA))
  rss3 <- sum(resid(f3)^2); rss4 <- sum(resid(seg4)^2)
  df4 <- n - length(coef(seg4)) - 4
  Fst <- ((rss3 - rss4) / 2) / (rss4 / df4)            # 2 params: slope change + psi
  c(F = Fst, p = pf(Fst, 2, df4, lower.tail = FALSE))
})

# Same 5-slope model as a negative-binomial GLM (count scale), hinges at psi4
nb_seg <- glm.nb(y ~ t + H + p1957 + p2020 + p2021, data = df)
nb_lr <- sapply(1:4, function(k) {
  Hk <- H[, -k, drop = FALSE]
  m0 <- glm.nb(y ~ t + Hk + p1957 + p2020 + p2021, data = df)
  2 * (as.numeric(logLik(nb_seg)) - as.numeric(logLik(m0)))
})
nb_ct <- coeftest(nb_seg)

# segment slopes on NB scale (cumulative sums) with delta-method SEs
Lmat <- rbind(c(0,1,0,0,0,0,0,0,0), c(0,1,1,0,0,0,0,0,0), c(0,1,1,1,0,0,0,0,0),
              c(0,1,1,1,1,0,0,0,0), c(0,1,1,1,1,1,0,0,0))
nb_sl  <- drop(Lmat %*% coef(nb_seg)); nb_sse <- sqrt(diag(Lmat %*% vcov(nb_seg) %*% t(Lmat)))

seg_names <- c(sprintf("%d-%d", min(df$year), floor(psi_year[1])),
               sprintf("%d-%d", ceiling(psi_year[1:3]), floor(psi_year[2:4])),
               sprintf("%d-%d", ceiling(psi_year[4]), max(df$year)))
R$joinpoint <- list(
  bic_table = bic_tab, K_bic = K_bic, K_score = K_score,
  davies_p = davies$p.value, davies_best = davies$statistic + min(df$year) - 1,
  psi_t = psi4, psi_year = psi_year, psi_se = psi4_se,
  psi_ci_lo = ci_psi[, 2] + min(df$year) - 1, psi_ci_hi = ci_psi[, 3] + min(df$year) - 1,
  segments = seg_names,
  slope = sl[, 1], slope_lo = sl[, 4], slope_hi = sl[, 5],
  slope_pct = 100 * (exp(sl[, 1]) - 1),
  change_est = ols_ct[paste0("HU", 1:4), 1],
  change_p_ols = ols_ct[paste0("HU", 1:4), 4],
  change_p_hac = hac_ct[paste0("HU", 1:4), 4],
  drop_F = sapply(drop_tests, `[`, "F"), drop_p = sapply(drop_tests, `[`, "p"),
  r2 = summary(fix_lm)$r.squared,
  nb_slope = nb_sl, nb_slope_se = nb_sse, nb_slope_pct = 100 * (exp(nb_sl) - 1),
  nb_change_p_wald = nb_ct[paste0("HU", 1:4), 4],
  nb_change_lr = nb_lr, nb_change_p_lr = pchisq(nb_lr, 1, lower.tail = FALSE),
  nb_theta = nb_seg$theta,
  fitted_log = fitted(fix_lm),
  trend_only_log = drop(cbind(1, df$t, H) %*% coef(fix_lm)[1:6]))

# -----------------------------------------------------------------------------
# 5. Bai-Perron multiple structural change (broken intercept AND slope)
# -----------------------------------------------------------------------------
bp <- breakpoints(ly ~ t, data = df, h = 8)          # min segment = 8 years
bp_sum <- summary(bp)
bic_bp <- bp_sum$RSS["BIC", ]
m_bic <- as.integer(names(which.min(bic_bp)))
lwz <- sapply(0:(ncol(bp_sum$RSS) - 1), function(m) {
  rss <- bp_sum$RSS["RSS", m + 1]; k <- 2 * (m + 1) + m
  log(rss / n) + k * 0.299 * (log(n))^2.1 / n        # Liu-Wu-Zidek criterion
})
m_lwz <- which.min(lwz) - 1
bpm <- breakpoints(bp, breaks = m_bic)
bp_ci <- tryCatch(confint(bpm)$confint, error = function(e) NULL)
fs  <- Fstats(ly ~ t, data = df, from = 8)
supF <- sctest(fs, type = "supF"); aveF <- sctest(fs, type = "aveF"); expF <- sctest(fs, type = "expF")
# sequential sup-F(l+1 | l): test each existing segment for one extra break
seqF <- list()
for (l in 0:4) {
  b_l <- if (l == 0) integer(0) else breakpoints(bp, breaks = l)$breakpoints
  edges <- c(0, b_l, n); best <- 0
  for (s in seq_len(length(edges) - 1)) {
    idx <- (edges[s] + 1):edges[s + 1]
    if (length(idx) >= 2 * 8) {
      f <- Fstats(ly ~ t, data = df[idx, ], from = 8, to = length(idx) - 8)
      best <- max(best, max(f$Fstats))
    }
  }
  seqF[[l + 1]] <- c(l = l, supF = best)
}
seqF <- do.call(rbind, seqF)
# Bai-Perron (2003) 5% critical values for sup-F(l+1|l), q = 2, eps = 0.10
bp_cv5 <- c(13.98, 15.72, 16.83, 17.61, 18.14)
fit_bp <- fitted(lm(ly ~ 0 + breakfactor(bpm) / t, data = df))
R$baiperron <- list(
  bic = unname(bic_bp), lwz = lwz, rss = unname(bp_sum$RSS["RSS", ]),
  m_bic = m_bic, m_lwz = m_lwz,
  breaks_by_m = lapply(1:min(6, ncol(bp_sum$RSS) - 1),
                       function(m) df$year[breakpoints(bp, breaks = m)$breakpoints]),
  breaks = df$year[bpm$breakpoints],
  ci_lo = if (!is.null(bp_ci)) df$year[bp_ci[, 1]] else NULL,
  ci_hi = if (!is.null(bp_ci)) df$year[bp_ci[, 3]] else NULL,
  supF = unname(supF$statistic), supF_p = supF$p.value,
  aveF = unname(aveF$statistic), aveF_p = aveF$p.value,
  expF = unname(expF$statistic), expF_p = expF$p.value,
  seqF = unname(seqF[, "supF"]), seqF_cv5 = bp_cv5,
  F_path_year = df$year[round(as.numeric(time(fs$Fstats)) * n)], F_path = unname(fs$Fstats),
  F_crit = unname(boundary(fs, alpha = 0.05))[1],
  fitted = unname(fit_bp))
print(bp_sum); cat("supF p:", supF$p.value, "\n"); print(seqF)

# Sensitivity: Bai-Perron after replacing the 1957 artefact and the 2020-21 COVID
# years by linear interpolation (so one-year shocks cannot masquerade as breaks)
ly_adj <- df$ly
for (yy in c(1957)) { i <- which(df$year == yy); ly_adj[i] <- mean(df$ly[c(i - 1, i + 1)]) }
i19 <- which(df$year == 2019); i22 <- which(df$year == 2022)
ly_adj[(i19 + 1):(i22 - 1)] <- approx(c(i19, i22), df$ly[c(i19, i22)], xout = (i19 + 1):(i22 - 1))$y
bpa <- breakpoints(ly_adj ~ df$t, h = 8); bpa_s <- summary(bpa)
m_bic_a <- as.integer(names(which.min(bpa_s$RSS["BIC", ])))
R$baiperron$adj <- list(bic = unname(bpa_s$RSS["BIC", ]), m_bic = m_bic_a,
  breaks = df$year[breakpoints(bpa, breaks = m_bic_a)$breakpoints],
  breaks_by_m = lapply(1:6, function(m) df$year[breakpoints(bpa, breaks = m)$breakpoints]),
  fitted = unname(fitted(lm(ly_adj ~ 0 + breakfactor(breakpoints(bpa, breaks = m_bic_a)) / df$t))),
  ly_adj = ly_adj)
print(bpa_s)

# Fluctuation (CUSUM / MOSUM) tests for a single linear trend
cus <- efp(ly ~ t, data = df, type = "OLS-CUSUM")
rec <- efp(ly ~ t, data = df, type = "Rec-CUSUM")
mos <- efp(ly ~ t, data = df, type = "OLS-MOSUM", h = 0.15)
R$fluct <- list(
  ols_cusum = list(stat = unname(sctest(cus)$statistic), p = sctest(cus)$p.value,
                   path = as.numeric(cus$process)[-1], bound = unname(boundary(cus))[1]),
  rec_cusum = list(stat = unname(sctest(rec)$statistic), p = sctest(rec)$p.value),
  ols_mosum = list(stat = unname(sctest(mos)$statistic), p = sctest(mos)$p.value),
  path_year = df$year)

# Chow tests at candidate dates (single-break, known date)
chow <- sapply(c(1957, 1987, 2000, 2006, 2020), function(yy) {
  k <- which(df$year == yy) - 1
  s <- sctest(ly ~ t, data = df, type = "Chow", point = k)
  c(year = yy, F = unname(s$statistic), p = s$p.value)
})
R$chow <- as.data.frame(t(chow))

# -----------------------------------------------------------------------------
# 6. Growth-rate regimes (changepoint PELT on d log y): slope = mean growth
# -----------------------------------------------------------------------------
g <- diff(df$ly)
cp_m  <- cpt.mean(g, method = "PELT", penalty = "MBIC", minseglen = 4)
cp_mv <- cpt.meanvar(g, method = "PELT", penalty = "MBIC", minseglen = 4)
seg_means <- function(cp) {
  e <- c(0, cpts(cp), length(g))
  data.frame(from = df$year[e[-length(e)] + 2] - 1, to = df$year[e[-1] + 1],
             mean_growth = sapply(seq_len(length(e) - 1), function(i) mean(g[(e[i] + 1):e[i + 1]])),
             sd = sapply(seq_len(length(e) - 1), function(i) sd(g[(e[i] + 1):e[i + 1]])))
}
R$growth <- list(year = df$year[-1], g = g,
                 cpt_mean = df$year[cpts(cp_m) + 1], cpt_meanvar = df$year[cpts(cp_mv) + 1],
                 seg_mean = seg_means(cp_m), seg_meanvar = seg_means(cp_mv))
print(R$growth$seg_mean); print(R$growth$seg_meanvar)

# -----------------------------------------------------------------------------
# 7. Shock scan on the count scale (negative binomial), as in the Word note:
#    for every year, add a pulse / a step / a step+hinge to the 5-slope NB trend,
#    compute the LR statistic, take the max over years (Sup-LR) and calibrate
#    with a parametric bootstrap. Forward selection until nothing is left.
# -----------------------------------------------------------------------------
Hd <- as.data.frame(H)
nb_ll <- function(yv, X, theta) {            # NB log-lik with theta fixed (fast)
  f <- glm.fit(X, yv, family = negative.binomial(theta), control = list(maxit = 50))
  mu <- f$fitted.values
  sum(dnbinom(yv, size = theta, mu = mu, log = TRUE))
}
scan <- function(yv, X0, theta, type, cand) {
  l0 <- nb_ll(yv, X0, theta)
  sapply(cand, function(yy) {
    Z <- switch(type, pulse = pulse(yy), step = step(yy),
                pulse2 = as.numeric(df$year %in% c(yy, yy + 1)),
                both = cbind(step(yy), hinge(yy)))
    2 * (nb_ll(yv, cbind(X0, Z), theta) - l0)
  })
}
X_trend <- cbind(1, df$t, H)
B <- 299
forward <- function(type, cand, X_start = X_trend, max_iter = 6) {
  X0 <- X_start; chosen <- c(); tab <- list()
  for (it in 1:max_iter) {
    m0 <- glm.nb(df$y ~ X0 - 1); th <- m0$theta; mu0 <- fitted(m0)
    cand_it <- setdiff(cand, chosen)
    lr <- scan(df$y, X0, th, type, cand_it)
    best <- which.max(lr)
    boot_max <- replicate(B, {
      ys <- rnbinom(n, size = th, mu = mu0)
      max(scan(ys, X0, th, type, cand_it))
    })
    p_boot <- (1 + sum(boot_max >= lr[best])) / (B + 1)
    tab[[it]] <- data.frame(step = it, year = cand_it[best], LR = lr[best],
                            p_naive = pchisq(lr[best], ifelse(type == "both", 2, 1), lower.tail = FALSE),
                            p_bonf = min(1, length(cand_it) *
                                           pchisq(lr[best], ifelse(type == "both", 2, 1), lower.tail = FALSE)),
                            p_boot = p_boot, crit95 = unname(quantile(boot_max, 0.95)))
    if (it == 1) first_profile <- data.frame(year = cand_it, LR = lr)
    cat(type, "step", it, ":", cand_it[best], "LR =", round(lr[best], 2), "p_boot =", p_boot, "\n")
    if (p_boot > 0.05) break
    chosen <- c(chosen, cand_it[best])
    Z <- switch(type, pulse = pulse(cand_it[best]), step = step(cand_it[best]),
                pulse2 = as.numeric(df$year %in% c(cand_it[best], cand_it[best] + 1)),
                both = cbind(step(cand_it[best]), hinge(cand_it[best])))
    X0 <- cbind(X0, Z)
  }
  list(table = do.call(rbind, tab), selected = chosen, profile = first_profile)
}
cand_all  <- df$year[-1]
cand_trim <- df$year[df$year >= 1950 & df$year <= 2022]   # >= 3 obs on each side
sh_pulse <- forward("pulse", cand_all)
# level shifts are searched AFTER the significant one-year pulses are in the model,
# otherwise a pulse is re-discovered as "step up, then step down"
X_pul <- if (length(sh_pulse$selected)) cbind(X_trend, sapply(sh_pulse$selected, pulse)) else X_trend
sh_step  <- forward("step", setdiff(cand_trim, sh_pulse$selected), X_start = X_pul)
# two-consecutive-year shocks (one common coefficient), e.g. COVID 2020-21
sh_pulse2 <- forward("pulse2", setdiff(df$year[-c(1, n)], c(sh_pulse$selected, sh_pulse$selected - 1)),
                     X_start = X_pul)
R$shock_scan <- list(B = B, pulse = sh_pulse, step = sh_step, pulse2 = sh_pulse2)

# -----------------------------------------------------------------------------
# 8. Automatic outlier/intervention detection (Chen-Liu, tsoutliers)
#    AO = one-year pulse, LS = permanent level shift, TC = decaying shock
# -----------------------------------------------------------------------------
ly_ts <- ts(df$ly, start = min(df$year))
tso_fit <- tryCatch(tso(ly_ts, types = c("AO", "LS", "TC"), cval = 3.5,
                        tsmethod = "auto.arima", args.tsmethod = list(ic = "bic")),
                    error = function(e) NULL)
if (!is.null(tso_fit)) {
  o <- tso_fit$outliers
  R$tso <- list(arima = paste(capture.output(print(tso_fit$fit$arma)), collapse = " "),
                model = forecast:::arima.string(tso_fit$fit),
                outliers = data.frame(type = as.character(o$type), year = o$time,
                                      coef = o$coefhat, tstat = o$tstat),
                adjusted = as.numeric(tso_fit$yadj))
  print(tso_fit)
}
tso_hi <- tryCatch(tso(ly_ts, types = c("AO", "LS", "TC"), cval = 3.0,
                       tsmethod = "auto.arima", args.tsmethod = list(ic = "bic")),
                   error = function(e) NULL)
if (!is.null(tso_hi)) R$tso$outliers_cval3 <- data.frame(
  type = as.character(tso_hi$outliers$type), year = tso_hi$outliers$time,
  coef = tso_hi$outliers$coefhat, tstat = tso_hi$outliers$tstat)

# -----------------------------------------------------------------------------
# 9. Specific hypotheses from the Word note (NB GLM, 5-slope trend as baseline)
# -----------------------------------------------------------------------------
fitnb <- function(extra, base = X_pul) {
  X <- if (is.null(extra)) base else cbind(base, extra)
  glm.nb(df$y ~ X - 1)
}
aicnb <- function(m) AIC(m)
lrt <- function(m1, m0, k) { s <- 2 * (as.numeric(logLik(m1)) - as.numeric(logLik(m0)))
  c(LR = s, df = k, p = pchisq(s, k, lower.tail = FALSE)) }
# 1957
X_no57 <- cbind(X_trend, if (length(setdiff(sh_pulse$selected, 1957))) sapply(setdiff(sh_pulse$selected, 1957), pulse))
m_n57   <- fitnb(NULL, X_no57)
m_p57   <- fitnb(pulse(1957), X_no57); m_s57 <- fitnb(step(1957), X_no57)
m_ps57  <- fitnb(cbind(pulse(1957), step(1957)), X_no57)
m_none  <- fitnb(NULL)
h1957 <- list(
  aic = c(none = AIC(m_n57), pulse = AIC(m_p57), step = AIC(m_s57), both = AIC(m_ps57)),
  pulse_vs_none = lrt(m_p57, m_n57, 1), step_vs_none = lrt(m_s57, m_n57, 1),
  step_given_pulse = lrt(m_ps57, m_p57, 1), pulse_given_step = lrt(m_ps57, m_s57, 1),
  pulse_coef = unname(tail(coef(m_p57), 1)))
# COVID: baseline = 5-slope trend + significant pulses (1957, 1948), no 2020/21 terms
cv <- list(
  none      = m_none,
  temp      = fitnb(cbind(pulse(2020), pulse(2021))),
  level     = fitnb(step(2020)),
  level_tr  = fitnb(cbind(step(2020), hinge(2020))),
  temp_lvl  = fitnb(cbind(pulse(2020), pulse(2021), step(2022))),
  temp_lvltr= fitnb(cbind(pulse(2020), pulse(2021), step(2022), hinge(2022))))
covid <- list(
  aic = sapply(cv, AIC), bic = sapply(cv, BIC),
  temp_vs_none = lrt(cv$temp, cv$none, 2),
  level_vs_none = lrt(cv$level, cv$none, 1),
  leveltr_vs_none = lrt(cv$level_tr, cv$none, 2),
  persist_level_after_2022 = lrt(cv$temp_lvl, cv$temp, 1),
  persist_leveltr_after_2022 = lrt(cv$temp_lvltr, cv$temp, 2),
  temp_coef = unname(tail(coef(cv$temp), 2)),
  temp_pct = 100 * (exp(unname(tail(coef(cv$temp), 2))) - 1),
  temp_se = unname(tail(sqrt(diag(vcov(cv$temp))), 2)),
  step22_coef = unname(tail(coef(cv$temp_lvl), 1)),
  step22_se = unname(tail(sqrt(diag(vcov(cv$temp_lvl))), 1)))
# Out-of-sample check: 2026 partial year vs projection of the "temporary" model
Xn <- c(1, max(df$t) + 1, pmax(max(df$t) + 1 - psi4, 0), rep(0, ncol(X_pul) - 6), 0, 0)
mu26 <- exp(sum(coef(cv$temp) * Xn))
covid$y2026_observed <- cnt[length(cnt)]
covid$y2026_annualised <- cnt[length(cnt)] / tail(expo, 1)
covid$y2026_predicted <- mu26
R$h1957 <- h1957; R$covid <- covid
print(h1957); print(covid[c("aic", "temp_vs_none", "level_vs_none", "persist_level_after_2022", "persist_leveltr_after_2022", "temp_pct", "y2026_annualised", "y2026_predicted")])

# -----------------------------------------------------------------------------
# 10. Final model and residual diagnostics
# -----------------------------------------------------------------------------
sel_pulses <- sh_pulse$selected
X_fin <- cbind(X_pul, if (length(sh_pulse2$selected))
  sapply(sh_pulse2$selected, function(yy) as.numeric(df$year %in% c(yy, yy + 1))))
m_fin <- glm.nb(df$y ~ X_fin - 1)
pr <- residuals(m_fin, "pearson")
r_lm <- resid(fix_lm)
R$diagnostics <- list(
  final_pulses = sel_pulses, final_pulse2 = sh_pulse2$selected, final_theta = m_fin$theta, final_aic = AIC(m_fin),
  nb_pearson_disp = sum(pr^2) / df.residual(m_fin),
  ljung_box_nb = Box.test(pr, lag = 5, type = "Ljung-Box")$p.value,
  ljung_box_lm = Box.test(r_lm, lag = 5, type = "Ljung-Box")$p.value,
  bg_lm = unname(bgtest(fix_lm, order = 2)$p.value),
  dw_lm = unname(dwtest(fix_lm)$statistic), dw_lm_p = dwtest(fix_lm)$p.value,
  shapiro_lm = shapiro.test(r_lm)$p.value,
  jb_lm = jarque.bera.test(r_lm)$p.value,
  bp_lm = unname(bptest(fix_lm)$p.value),
  reset_lm = unname(resettest(fix_lm, power = 2:3)$p.value),
  acf_nb = as.numeric(acf(pr, plot = FALSE, lag.max = 10)$acf)[-1],
  fitted_count = fitted(m_fin), pearson = pr)
print(R$diagnostics[1:12])

R$df <- df[, c("year", "y", "t", "ly")]
writeLines(toJSON(R, auto_unbox = TRUE, digits = 6, na = "null", pretty = FALSE),
           file.path(out_dir, "results.json"))
cat("\nWrote", file.path(out_dir, "results.json"), "\n")
sink()
