#!/usr/bin/env bash
#
# unit.sh — Fast, image-free unit tests for autotone.sh's adaptive math
# =============================================================================
# The numeric core of AUTO — white balance, exposure, recovery, contrast and
# vibrance — decides every pixel of every photo. A regression here would change
# all output silently, and the physical suite (run-tests.sh) only confirms "it
# ran", not "the number is right". These tests assert EXACT outputs for known
# inputs in milliseconds, with no ImageMagick needed.
#
# They work by sourcing autotone.sh in LIBRARY MODE (AUTOTONE_LIB=1), which
# defines the tuning constants and the pure compute_* functions but skips the
# CLI/engine/run code. Golden values were captured from the original inline awk
# blocks before they were extracted, so a pass proves the extraction (and any
# later edit) preserved the math.
#
# Usage:  ./test/unit.sh
# =============================================================================

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

if [[ -t 1 ]]; then G=$'\033[32m'; R=$'\033[31m'; D=$'\033[2m'; B=$'\033[1m'; Z=$'\033[0m'
else G=""; R=""; D=""; B=""; Z=""; fi

# Load the math without running the script.
AUTOTONE_LIB=1
# shellcheck disable=SC1090
source "$ROOT/autotone.sh" || { printf "%s✗ could not source autotone.sh in library mode%s\n" "$R" "$Z"; exit 1; }

PASS=0; FAILN=0

# eq NAME EXPECTED ACTUAL
eq() {
  local name="$1" exp="$2" act="$3"
  if [[ "$act" == "$exp" ]]; then
    printf "  ${G}✓${Z} %-42s ${D}%s${Z}\n" "$name" "$act"
    PASS=$((PASS+1))
  else
    printf "  ${R}✗${Z} %-42s expected ${B}%s${Z}, got ${R}%s${Z}\n" "$name" "$exp" "$act"
    FAILN=$((FAILN+1))
  fi
}

printf "${B}autotone unit tests — adaptive math${Z}\n"
printf "  using tuning: lum=%s sat=%s sd=%s wb_str=%s exp=[%s,%s]\n" \
  "$TARGET_LUM" "$TARGET_SAT" "$TARGET_SD" "$WB_STRENGTH" "$EXP_MIN" "$EXP_MAX"

printf "\n${B}compute_wb_exposure (fr fg fb expmul shoulder)${Z}\n"
# Warm-cast, darker-than-target scene → cools R, warms B, pulls exposure down.
eq "warm cast .55/.50/.42"        "0.92354 0.99031 1.11198 0.81176 0.000" \
   "$(compute_wb_exposure 0.55 0.50 0.42 0.55 0.50 0.42 0)"
# Monochrome input → WB forced to identity (1/1/1); exposure still works off luma.
eq "monochrome dark .30"          "1.00000 1.00000 1.00000 2.32997 3.990" \
   "$(compute_wb_exposure 0.30 0.30 0.30 0.30 0.30 0.30 1)"
# Already-neutral, on-target grey → no WB move, exposure ~1, no shoulder.
eq "neutral on-target .45"        "1.00000 1.00000 1.00000 1.00000 0.000" \
   "$(compute_wb_exposure 0.45 0.45 0.45 0.45 0.45 0.45 0)"

printf "\n${B}compute_recovery (sh hl)${Z}\n"
eq "crushed shadows lo=.30 hi=.10" "35 14" "$(compute_recovery 0.30 0.10)"
eq "deadband lo=.01, capped hi=.50" "0 40" "$(compute_recovery 0.01 0.50)"
eq "clean image lo=0 hi=0"          "0 0"  "$(compute_recovery 0 0)"

printf "\n${B}compute_contrast_sat (satpct sig)${Z}\n"
eq "muted/flat sat=.30 sd=.15"     "115 4.40" "$(compute_contrast_sat 0.30 0.15)"
eq "vivid/contrasty sat=.60 sd=.40" "87 1.65" "$(compute_contrast_sat 0.60 0.40)"
eq "defaults sat=.45 sd=.22"        "100 3.00" "$(compute_contrast_sat 0.45 0.22)"

printf "\n${B}Summary:${Z} ${G}%d passed${Z}" "$PASS"
[[ "$FAILN" -gt 0 ]] && printf ", ${R}%d failed${Z}" "$FAILN"
printf "\n"
[[ "$FAILN" -gt 0 ]] && exit 1 || exit 0
