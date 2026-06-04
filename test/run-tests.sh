#!/usr/bin/env bash
#
# run-tests.sh — Physical, eyeball-able test suite for autotone.sh
# =============================================================================
# Runs the REAL sample image (test/original.jpeg) through a curated set of
# transformations. Every case writes a DIFFERENTLY-NAMED file into
# test/results/ starting from the same original, so you can open the folder and
# visually compare what each mode / option actually does.
#
# Usage:
#   ./test/run-tests.sh            # run all cases
#   ./test/run-tests.sh bw         # run only cases whose name matches "bw"
#   ./test/run-tests.sh -k         # keep previous results (default: wipe first)
#   IMG=path/to/other.jpg ./test/run-tests.sh   # use a different source image
#
# Each line of output shows the produced file, its pixel size and file size, so
# you can confirm the transformation ran and roughly what it did. Open
# test/results/ in any image viewer to compare side by side.
# =============================================================================

set -uo pipefail

# --- locate ourselves, the script under test, and the sample image ----------
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
AT="$ROOT/autotone.sh"
SRC="${IMG:-$HERE/original.jpeg}"
OUT="$HERE/results"

# --- args -------------------------------------------------------------------
KEEP=0
FILTER=""
for a in "$@"; do
  case "$a" in
    -k|--keep) KEEP=1 ;;
    -h|--help)
      sed -n '2,30p' "$HERE/run-tests.sh"; exit 0 ;;
    *) FILTER="$a" ;;
  esac
done

# --- colours ---------------------------------------------------------------
if [[ -t 1 ]]; then B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; D=$'\033[2m'; Z=$'\033[0m'
else B=""; G=""; Y=""; R=""; D=""; Z=""; fi

# --- preflight --------------------------------------------------------------
[[ -f "$AT" ]]  || { printf "%s✗ autotone.sh not found at %s%s\n" "$R" "$AT" "$Z"; exit 1; }
[[ -f "$SRC" ]] || { printf "%s✗ sample image not found at %s%s\n" "$R" "$SRC" "$Z"; exit 1; }
command -v magick >/dev/null 2>&1 || command -v convert >/dev/null 2>&1 \
  || { printf "%s✗ ImageMagick not found%s\n" "$R" "$Z"; exit 1; }
MAGICK="$(command -v magick || command -v convert)"

if [[ "$KEEP" != "1" ]]; then rm -rf "$OUT"; fi
mkdir -p "$OUT"

# --- helpers ----------------------------------------------------------------
PASS=0; FAILN=0; SKIP=0

dims() { "$MAGICK" "$1" -format "%wx%h" info: 2>/dev/null; }
fsize() {
  local b; b=$(wc -c < "$1" 2>/dev/null | tr -d ' ')
  awk -v b="${b:-0}" 'BEGIN{ if(b>=1048576)printf "%.1fMB",b/1048576; else if(b>=1024)printf "%.0fKB",b/1024; else printf "%dB",b }'
}

# run NAME "description" <autotone args...>
# Produces test/results/NAME.<ext>. The output filename's stem is forced to NAME
# (via a per-case temp copy of the source) so every case yields its own file.
run() {
  local name="$1" desc="$2"; shift 2
  if [[ -n "$FILTER" && "$name" != *"$FILTER"* ]]; then SKIP=$((SKIP+1)); return; fi

  # autotone names outputs after the SOURCE stem, so give each case a uniquely
  # named source symlink/copy in a scratch dir → uniquely named result.
  local scratch="$OUT/.scratch_$name"
  rm -rf "$scratch"; mkdir -p "$scratch"
  local ext="${SRC##*.}"
  cp "$SRC" "$scratch/$name.$ext"

  # Run autotone quietly into the scratch dir's own 'edited' subfolder.
  if "$AT" "$@" -q -y -o "$scratch/edited" "$scratch/$name.$ext" >/dev/null 2>&1; then
    # Move the single produced file up to results/ and clean scratch.
    local produced; produced="$(find "$scratch/edited" -type f | head -1)"
    if [[ -n "$produced" && -s "$produced" ]]; then
      local outext="${produced##*.}"
      mv -f "$produced" "$OUT/$name.$outext"
      rm -rf "$scratch"
      printf "  ${G}✓${Z} %-22s ${D}%-44s${Z} %s  %s\n" \
        "$name" "$desc" "$(dims "$OUT/$name.$outext")" "$(fsize "$OUT/$name.$outext")"
      PASS=$((PASS+1)); return 0
    fi
  fi
  rm -rf "$scratch"
  printf "  ${R}✗${Z} %-22s ${D}%-44s${Z} ${R}FAILED${Z}\n" "$name" "$desc"
  FAILN=$((FAILN+1)); return 1
}

section() { printf "\n${B}%s${Z}\n" "$1"; }

# ---------------------------------------------------------------------------- #
#  THE CASES                                                                    #
# ---------------------------------------------------------------------------- #
printf "${B}autotone physical test suite${Z}\n"
printf "  source : %s  (%s, %s)\n" "$SRC" "$(dims "$SRC")" "$(fsize "$SRC")"
printf "  results: %s\n" "$OUT"
[[ -n "$FILTER" ]] && printf "  filter : only cases matching '%s'\n" "$FILTER"

section "Zero-config / AUTO"
run 00_original_copy   "untouched copy (baseline reference)"   -m none
run 01_auto            "zero-config AUTO (the 'for dummies' path)"  -m auto

section "Adaptive AUTO knobs"
run 02_auto_strong     "AUTO, stronger look (-s 1.6)"          -m auto -s 1.6
run 03_shadows         "lift shadows (--shadows 60)"           --shadows 60
run 04_highlights      "recover highlights (--highlights 60)"  --highlights 60
run 05_shadows_hi      "shadows+highlights combo"              --shadows 50 --highlights 50
run 06_no_recovery     "AUTO with recovery disabled"           -m auto --no-auto-recovery

section "Creative looks"
run 10_warm            "warm / golden"                         -m warm
run 11_cold            "cold / editorial"                      -m cold
run 12_film            "filmic faded blacks"                   -m film
run 13_vivid           "vivid colour & contrast"               -m vivid
run 14_soft            "soft low-contrast portrait"            -m soft
run 15_matte           "matte / flat shadows"                  -m matte
run 16_punch           "punchy high-clarity"                   -m punch
run 17_sepia           "classic sepia"                         -m sepia
run 18_vintage         "aged/antique + vignette"               -m vintage
run 19_bokeh           "fake shallow depth-of-field"           -m bokeh
run 20_dream           "ethereal Orton glow"                   -m dream
run 21_cinema          "teal-orange cinematic grade"           -m cinema
run 22_infrared        "false-colour infrared"                 -m infrared

section "Black & white"
run 30_bw_neutral      "B&W neutral mix"                       -m bw --bw-filter neutral
run 31_bw_portrait     "B&W portrait mix (bright skin)"        -m bw --bw-filter portrait
run 32_bw_landscape    "B&W landscape mix (deep sky)"          -m bw --bw-filter landscape
run 33_bw_red          "B&W red filter (dramatic sky)"         -m bw --bw-filter red
run 34_bw_infrared     "B&W faux-infrared mix"                 -m bw --bw-filter infrared
run 35_bw_accent_red   "B&W keeping red in colour"             -m bw-accent --accent red
run 36_bw_accent_blue  "B&W keeping blue in colour"            -m bw-accent --accent blue

section "Detail & noise"
run 40_denoise_auto    "auto-strength denoise"                 -m auto --denoise auto
run 41_denoise_high    "heavy denoise"                         -m auto --denoise high
run 42_denoise_off     "AUTO with denoise off"                 -m auto --denoise ''

section "Crop & geometry"
run 50_crop_45         "crop to 4:5 (Instagram portrait)"      --crop 4:5
run 51_crop_169        "crop to 16:9"                          --crop 16:9
run 52_crop_11         "crop to 1:1 square"                    --crop 1:1
run 53_crop_auto       "auto-trim uniform borders"             --crop auto

section "Resize, format & compression"
run 60_maxdim_1080     "downscale long edge to 1080px"         -m auto --max-dim 1080
run 61_webp            "AUTO exported as WebP"                 -m auto -f webp
run 62_png             "AUTO exported as PNG"                  -m auto -f png
run 63_target_300kb    "compress under 300KB"                  -m none --target-size 300KB
run 64_target_1mb_webp "compress under 1MB, WebP"              -m none --target-size 1MB -f webp
run 65_compress_smart  "visually-lossless squeeze"             -m none --compress
run 66_compress_strip  "squeeze + strip metadata + cap 2048"   -m none --compress --max-dim 2048 --strip

section "Lens & optical corrections"
run 45_defringe        "lateral chromatic-aberration cleanup"   -m auto --defringe
run 46_devignette      "lighten optical corner darkening"       -m auto --devignette
run 47_lens            "lensfun per-lens correction (if present)" -m auto --lens
run 48_optical_combo   "defringe + devignette together"         -m auto --defringe --devignette

section "Combined real-world recipes"
run 70_insta           "AUTO + 4:5 crop + 1080px (social post)" -m auto --crop 4:5 --max-dim 1080
run 71_web_deliver     "AUTO + WebP under 500KB (web gallery)"  -m auto --target-size 500KB -f webp
run 72_bw_drama        "B&W red filter + punch strength"        -m bw --bw-filter red -s 1.4
run 73_archival        "AUTO lossless TIFF (archival master)"   -m auto --lossless -f tiff

# --- preset round-trip: save a look, then reproduce it from the preset file ---
if [[ -z "$FILTER" || "preset" == *"$FILTER"* ]]; then
  section "Preset save / load"
  PRESET="$OUT/.demo.preset"
  if "$AT" -m cinema -s 1.2 --max-dim 1400 --preset-save "$PRESET" -o "$OUT/.psave" -q -y -n "$SRC" >/dev/null 2>&1 && [[ -s "$PRESET" ]]; then
    printf "  ${G}✓${Z} %-22s ${D}%-44s${Z} %s\n" "80_preset_save" "saved a cinema look to a preset file" "$(fsize "$PRESET")"
    PASS=$((PASS+1))
    run 81_preset_load "reproduce the look from the preset"  --preset-load "$PRESET"
  else
    printf "  ${R}✗${Z} %-22s ${D}%-44s${Z} ${R}FAILED${Z}\n" "80_preset_save" "saved a cinema look to a preset file"
    FAILN=$((FAILN+1))
  fi
fi

# ---------------------------------------------------------------------------- #
#  SUMMARY                                                                       #
# ---------------------------------------------------------------------------- #
printf "\n${B}Summary:${Z} ${G}%d passed${Z}" "$PASS"
[[ "$FAILN" -gt 0 ]] && printf ", ${R}%d failed${Z}" "$FAILN"
[[ "$SKIP"  -gt 0 ]] && printf ", ${D}%d skipped${Z}" "$SKIP"
printf "\n"
printf "Open ${B}%s${Z} to compare the results visually.\n" "$OUT"
[[ "$FAILN" -gt 0 ]] && exit 1 || exit 0
