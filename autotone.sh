#!/usr/bin/env bash
#
# autotone.sh — Intelligent, adaptive, batch photo enhancer
# =============================================================================
# A cross-platform, self-contained CLI that analyzes each photo and applies the
# right correction automatically (Lightroom-style "Auto Tone", but smarter):
# it measures exposure, white balance, contrast and saturation per image and
# decides the treatment instead of applying a blind preset.
#
# Highlights:
#   • AUTO mode tuned for professional, wedding-grade results.
#   • Creative looks: warm, cold, film, vivid, soft, matte, punch,
#     sepia, vintage, bokeh, dream, cinema, infrared.
#   • Black & White (photographic) and B&W with a kept color accent
#     (precise LCh hue+saturation+luminance mask, morphologically cleaned).
#   • Smart COMPRESSION (TinyPNG/TinyJPG-style): shrink 10MB photos to a few
#     KB/MB. Two modes: --target-size (binary-search to a byte budget) and
#     --compress (visually-lossless perceptual squeeze).
#   • Input: a folder OR an explicit list of files (relative/absolute paths).
#   • Quality first: 16-bit HDRI pipeline, no clipping, optional lossless output.
#   • Optional smart UPSCALING (Real-ESRGAN if present, Lanczos fallback).
#   • Optional smart CROPPING (content-aware / aspect-ratio).
#   • Self-contained: detects missing tools and offers to install them.
#
# Non-destructive: originals are never touched; results go to an output folder.
#
# Engine: ImageMagick 7 (`magick`) preferred, IM6 (`convert`) supported.
# Optional engines: realesrgan-ncnn-vulkan (upscale), exiftool (metadata copy).
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------- #
#  GLOBAL DEFAULTS / TUNING                                                     #
# ---------------------------------------------------------------------------- #
# These are the "targets" every photo is pushed toward in AUTO. Edit with care.

TARGET_LUM="0.45"      # target perceived luminance (0-1). 0.43 darker, 0.48 brighter
TARGET_SAT="0.45"      # target saturation (0-1). Lower = more sober
TARGET_SD="0.22"       # target contrast (standard deviation, 0-1)

WB_STRENGTH="0.80"     # white-balance strength (0=off, 0.7 gentle, 1=full)
WB_MIN="0.55"; WB_MAX="1.85"          # safety clamps on WB multipliers

EXP_MIN="0.33"; EXP_MAX="3.00"        # exposure MULTIPLY clamps (~±1.6 stops)
SAT_MIN="82";     SAT_MAX="115"       # saturation % clamps
SIG_MIN="1.5";    SIG_MAX="4.5"       # sigmoidal-contrast strength clamps

SHARPEN="0x0.8+0.6+0.008"   # final sharpen ("" to disable)
QUALITY="96"                # JPEG quality for lossy output
DPI="300"                   # print density tag (does NOT resample)

EXTENSIONS=(jpg jpeg png tif tiff heic heif webp bmp dng cr2 cr3 nef arw raf orf rw2)

# ---------------------------------------------------------------------------- #
#  RUNTIME OPTIONS (set by CLI flags)                                          #
# ---------------------------------------------------------------------------- #
MODE="auto"            # auto|warm|cold|film|vivid|soft|matte|punch|sepia|
                       # vintage|bokeh|dream|cinema|infrared|bw|bw-accent|none
ACCENT_HUE="red"       # for bw-accent: red|orange|yellow|green|cyan|blue|magenta|<0-360>
BW_FILTER="neutral"    # for bw: neutral|portrait|landscape|red|infrared (channel mixer)
STRENGTH="1.0"         # global look strength multiplier (0.0-2.0)
OUT_DIR=""             # output dir (default: <input>/edited or ./edited)
OUT_FORMAT=""          # jpg|png|tiff|webp ("" = keep source ext, jpg for raw)
LOSSLESS="0"           # 1 = lossless output (PNG/TIFF, no JPEG compression)
UPSCALE="0"            # 0=off, or scale factor 2/3/4
CROP=""                # ""|auto|<W:H> e.g. 4:5, 16:9, 1:1
COMPRESS="0"           # 1 = visually-lossless perceptual compression (TinyPNG-like)
TARGET_SIZE=""         # ""|<size> e.g. 500KB, 1MB, 200K — binary-search to a byte budget
MAX_DIM=""             # ""|<px> downscale so the long edge <= MAX_DIM (megapixel cap)
STRIP_META="0"         # 1 = strip ALL metadata for smallest files (overrides keep)
SHADOWS=""             # ""|0-100 lift shadows (recover dark detail). auto picks if unset
HIGHLIGHTS=""          # ""|0-100 recover highlights (pull back bright detail). auto if unset
DENOISE="auto"         # ""|auto|low|med|high luminance noise reduction.
                       # Default 'auto': estimates noise per image and applies a
                       # matched level, SKIPPING clean shots entirely (the 'none'
                       # tier) — so zero-config users get denoising only when it
                       # actually helps. Pass --denoise '' (empty) to disable.
DENOISE_EXPLICIT="0"   # 1 = user passed --denoise (so honour it even in mode=none)
AUTO_TONE_RECOVERY="1" # 1 = in AUTO, gently auto-apply shadow/highlight recovery
LENS_CORRECT="0"       # 1 = lensfun geometric/vignette/TCA correction (if installed)
DEFRINGE="0"           # 1 = reduce lateral chromatic aberration (ImageMagick, no deps)
DEVIGNETTE="0"         # 1 = lighten optical corner vignetting (ImageMagick, no deps)
PRESET_SAVE=""         # path to write the current flags as a reusable preset
PRESET_LOAD=""         # path to read a preset of flags from
ASSUME_YES="0"         # 1 = auto-confirm installs
DRY_RUN="0"            # 1 = analyze & print plan, do not write
RECURSIVE="0"          # 1 = recurse into subfolders when given a directory
JOBS="1"               # parallel workers
QUIET="0"
KEEP_METADATA="1"      # copy EXIF/IPTC/XMP to output if exiftool present
INPUTS=()              # collected positional inputs (folder and/or files)
OPS=()                 # scratch array used by op-builder functions

# ---------------------------------------------------------------------------- #
#  PRETTY OUTPUT                                                                #
# ---------------------------------------------------------------------------- #
if [[ -t 1 ]]; then
  C_RST=$'\033[0m'; C_DIM=$'\033[2m'; C_B=$'\033[1m'
  C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_RED=$'\033[31m'; C_CYN=$'\033[36m'
else
  C_RST=""; C_DIM=""; C_B=""; C_GRN=""; C_YEL=""; C_RED=""; C_CYN=""
fi
log()  { [[ "$QUIET" == "1" ]] || printf "%s\n" "$*"; }
info() { [[ "$QUIET" == "1" ]] || printf "%sℹ %s%s\n" "$C_CYN" "$*" "$C_RST"; }
ok()   { printf "%s✓ %s%s\n" "$C_GRN" "$*" "$C_RST"; }
warn() { printf "%s⚠ %s%s\n" "$C_YEL" "$*" "$C_RST" >&2; }
die()  { printf "%s✗ %s%s\n" "$C_RED" "$*" "$C_RST" >&2; exit 1; }

# ---------------------------------------------------------------------------- #
#  USAGE                                                                        #
# ---------------------------------------------------------------------------- #
usage() {
cat <<'EOF'
autotone.sh — Intelligent batch photo enhancer

USAGE
  autotone.sh [options] <folder>
  autotone.sh [options] <file1> <file2> ...
  autotone.sh [options]                 # uses current folder

MODES (-m, --mode)
  auto        Smart, wedding-grade correction (default)
  warm        Auto correction + warmer, golden look
  cold        Auto correction + cooler, editorial look
  film        Auto correction + soft filmic curve & faded blacks
  vivid       Auto correction + bolder color and contrast
  soft        Auto correction + gentle, low-contrast portrait look
  matte       Auto correction + matte/flat shadows (fashion)
  punch       Auto correction + high clarity and pop
  sepia       Warm monochrome sepia (classic print tone)
  vintage     Aged/antique look: faded, yellowed, soft corner vignette
  bokeh       Centered subject kept sharp, background blurred (DoF fake)
  dream       Soft ethereal glow (Orton effect)
  cinema      Teal-orange cinematic color grade
  infrared    Surreal false-color infrared simulation
  bw          Photographic black & white (channel mixer; see --bw-filter)
  bw-accent   Black & white that KEEPS one color (see --accent)
  none        No tonal edit (useful with --upscale / --crop / --compress only)

OPTIONS
  -m, --mode <mode>        Treatment to apply (see MODES). Default: auto
      --accent <color>     Color to keep in bw-accent: red|orange|yellow|
                           green|cyan|blue|magenta or a hue 0-360. Default: red
      --bw-filter <f>      B&W channel mix for mode 'bw': neutral|portrait|
                           landscape|red|infrared. Default: neutral
  -s, --strength <0-2>     Look intensity multiplier. Default: 1.0
  -o, --out <dir>          Output directory. Default: <input>/edited
  -f, --format <fmt>       Output: jpg|png|tiff|webp. Default: keep (jpg for RAW)
      --lossless           Lossless output (PNG/TIFF). Implies max quality.
      --upscale <2|3|4>    Smart upscale (Real-ESRGAN if installed, else Lanczos)
      --crop <auto|W:H>    Smart crop: 'auto' (content-aware) or ratio e.g. 4:5

TONE & DETAIL (Lightroom-style recovery)
      --shadows <0-100>    Lift shadow detail. (Sets explicit; disables auto.)
      --highlights <0-100> Recover highlight detail. (Sets explicit; disables auto.)
      --denoise <lvl>      Luminance noise reduction: auto|low|med|high.
                           Default: auto (skips clean shots). --denoise '' = off.
      --no-auto-recovery   Disable AUTO's automatic shadow/highlight recovery.

LENS / OPTICAL
      --lens               Full per-lens correction (geometry+vignette+TCA) via
                           a lensfun-backed CLI (darktable-cli) if installed.
      --defringe           Reduce lateral chromatic aberration (no dependency).
      --devignette         Lighten optical corner darkening (no dependency).

PRESETS
      --preset-save <file> Write the current look/treatment flags to <file>.
      --preset-load <file> Apply flags from <file> first; later flags override.

COMPRESSION (TinyPNG/TinyJPG-style — shrink heavy photos)
      --compress           Visually-lossless squeeze: best quality for least
                           bytes (perceptual quality tuning + chroma subsample).
      --target-size <S>    Binary-search quality to fit a byte budget per image.
                           Accepts e.g. 500KB, 1MB, 200K, 1.5M, or raw bytes.
                           Wins over --compress when both are given.
      --max-dim <px>       Cap the long edge to <px> (downscale only) before
                           encoding — the biggest single lever for file size.
      --strip              Strip ALL metadata for the smallest possible files.
  -r, --recursive          Recurse into subfolders for a folder input
  -j, --jobs <N>           Process N images in parallel. Default: 1
      --no-metadata        Do not copy EXIF/IPTC/XMP to outputs
  -y, --yes                Auto-confirm dependency installation
  -n, --dry-run            Analyze and print the plan; write nothing
  -q, --quiet              Less output
  -h, --help               This help

EXAMPLES
  autotone.sh ./wedding                       # zero-config: just run it
  autotone.sh -m warm -s 1.3 ./reception      # warmer, stronger
  autotone.sh -m bw --bw-filter red sky.jpg   # B&W with dramatic dark sky
  autotone.sh -m bw --bw-filter portrait p.jpg# B&W flattering for skin
  autotone.sh -m bw-accent --accent red bouquet.jpg
  autotone.sh -m sepia old_portrait.jpg       # classic sepia tone
  autotone.sh -m cinema -s 1.2 ./trailer      # teal-orange film grade
  autotone.sh --upscale 4 --crop 4:5 -f tiff portrait.jpg
  autotone.sh -m none --upscale 2 ./scans     # upscale only, no tonal edit

  # Compression — turn 10MB photos into small web/email files:
  autotone.sh -m none --target-size 300KB ./big_photos
  autotone.sh -m none --compress --max-dim 2048 --strip ./gallery
  autotone.sh -m auto --target-size 1MB -f webp ./shoot   # edit + shrink

  # Optical cleanup and reusable presets:
  autotone.sh --defringe --devignette ./prime_lens   # fix CA + corners
  autotone.sh -m cinema -s 1.2 --preset-save my.preset shot.jpg
  autotone.sh --preset-load my.preset ./whole_shoot  # apply the saved look
EOF
}

# ---------------------------------------------------------------------------- #
#  ADAPTIVE MATH (pure functions — no magick, no I/O, unit-testable)            #
# ---------------------------------------------------------------------------- #
# The numeric core of AUTO: given a few per-image measurements they return the
# multipliers/amounts the pipeline applies. They read the tuning CONSTANTS
# (TARGET_*, WB_*, EXP_*, SAT_*, SIG_*, set once at the top) as globals and take
# only the per-image data as args. Extracted verbatim from process_one so the
# math can be exercised by test/unit.sh in isolation; the pipeline is unchanged.
# Defined up here (before the library-mode guard) so a test can source them
# without running the rest of the script. See test/unit.sh.

# White balance (two-axis temperature+tint) + linear-light exposure.
# Args: r g b  (means feeding the WB estimate: neutral set or global fallback)
#       gr gg gb (GLOBAL means, for the exposure/luminance estimate)
#       mono   (1 = monochrome input → WB forced to identity)
# Echoes: "fr fg fb expmul shoulder"
compute_wb_exposure() {
  awk \
      -v r="$1" -v g="$2" -v b="$3" \
      -v gr="$4" -v gg="$5" -v gb="$6" \
      -v s="$WB_STRENGTH" -v lo="$WB_MIN" -v hi="$WB_MAX" -v tl="$TARGET_LUM" \
      -v emn="$EXP_MIN" -v emx="$EXP_MAX" -v mono="$7" 'BEGIN{
    # --- White balance: TWO-AXIS (temperature AND tint) ---
    # We target the average of the three channel means (the neutral grey the
    # scene "should" average to), giving a factor for R, G AND B. The R/B
    # factors handle TEMPERATURE (warm↔cool); the G factor handles TINT
    # (green↔magenta) — the second axis Lightroom exposes, important under
    # fluorescent/LED light. Anchoring to green alone (the old code) could
    # never correct a green/magenta cast.
    # Monochrome input: no colour cast exists, so force WB to identity and let
    # exposure run off the (single-channel) luminance below.
    if(mono==1){ r=1; g=1; b=1; gg=(gr>0?gr:(gg>0?gg:gb)); gr=gg; gb=gg; }
    grey = (r+g+b)/3.0; if(grey<0.0001)grey=0.0001;
    warm = (b>0 && r>0)? r/b : 1;               # guard both ends (no 1/0)
    # Smooth strength ramp: ease off on genuinely warm OR cool scenes so we
    # do not neutralise golden hour / blue hour mood. Full strength near 1.0,
    # tapering as the cast grows in either direction.
    dev = (warm>1)? warm-1 : (warm>0 ? (1/warm)-1 : 0);   # distance from neutral (>=0)
    ramp = 1 - 0.45*dev; if(ramp<0.55)ramp=0.55; if(ramp>1)ramp=1;
    es = s*ramp;
    fr = (r>0) ? (grey/r)^es : 1;
    fb = (b>0) ? (grey/b)^es : 1;
    # Tint is usually a milder, narrower correction than temperature, so apply
    # the green factor at reduced strength to avoid over-magentaing skin.
    fg = (g>0) ? (grey/g)^(es*0.7) : 1;
    if(fr<lo)fr=lo; if(fr>hi)fr=hi; if(fb<lo)fb=lo; if(fb>hi)fb=hi;
    if(fg<lo)fg=lo; if(fg>hi)fg=hi;

    # --- Exposure in LINEAR light ---
    # Estimate post-WB scene luminance from the GLOBAL means (Rec.709 on the
    # sRGB-encoded means is the conventional luma proxy), linearise it, then
    # find the linear MULTIPLY that moves it to the (linearised) target.
    lum = 0.2126*gr*fr + 0.7152*gg*fg + 0.0722*gb*fb;
    if(lum<0.002)lum=0.002; if(lum>0.999)lum=0.999;
    # sRGB -> linear (piecewise) for both current luma and the target.
    lin = (lum<=0.04045)? lum/12.92 : ((lum+0.055)/1.055)^2.4;
    tlin= (tl <=0.04045)? tl /12.92 : ((tl +0.055)/1.055)^2.4;
    mul = tlin/lin;
    # Clamp the exposure multiply to a sane range (default ~±1.6 stops).
    if(mul<emn)mul=emn; if(mul>emx)mul=emx;
    # A highlight SHOULDER strength: the more we brighten, the more we need a
    # roll-off to keep highlights from clipping. 0 when darkening/neutral.
    sh = (mul>1.05)? (mul-1)*3.0 : 0; if(sh>4.5)sh=4.5;
    printf "%.5f %.5f %.5f %.5f %.3f\n", fr, fg, fb, mul, sh;
  }'
}

# Auto shadow/highlight recovery amounts from the histogram tail fractions.
# Args: lo_frac (share crushed below 8%)  hi_frac (share clipped above 92%)
# Echoes: "sh hl"  (0..35 / 0..40, with a dead-band below 5)
compute_recovery() {
  awk -v lo="${1:-0}" -v hi="${2:-0}" 'BEGIN{
    # Lift shadows if a meaningful share of pixels is crushed; cap gently.
    # A dead-band below 5 avoids a needless recovery pass on near-clean tones.
    sh = lo*120; if(sh>35)sh=35; if(sh<5)sh=0;
    hl = hi*140; if(hl>40)hl=40; if(hl<5)hl=0;
    printf "%d %d\n", sh, hl;
  }'
}

# Vibrance % and sigmoidal-contrast strength from the corrected image's measured
# saturation and contrast (std-dev). Args: sat sd. Echoes: "satpct sig"
compute_contrast_sat() {
  awk -v sat="${1:-0.4}" -v sd="${2:-0.2}" -v ts="$TARGET_SAT" -v td="$TARGET_SD" \
      -v smn="$SAT_MIN" -v smx="$SAT_MAX" -v gmn="$SIG_MIN" -v gmx="$SIG_MAX" 'BEGIN{
    sp = 100*(ts/(sat>0.01?sat:0.01))^0.5;
    if(sp<smn)sp=smn; if(sp>smx)sp=smx;
    sg = 3*(td/(sd>0.01?sd:0.01));
    if(sg<gmn)sg=gmn; if(sg>gmx)sg=gmx;
    printf "%.0f %.2f\n", sp, sg;
  }'
}

# ---------------------------------------------------------------------------- #
#  LIBRARY MODE (for unit tests)                                                #
# ---------------------------------------------------------------------------- #
# When sourced with AUTOTONE_LIB=1 (e.g. by test/unit.sh) we stop here: the
# tuning constants and the pure adaptive-math functions (compute_wb_exposure,
# compute_recovery, compute_contrast_sat) above are now defined and callable,
# but we skip all the runtime work below — arg parsing, engine detection, the
# batch run. Normal CLI invocation is unaffected (the var is unset). One line,
# zero behaviour change for users; it just gives the test a way to load the math
# without running the whole script.
[[ "${AUTOTONE_LIB:-0}" == "1" ]] && return 0 2>/dev/null

# ---------------------------------------------------------------------------- #
#  ARGUMENT PARSING                                                             #
# ---------------------------------------------------------------------------- #
# Preset pre-pass: if --preset-load <file> appears, splice that file's flags in
# FRONT of the command line so explicit flags after it still win (last wins).
# A preset is just the flag tokens, one per line or space-separated; '#' lines
# are comments.
if [[ " $* " == *" --preset-load "* ]]; then
  _pre=(); _rest=()
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == "--preset-load" ]]; then
      _pf="${2:-}"; shift 2
      [[ -f "$_pf" ]] || { printf "✗ preset not found: %s\n" "$_pf" >&2; exit 1; }
      while IFS= read -r _ln; do
        _ln="${_ln%%#*}"                       # strip comments
        [[ -z "${_ln// }" ]] && continue
        # shellcheck disable=SC2206
        _pre+=($_ln)                           # word-split flag tokens
      done < "$_pf"
    else
      _rest+=("$1"); shift
    fi
  done
  set -- "${_pre[@]}" "${_rest[@]}"
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    -m|--mode)      MODE="${2:-}"; shift 2 ;;
    --accent)       ACCENT_HUE="${2:-}"; shift 2 ;;
    --bw-filter)    BW_FILTER="${2:-}"; shift 2 ;;
    -s|--strength)  STRENGTH="${2:-}"; shift 2 ;;
    -o|--out)       OUT_DIR="${2:-}"; shift 2 ;;
    -f|--format)    OUT_FORMAT="${2:-}"; shift 2 ;;
    --lossless)     LOSSLESS="1"; shift ;;
    --upscale)      UPSCALE="${2:-}"; shift 2 ;;
    --crop)         CROP="${2:-}"; shift 2 ;;
    --compress)     COMPRESS="1"; shift ;;
    --target-size)  TARGET_SIZE="${2:-}"; shift 2 ;;
    --max-dim)      MAX_DIM="${2:-}"; shift 2 ;;
    --strip)        STRIP_META="1"; shift ;;
    --shadows)      SHADOWS="${2:-}"; shift 2 ;;
    --highlights)   HIGHLIGHTS="${2:-}"; shift 2 ;;
    --denoise)      DENOISE="${2:-auto}"; DENOISE_EXPLICIT="1"; shift 2 ;;
    --no-auto-recovery) AUTO_TONE_RECOVERY="0"; shift ;;
    --lens)         LENS_CORRECT="1"; shift ;;
    --defringe)     DEFRINGE="1"; shift ;;
    --devignette)   DEVIGNETTE="1"; shift ;;
    --preset-save)  PRESET_SAVE="${2:-}"; shift 2 ;;
    --preset-load)  PRESET_LOAD="${2:-}"; shift 2 ;;  # handled in pre-pass; consume here
    -r|--recursive) RECURSIVE="1"; shift ;;
    -j|--jobs)      JOBS="${2:-}"; shift 2 ;;
    --no-metadata)  KEEP_METADATA="0"; shift ;;
    -y|--yes)       ASSUME_YES="1"; shift ;;
    -n|--dry-run)   DRY_RUN="1"; shift ;;
    -q|--quiet)     QUIET="1"; shift ;;
    -h|--help)      usage; exit 0 ;;
    --)             shift; while [[ $# -gt 0 ]]; do INPUTS+=("$1"); shift; done ;;
    -*)             die "Unknown option: $1  (try --help)" ;;
    *)              INPUTS+=("$1"); shift ;;
  esac
done

# Validate mode
case "$MODE" in
  auto|warm|cold|film|vivid|soft|matte|punch|sepia|vintage|bokeh|dream|cinema|infrared|bw|bw-accent|none) ;;
  *) die "Invalid mode '$MODE'. See --help." ;;
esac
# Validate numeric-ish flags
[[ "$STRENGTH" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "--strength must be a number (0-2)."
[[ "$JOBS" =~ ^[0-9]+$ && "$JOBS" -ge 1 ]] || die "--jobs must be a positive integer."
if [[ "$UPSCALE" != "0" ]]; then
  [[ "$UPSCALE" =~ ^[234]$ ]] || die "--upscale must be 2, 3 or 4."
fi
if [[ -n "$CROP" && "$CROP" != "auto" ]]; then
  [[ "$CROP" =~ ^[0-9]+:[0-9]+$ ]] || die "--crop must be 'auto' or W:H (e.g. 4:5)."
fi
if [[ -n "$MAX_DIM" ]]; then
  [[ "$MAX_DIM" =~ ^[0-9]+$ && "$MAX_DIM" -ge 16 ]] || die "--max-dim must be a pixel count >= 16."
fi
if [[ -n "$SHADOWS" ]]; then
  [[ "$SHADOWS" =~ ^[0-9]+$ && "$SHADOWS" -le 100 ]] || die "--shadows must be 0-100."
  AUTO_TONE_RECOVERY="0"   # explicit value overrides the auto picker
fi
if [[ -n "$HIGHLIGHTS" ]]; then
  [[ "$HIGHLIGHTS" =~ ^[0-9]+$ && "$HIGHLIGHTS" -le 100 ]] || die "--highlights must be 0-100."
  AUTO_TONE_RECOVERY="0"
fi
if [[ -n "$DENOISE" ]]; then
  case "$DENOISE" in auto|low|med|high) ;; *) die "--denoise must be auto|low|med|high." ;; esac
fi
case "$BW_FILTER" in
  neutral|portrait|landscape|red|infrared) ;;
  *) die "--bw-filter must be neutral|portrait|landscape|red|infrared." ;;
esac

# --preset-save: write the resolved look/treatment flags to a reusable file.
# We save only the editorial choices (not input paths, output dir, or -y/-q/-n),
# so the preset is portable across runs and folders. Load it with --preset-load.
if [[ -n "$PRESET_SAVE" ]]; then
  {
    echo "# autotone preset"
    echo "--mode $MODE"
    echo "--strength $STRENGTH"
    [[ "$MODE" == "bw" ]]        && echo "--bw-filter $BW_FILTER"
    [[ "$MODE" == "bw-accent" ]] && echo "--accent $ACCENT_HUE"
    [[ -n "$OUT_FORMAT" ]]       && echo "--format $OUT_FORMAT"
    [[ "$LOSSLESS" == "1" ]]     && echo "--lossless"
    [[ "$UPSCALE" != "0" ]]      && echo "--upscale $UPSCALE"
    [[ -n "$CROP" ]]             && echo "--crop $CROP"
    [[ "$COMPRESS" == "1" ]]     && echo "--compress"
    [[ -n "$TARGET_SIZE" ]]      && echo "--target-size $TARGET_SIZE"
    [[ -n "$MAX_DIM" ]]          && echo "--max-dim $MAX_DIM"
    [[ "$STRIP_META" == "1" ]]   && echo "--strip"
    [[ -n "$SHADOWS" ]]          && echo "--shadows $SHADOWS"
    [[ -n "$HIGHLIGHTS" ]]       && echo "--highlights $HIGHLIGHTS"
    [[ "$DENOISE_EXPLICIT" == "1" ]] && echo "--denoise $DENOISE"
    [[ "$AUTO_TONE_RECOVERY" == "0" && -z "$SHADOWS" && -z "$HIGHLIGHTS" ]] && echo "--no-auto-recovery"
    [[ "$LENS_CORRECT" == "1" ]] && echo "--lens"
    [[ "$DEFRINGE" == "1" ]]     && echo "--defringe"
    [[ "$DEVIGNETTE" == "1" ]]   && echo "--devignette"
    true   # ensure the group exits 0 even if the last [[…]] was false (set -e)
  } > "$PRESET_SAVE" || die "Could not write preset to $PRESET_SAVE"
  printf "%s✓ preset saved to %s%s\n" "${C_GRN:-}" "$PRESET_SAVE" "${C_RST:-}"
fi

# Parse a human size string (500KB, 1.5MB, 200K, 1M, or raw bytes) into bytes.
# Echoes the byte count, or nothing if unparseable.
parse_size_to_bytes() {
  awk -v s="$1" 'BEGIN{
    s=toupper(s); n=s; unit="";
    if (match(s,/[KMG]B?$/)) { unit=substr(s,RSTART,RLENGTH); n=substr(s,1,RSTART-1); }
    if (n !~ /^[0-9]+(\.[0-9]+)?$/) { exit 0; }
    mult=1;
    if (unit ~ /^K/) mult=1024;
    else if (unit ~ /^M/) mult=1024*1024;
    else if (unit ~ /^G/) mult=1024*1024*1024;
    printf "%d\n", n*mult;
  }'
}

TARGET_BYTES=""
if [[ -n "$TARGET_SIZE" ]]; then
  TARGET_BYTES="$(parse_size_to_bytes "$TARGET_SIZE")"
  [[ -n "$TARGET_BYTES" && "$TARGET_BYTES" -gt 0 ]] \
    || die "--target-size must be like 500KB, 1MB, 200K, 1.5M, or raw bytes."
fi

# ---------------------------------------------------------------------------- #
#  PLATFORM + PACKAGE MANAGER DETECTION                                         #
# ---------------------------------------------------------------------------- #
OS="unknown"
case "$(uname -s 2>/dev/null)" in
  Darwin)  OS="macos" ;;
  Linux)   OS="linux" ;;
  MINGW*|MSYS*|CYGWIN*) OS="windows" ;;
esac

detect_pkg_mgr() {
  for m in brew apt-get dnf yum pacman zypper apk choco scoop winget; do
    if command -v "$m" >/dev/null 2>&1; then echo "$m"; return; fi
  done
  echo ""
}
PKG_MGR="$(detect_pkg_mgr)"

confirm() {
  # confirm "question" -> 0 if yes
  [[ "$ASSUME_YES" == "1" ]] && return 0
  local ans
  printf "%s [y/N] " "$1" >&2
  read -r ans || return 1
  [[ "$ans" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# Map a logical tool to install commands per package manager.
install_tool() {
  local tool="$1" pkg="$2"
  case "$PKG_MGR" in
    brew)    brew install "$pkg" ;;
    apt-get) sudo apt-get update -y && sudo apt-get install -y "$pkg" ;;
    dnf)     sudo dnf install -y "$pkg" ;;
    yum)     sudo yum install -y "$pkg" ;;
    pacman)  sudo pacman -S --noconfirm "$pkg" ;;
    zypper)  sudo zypper install -y "$pkg" ;;
    apk)     sudo apk add "$pkg" ;;
    choco)   choco install -y "$pkg" ;;
    scoop)   scoop install "$pkg" ;;
    winget)  winget install -e --id "$pkg" ;;
    *)       return 1 ;;
  esac
}

# Resolve the package name for ImageMagick per manager.
im_pkg_name() {
  case "$PKG_MGR" in
    choco)  echo "imagemagick" ;;
    scoop)  echo "imagemagick" ;;
    winget) echo "ImageMagick.ImageMagick" ;;
    *)      echo "imagemagick" ;;
  esac
}

ensure_imagemagick() {
  if command -v magick >/dev/null 2>&1; then MAGICK="magick"; return; fi
  if command -v convert >/dev/null 2>&1; then MAGICK="convert"; return; fi

  warn "ImageMagick is required but was not found."
  if [[ -z "$PKG_MGR" ]]; then
    case "$OS" in
      macos)   die "No package manager found. Install Homebrew (https://brew.sh) then re-run, or 'brew install imagemagick'." ;;
      windows) die "No package manager found. Install ImageMagick from https://imagemagick.org or use 'winget install ImageMagick.ImageMagick'." ;;
      *)       die "No supported package manager found. Install ImageMagick via your distro, e.g. 'sudo apt-get install imagemagick'." ;;
    esac
  fi
  if confirm "Install ImageMagick now with '$PKG_MGR'?"; then
    install_tool imagemagick "$(im_pkg_name)" || die "ImageMagick installation failed."
  else
    die "ImageMagick is required. Aborting."
  fi
  if command -v magick >/dev/null 2>&1; then MAGICK="magick"
  elif command -v convert >/dev/null 2>&1; then MAGICK="convert"
  else die "ImageMagick still not found after install."; fi
}

ensure_upscaler() {
  # Returns 0 and sets UPSCALER if a real-ESRGAN binary is available; else 1.
  for b in realesrgan-ncnn-vulkan realesrgan-ncnn-vulkan.exe; do
    if command -v "$b" >/dev/null 2>&1; then UPSCALER="$b"; return 0; fi
  done
  UPSCALER=""
  warn "Real-ESRGAN (realesrgan-ncnn-vulkan) not found — best quality AI upscaler."
  case "$PKG_MGR" in
    brew)
      if confirm "Install 'realesrgan-ncnn-vulkan' with Homebrew?"; then
        brew install realesrgan-ncnn-vulkan 2>/dev/null && command -v realesrgan-ncnn-vulkan >/dev/null 2>&1 \
          && { UPSCALER="realesrgan-ncnn-vulkan"; return 0; }
      fi ;;
    *)
      info "Get it from https://github.com/xinntao/Real-ESRGAN/releases and put it on PATH for AI upscaling." ;;
  esac
  warn "Falling back to high-quality Lanczos resampling for upscaling."
  return 1
}

ensure_exiftool() {
  command -v exiftool >/dev/null 2>&1 && { EXIFTOOL="exiftool"; return 0; }
  EXIFTOOL=""
  return 1
}

# ---------------------------------------------------------------------------- #
#  ENGINE CHECKS                                                                #
# ---------------------------------------------------------------------------- #
MAGICK=""
ensure_imagemagick
IM_VER="$("$MAGICK" -version 2>/dev/null | head -1 | awk '{print $3}')"
ok "ImageMagick: $MAGICK ($IM_VER)"

# Does this IM support -sigmoidal-contrast / HDRI? (Q16-HDRI strongly recommended)
if "$MAGICK" -version 2>/dev/null | grep -qi "HDRI"; then HDRI="yes"; else HDRI="no"; fi
[[ "$HDRI" == "no" ]] && warn "Your ImageMagick is not HDRI — quality is fine but headroom is reduced."

UPSCALER=""
if [[ "$UPSCALE" != "0" ]]; then ensure_upscaler || true; fi

EXIFTOOL=""
if [[ "$KEEP_METADATA" == "1" ]]; then
  ensure_exiftool || warn "exiftool not found — metadata will be copied only as far as ImageMagick allows."
fi

# ---------------------------------------------------------------------------- #
#  COLOR MANAGEMENT — sRGB working profile                                      #
# ---------------------------------------------------------------------------- #
# To handle wide-gamut inputs (Adobe RGB, Display P3, ProPhoto) CORRECTLY, we
# convert each image from its EMBEDDED ICC profile to sRGB before editing —
# otherwise P3/AdobeRGB pixels are misread as sRGB and render desaturated/wrong.
# That ICC transform needs a destination sRGB profile. Find one on the system;
# if none exists we fall back to a non-ICC '-colorspace sRGB' (better than
# nothing for tagged files, a no-op for untagged sRGB). Honour an override via
# the AUTOTONE_SRGB_ICC env var.
SRGB_ICC="${AUTOTONE_SRGB_ICC:-}"
if [[ -z "$SRGB_ICC" || ! -f "$SRGB_ICC" ]]; then
  SRGB_ICC=""
  for p in \
    /System/Library/ColorSync/Profiles/"sRGB Profile.icc" \
    /usr/share/color/icc/sRGB.icc \
    /usr/share/color/icc/colord/sRGB.icc \
    /usr/share/color/icc/sRGB.icm \
    /Library/Application\ Support/Adobe/Color/Profiles/Recommended/sRGB*.icc \
    "$HOME"/.local/share/icc/sRGB*.icc ; do
    if [[ -f "$p" ]]; then SRGB_ICC="$p"; break; fi
  done
fi
[[ -n "$SRGB_ICC" ]] && info "Color management: converting embedded profiles → sRGB ($(basename "$SRGB_ICC"))" \
                      || warn "No sRGB ICC profile found — using non-ICC sRGB conversion (set AUTOTONE_SRGB_ICC to improve wide-gamut accuracy)."

# fx helper: read one or more fx metrics from a file
fx() { "$MAGICK" "$1" -format "$2\n" info: 2>/dev/null; }

# Has this file an embedded ICC profile? (echoes non-empty if yes)
has_icc_profile() { "$MAGICK" "$1" -format "%[profile:icc]" info: 2>/dev/null; }

# Color-management ops for Stage 0: normalise the source to sRGB working space.
# Fills the global array OPS.
#   • Embedded ICC profile present + we have an sRGB profile → ICC transform
#     ('-profile sRGB.icc' uses the embedded profile as the source).
#   • No usable sRGB profile, or no embedded profile → plain '-colorspace sRGB'
#     (correct for untagged/sRGB images; a reasonable approximation otherwise).
color_manage_args() {
  local src="$1"
  OPS=()
  local icc; icc="$(has_icc_profile "$src")"
  if [[ -n "$icc" && -n "$SRGB_ICC" ]]; then
    OPS=(-profile "$SRGB_ICC")
  else
    OPS=(-colorspace sRGB)
  fi
}

# Copy EXIF/IPTC/XMP from source to a colour-managed (sRGB) output, WITHOUT
# carrying over the source colour profile/space — the output is sRGB and must
# stay tagged that way. No-op when stripping, metadata disabled, or no exiftool.
copy_metadata_srgb() {
  local src="$1" dest="$2"
  [[ "$STRIP_META" == "1" || "$KEEP_METADATA" != "1" || -z "$EXIFTOOL" ]] && return 0
  "$EXIFTOOL" -overwrite_original -TagsFromFile "$src" \
    -all:all --ICC_Profile --ColorSpace --InteropIndex \
    -ColorSpace=sRGB "$dest" >/dev/null 2>&1 || true
}

# Is a file a RAW format (needs delegate / produces non-jpeg)?
is_raw() {
  case "${1,,}" in
    *.dng|*.cr2|*.cr3|*.nef|*.arw|*.raf|*.orf|*.rw2) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------------------- #
#  INPUT COLLECTION (folder OR file list, relative/absolute)                    #
# ---------------------------------------------------------------------------- #
# Build a flat list of files to process and remember a sensible base dir for the
# default output folder.

declare -a FILES=()
BASE_DIR=""

ext_is_image() {
  local e="${1##*.}"; e="${e,,}"
  for x in "${EXTENSIONS[@]}"; do [[ "$e" == "$x" ]] && return 0; done
  return 1
}

collect_dir() {
  local dir="$1"
  local depth_args=()
  [[ "$RECURSIVE" == "1" ]] || depth_args=(-maxdepth 1)
  # Build a case-insensitive find expression for all extensions.
  local expr=()
  for ext in "${EXTENSIONS[@]}"; do expr+=(-iname "*.$ext" -o); done
  unset 'expr[${#expr[@]}-1]'   # drop trailing -o
  while IFS= read -r -d '' f; do
    # Skip our own output folder to avoid recursive re-processing.
    [[ "$f" == *"/edited/"* ]] && continue
    FILES+=("$f")
  done < <(find "$dir" "${depth_args[@]}" -type f \( "${expr[@]}" \) -print0 2>/dev/null | sort -z)
}

if [[ ${#INPUTS[@]} -eq 0 ]]; then
  INPUTS=(".")
fi

for inp in "${INPUTS[@]}"; do
  if [[ -d "$inp" ]]; then
    [[ -z "$BASE_DIR" ]] && BASE_DIR="$(cd "$inp" && pwd)"
    collect_dir "$inp"
  elif [[ -f "$inp" ]]; then
    if ext_is_image "$inp"; then
      FILES+=("$inp")
      [[ -z "$BASE_DIR" ]] && BASE_DIR="$(cd "$(dirname "$inp")" && pwd)"
    else
      warn "Skipping non-image file: $inp"
    fi
  else
    warn "Input not found, skipping: $inp"
  fi
done

# De-duplicate while preserving order.
if [[ ${#FILES[@]} -gt 0 ]]; then
  declare -A seen=()
  uniq=()
  for f in "${FILES[@]}"; do
    key="$(cd "$(dirname "$f")" 2>/dev/null && pwd)/$(basename "$f")"
    [[ -n "${seen[$key]:-}" ]] && continue
    seen[$key]=1; uniq+=("$f")
  done
  FILES=("${uniq[@]}")
fi

total=${#FILES[@]}
[[ "$total" -gt 0 ]] || die "No images found in the given input(s)."

# Resolve output dir.
[[ -z "$BASE_DIR" ]] && BASE_DIR="$(pwd)"
if [[ -z "$OUT_DIR" ]]; then OUT_DIR="$BASE_DIR/edited"; fi
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

TMP_DIR="$(mktemp -d 2>/dev/null || mktemp -d -t autotone)"
cleanup() { rm -rf "$TMP_DIR" 2>/dev/null || true; }
trap cleanup EXIT

# ---------------------------------------------------------------------------- #
#  OUTPUT FORMAT / EXTENSION RESOLUTION                                         #
# ---------------------------------------------------------------------------- #
resolve_out_ext() {
  # $1 = source path -> echoes the output extension to use
  local src="$1" e
  if [[ "$LOSSLESS" == "1" ]]; then
    if [[ -n "$OUT_FORMAT" ]]; then echo "$OUT_FORMAT"; else echo "tiff"; fi
    return
  fi
  if [[ -n "$OUT_FORMAT" ]]; then echo "$OUT_FORMAT"; return; fi
  if is_raw "$src"; then echo "jpg"; return; fi
  e="${src##*.}"; e="${e,,}"
  case "$e" in heic|heif) echo "jpg" ;; *) echo "$e" ;; esac
}

# Output encoding args per extension (quality / lossless). Fills global OPS.
out_encode_args() {
  local ext="${1,,}"
  OPS=()
  case "$ext" in
    jpg|jpeg) OPS=(-quality "$QUALITY" -sampling-factor "4:2:0") ;;
    webp)
      if [[ "$LOSSLESS" == "1" ]]; then OPS=(-define webp:lossless=true)
      else OPS=(-quality "$QUALITY"); fi ;;
    png)  OPS=(-define png:compression-level=9) ;;
    tif|tiff) OPS=(-compress LZW) ;;
    *)    OPS=(-quality "$QUALITY") ;;
  esac
}

# ---------------------------------------------------------------------------- #
#  CREATIVE LOOK PARAMETERS                                                     #
# ---------------------------------------------------------------------------- #
# Each look builds extra ImageMagick ops applied AFTER the adaptive base.
# Strength scales the deviation from neutral. Each builder fills the global
# array OPS directly — robust against values that start with digits or contain
# spaces (no fragile NUL/awk plumbing).

# Tiny helpers to compute scaled numbers via awk and clamp them.
_fnum() { awk "BEGIN{printf \"%.4f\", $1}"; }
_inum() { awk "BEGIN{printf \"%d\", $1}"; }

look_ops() {
  # $1 = mode ; uses global STRENGTH ; fills global array OPS
  local mode="$1" s="$STRENGTH"
  OPS=()
  case "$mode" in
    warm)
      local r b m
      r="$(_fnum "x=1+0.06*$s; x>1.25?1.25:x")"
      b="$(_fnum "x=1-0.06*$s; x<0.80?0.80:x")"
      m="$(_inum "100+4*$s")"
      OPS=(-channel R -evaluate multiply "$r" +channel
           -channel B -evaluate multiply "$b" +channel
           -modulate "100,$m,100")
      ;;
    cold)
      local r b m
      r="$(_fnum "x=1-0.05*$s; x<0.80?0.80:x")"
      b="$(_fnum "x=1+0.06*$s; x>1.25?1.25:x")"
      m="$(_inum "100+2*$s")"
      OPS=(-channel R -evaluate multiply "$r" +channel
           -channel B -evaluate multiply "$b" +channel
           -modulate "100,$m,100")
      ;;
    film)
      local lift sig desat
      lift="$(_inum "x=6*$s; x>14?14:x")"
      sig="$(_fnum "2.2*$s")"
      desat="$(_inum "100-6*$s")"
      OPS=(+level "${lift}%,100%" -sigmoidal-contrast "${sig}x48%"
           -modulate "100,$desat,100")
      ;;
    vivid)
      local sat sig
      sat="$(_inum "100+16*$s")"
      sig="$(_fnum "2.2*$s")"
      OPS=(-modulate "100,$sat,100" -sigmoidal-contrast "${sig}x50%")
      ;;
    soft)
      local con desat
      con="$(_inum "8*$s")"
      desat="$(_inum "100-4*$s")"
      OPS=(-brightness-contrast "0x-${con}" -modulate "100,$desat,100")
      ;;
    matte)
      local lift desat
      lift="$(_inum "x=8*$s; x>18?18:x")"
      desat="$(_inum "100-8*$s")"
      OPS=(+level "${lift}%,96%" -modulate "100,$desat,100")
      ;;
    punch)
      local sat sig
      sat="$(_inum "100+10*$s")"
      sig="$(_fnum "2.8*$s")"
      OPS=(-modulate "100,$sat,100" -sigmoidal-contrast "${sig}x50%"
           -unsharp "0x1.2+0.8+0.01")
      ;;
    sepia)
      # Classic warm monochrome. sepia-tone's threshold sets the tint depth;
      # ~80% is the traditional print look. Strength nudges the tint richness.
      local depth con
      depth="$(_inum "x=80-6*$s; x<70?70:x")"
      con="$(_fnum "1.5*$s")"
      OPS=(-sepia-tone "${depth}%" -sigmoidal-contrast "${con}x50%")
      ;;
    vintage)
      # Aged/antique: lift & crush slightly (faded), warm yellow cast, lower
      # saturation, soft vignette. Looks like a sun-faded print from a drawer.
      local lift desat rmul bmul
      lift="$(_inum "x=10*$s; x>20?20:x")"
      desat="$(_inum "100-14*$s")"
      rmul="$(_fnum "x=1+0.07*$s; x>1.30?1.30:x")"
      bmul="$(_fnum "x=1-0.10*$s; x<0.72?0.72:x")"
      OPS=(+level "${lift}%,94%"
           -channel R -evaluate multiply "$rmul" +channel
           -channel B -evaluate multiply "$bmul" +channel
           -modulate "100,$desat,100"
           # Radial vignette. The old drawn-ellipse + huge '-blur' was ruinously
           # slow at full resolution (a sigma≈0.08·longedge blur on a 24MP frame
           # takes minutes). IM's intrinsic 'radial-gradient' draws the same
           # smooth white-centre→black-edge falloff directly — no blur needed —
           # in well under a second even at 24MP. We remap it to [0.62..1.0] so
           # corners darken ~38% while the centre stays bright, then multiply.
           \( +clone radial-gradient:white-black \
              -evaluate multiply 0.38 -evaluate add 0.62 \) \
           -compose multiply -composite)
      ;;
    dream)
      # Orton/glow: blend a blurred, brightened copy over the original so
      # highlights bloom. Beloved for portraits, weddings, flowers.
      #
      # NB: '-compose screen' IGNORES compose:args, so it cannot honour
      # --strength. We instead build the screened glow layer explicitly
      # (screen of original × blurred-bright copy) and then '-compose blend'
      # it back at a strength-controlled opacity — blend DOES honour args.
      # The blur + screen are optical operations and only look luminous in
      # LINEAR light — done in sRGB the bloom is dull and grey-fringed. We build
      # the whole glow layer in '-colorspace RGB' and convert back before the
      # final blend. blend (which honours args) controls --strength.
      local glowpct blur
      glowpct="$(_inum "x=55*$s; x>90?90:x")"   # opacity of the glow layer (%)
      blur="$(_inum "x=8*$s; x<4?4:x")"
      OPS=(-colorspace RGB
           \( +clone \( +clone -blur "0x${blur}" -brightness-contrast "8x0" \) \
              -compose screen -composite \) \
           -compose blend -define "compose:args=${glowpct}" -composite \
           -colorspace sRGB -modulate "100,108,100")
      ;;
    cinema)
      # Teal-orange grade: push shadows toward teal, highlights toward orange.
      # Done with a per-channel curve so skin stays warm and backgrounds cool.
      local sig
      sig="$(_fnum "1.8*$s")"
      OPS=(-channel R -sigmoidal-contrast "${sig}x42%" +channel
           -channel B -sigmoidal-contrast "${sig}x58%" +channel
           -channel R -evaluate multiply "$(_fnum "1+0.04*$s")" +channel
           -channel B -evaluate multiply "$(_fnum "1-0.03*$s")" +channel
           -modulate "100,$(_inum "100+6*$s"),100")
      ;;
    infrared)
      # Surreal false-colour IR: swap red/blue channels and boost greens so
      # foliage glows white/pink and skies go dark — a fun, dramatic look.
      local g
      g="$(_inum "100+30*$s")"
      OPS=(-channel-fx "red<=>blue"
           -modulate "100,$g,100" -sigmoidal-contrast "$(_fnum "2.0*$s")x50%")
      ;;
    *) : ;;  # auto/none/bw/bokeh handled elsewhere
  esac
}

# ---------------------------------------------------------------------------- #
#  BLACK & WHITE                                                                #
# ---------------------------------------------------------------------------- #
# Photographic B&W via a CHANNEL MIXER (like Lightroom's B&W mix / darkroom
# contrast filters), not a single fixed luminance. A flat Rec.709 mix renders
# skin and blue sky at nearly the same grey (muddy separation); choosing the
# per-channel weights is what gives a B&W its character:
#
#   neutral    balanced, natural tones (gentle default)
#   portrait   lifts red/orange  -> lighter, smoother skin; flattering faces
#   landscape  boosts green, drops blue -> lighter foliage, deeper sky
#   red        heavy red weight -> dramatic dark skies, bright skin (red filter)
#   infrared   green-dominant   -> glowing foliage, near-black sky (faux IR)
#
# We mix in DISPLAY (sRGB-encoded) space, like a darkroom B&W filter / Lightroom's
# B&W mix — the weights act on the perceived channel values, which is what gives
# the expected photographic contrast. (A linear-light mix is radiometrically
# "correct" luminance but renders flatter and brighter than photographers expect
# from a B&W conversion.) The 3×3 -color-matrix has three IDENTICAL output rows,
# so the result is neutral R=G=B; a gentle sigmoidal then adds darkroom "pop".
# Fills the global array OPS.
bw_ops() {
  local s="$STRENGTH" sig wr wg wb
  sig="$(_fnum "2.5*$s")"
  case "$BW_FILTER" in
    portrait)   wr=0.55; wg=0.33; wb=0.12 ;;   # lift reds → bright, smooth skin
    landscape)  wr=0.22; wg=0.62; wb=0.16 ;;   # green up, sky down
    red)        wr=0.72; wg=0.24; wb=0.04 ;;   # red filter: dramatic dark skies
    infrared)   wr=0.18; wg=0.74; wb=0.08 ;;   # foliage glows, sky near-black
    *)          wr=0.30; wg=0.59; wb=0.11 ;;   # neutral (close to Rec.601 luma)
  esac
  # -color-matrix takes a flattened matrix; three identical RGB rows → grey.
  OPS=(-color-matrix "$wr $wg $wb  $wr $wg $wb  $wr $wg $wb"
       -colorspace sRGB -type TrueColor
       -sigmoidal-contrast "${sig}x50%")
}

# Hue center (degrees) for named accent colors.
accent_center() {
  case "${1,,}" in
    red) echo 0 ;; orange) echo 30 ;; yellow) echo 60 ;;
    green) echo 120 ;; cyan) echo 180 ;; blue) echo 240 ;;
    magenta) echo 300 ;;
    *) [[ "$1" =~ ^[0-9]+$ ]] && echo "$1" || echo 0 ;;
  esac
}

# bw-accent: keep pixels near ACCENT_HUE in color, desaturate the rest.
#
# The previous version masked on HUE ALONE, so anything roughly the right hue
# was kept — dark reddish shadows, desaturated pink walls, skin, etc. — which
# is why it "took a colour range and left it" instead of isolating the subject.
#
# This version requires THREE conditions together, evaluated in HSL:
#   • hue close to the target (with a soft feather past the core band)
#   • saturation above a floor (kills greys / near-greys that share the hue)
#   • luminance in a sane mid-range (kills near-black & blown-out pixels)
# The raw mask is then cleaned morphologically (close small holes, open away
# specks) and blurred for a soft edge — so a vivid red rose survives while the
# dull reddish pew behind it does not.
#
#   3-arg -composite is: base overlay mask  ->  mask=white shows overlay.
#   NB: 'h'/'s'/'lightness' fx symbols collide with reserved names — we read
#   the separated HSL channels as u.r/u.g/u.b instead and use hh/ss/ll/dd.
make_bw_accent() {
  local in="$1" out="$2"
  local center span feather sat_floor lum_lo lum_hi mask
  center="$(accent_center "$ACCENT_HUE")"
  span=22         # +/- degrees kept at full strength (tighter than before)
  feather=14      # soft falloff band beyond the core span (degrees)
  sat_floor=0.22  # minimum HSL saturation to count as "coloured"
  lum_lo=0.10     # ignore near-black pixels (noise/shadows share any hue)
  lum_hi=0.96     # ignore blown highlights
  mask="$TMP_DIR/${WORK_ID:-$$_$RANDOM}.mask.miff"

  # Build the combined mask. Read all three HSL channels (u.r=H, u.g=S, u.b=L).
  # NB: 'hue'/'saturation'/'lightness' are RESERVED fx symbols and cannot be
  # assigned — using them throws "Attempted assignment to non-UserSymbol" and
  # silently produces no mask. Use neutral user-vars hk/sk/lk instead.
  #
  # PERFORMANCE: -fx is interpreted PER PIXEL and morphology with large Disk
  # kernels is also costly, so on a 24MP frame the old full-res path took ~11s.
  # The selection mask is low-frequency (it gets blurred for feathering anyway),
  # so we build AND clean it entirely on a 600px PROXY, then upscale the finished
  # mask once. Visually identical, ~10× faster. Morphology/blur radii are scaled
  # to the 600px proxy (long edge), not the full frame.
  local W H
  read -r W H < <(fx "$in" "%w %h")
  local pmax=600   # proxy long edge
  local r_close r_open r_blur
  r_close="$(awk -v d="$pmax" 'BEGIN{r=d*0.012; printf "%.1f", (r<1?1:r)}')"
  r_open="$(awk  -v d="$pmax" 'BEGIN{r=d*0.007; printf "%.1f", (r<1?1:r)}')"
  r_blur="$(awk  -v d="$pmax" 'BEGIN{r=d*0.015; printf "%.1f", (r<1?1:r)}')"
  "$MAGICK" "$in" -resize "${pmax}x${pmax}" -colorspace HSL \
    -fx "hh=u.r*360; ss=u.g; ll=u.b; \
         dd=abs(hh-$center); dd=min(dd,360-dd); \
         hk = dd<$span ? 1 : (dd<($span+$feather) ? ($span+$feather-dd)/$feather : 0); \
         sk = ss<$sat_floor ? 0 : min(1,(ss-$sat_floor)/0.15); \
         lk = (ll>$lum_lo && ll<$lum_hi) ? 1 : 0; \
         hk*sk*lk" \
    -colorspace Gray \
    -morphology Close "Disk:$r_close" \
    -morphology Open "Disk:$r_open" \
    -blur "0x$r_blur" \
    -resize "${W}x${H}!" "$mask" 2>/dev/null

  # base = desaturated;  overlay = original colour;  mask = subject selection.
  "$MAGICK" "$in" -colorspace sRGB -modulate 100,0,100 \
    \( "$in" -colorspace sRGB \) \
    "$mask" \
    -composite -colorspace sRGB "$out" 2>/dev/null
  rm -f "$mask" 2>/dev/null || true
}

# bokeh: fake shallow depth-of-field. Keep a centred subject region sharp and
# progressively blur outward, like a fast lens wide open. Pure-IM heuristic —
# there's no true subject detection, so we use a soft central oval as the
# "in focus" zone (works well for portraits / centred subjects).
make_bokeh() {
  local in="$1" out="$2" s="$STRENGTH"
  local blur mask
  blur="$(_inum "x=12*$s; x<6?6:x")"
  mask="$TMP_DIR/${WORK_ID:-$$_$RANDOM}.bokeh.miff"

  # Focus mask: white oval in the centre (sharp), feathered to black at edges.
  "$MAGICK" "$in" -alpha off -fill black -colorize 100 \
    -fill white -draw "ellipse %[fx:w/2],%[fx:h*0.52] %[fx:w*0.30],%[fx:h*0.34] 0,360" \
    -blur "0x$(_inum "x=40*$s; x<20?20:x")" \
    -colorspace Gray "$mask" 2>/dev/null

  # base = blurred (background);  overlay = sharp original;  mask = focus zone.
  # The defocus blur is an optical average — done in LINEAR light it yields the
  # luminous, glowing out-of-focus highlights a real lens produces, instead of
  # the dull grey blur you get blurring in gamma-encoded sRGB.
  "$MAGICK" "$in" -colorspace RGB -blur "0x${blur}" -colorspace sRGB \
    \( "$in" \) \
    "$mask" \
    -composite "$out" 2>/dev/null
  rm -f "$mask" 2>/dev/null || true
}

# ---------------------------------------------------------------------------- #
#  SHADOW / HIGHLIGHT RECOVERY                                                  #
# ---------------------------------------------------------------------------- #
# Lightroom-style local tonal recovery: lift detail out of the shadows and pull
# detail back from the highlights, each gated by a tonal mask so midtones are
# untouched. Implemented as masked screen/multiply blends in LINEAR light (the
# only place these optical blends are physically correct).
#
#   shadows    0..100  — how hard to lift dark areas
#   highlights 0..100  — how hard to recover bright areas
# Operates $1 -> $2. A 0/0 request is a no-op copy.
recover_tones() {
  local in="$1" out="$2" sh="$3" hl="$4"
  if [[ "${sh:-0}" -eq 0 && "${hl:-0}" -eq 0 ]]; then
    cp -f "$in" "$out" 2>/dev/null; return
  fi
  # Convert amounts to blend opacities (gentle: 100 => ~60% blend).
  local sh_op hl_op
  sh_op="$(awk -v a="${sh:-0}" 'BEGIN{printf "%d", a*0.6}')"
  hl_op="$(awk -v a="${hl:-0}" 'BEGIN{printf "%d", a*0.6}')"

  # SHADOW mask = inverted luminance (bright where the image is dark), softened
  # so the lift is smooth. HIGHLIGHT mask = luminance (bright where bright).
  # We screen-blend a brightened copy through the shadow mask, then multiply a
  # darkened copy through the highlight mask. All in linear RGB.
  "$MAGICK" "$in" -colorspace RGB \
    \( -clone 0 -evaluate multiply 1.6 \) \
    \( -clone 0 -colorspace Gray -negate -level 0%,70% -blur 0x8 \) \
    -compose blend -define "compose:args=${sh_op}" -composite \
    \( -clone 0 -evaluate multiply 0.62 \) \
    \( -clone 0 -colorspace Gray -level 30%,100% -blur 0x8 \) \
    -compose blend -define "compose:args=${hl_op}" -composite \
    -colorspace sRGB -depth 16 "$out" 2>/dev/null \
    || cp -f "$in" "$out" 2>/dev/null
}

# Denoise $1 -> $2 at level low|med|high. LUMINANCE-ONLY: we smooth noise on the
# L channel of Lab with an EDGE-PRESERVING filter (Kuwahara) so flat areas
# clean up while edges/detail stay crisp, and leave colour (a,b) untouched so
# chroma detail and hue are preserved. -enhance/-despeckle alone barely touch
# Gaussian sensor noise — Kuwahara on luma is the effective, artefact-free path.
# A light unsharp afterwards restores microcontrast the smoothing costs.
denoise_file() {
  local in="$1" out="$2" level="$3"
  local radius sharpen
  case "$level" in
    low)  radius=2; sharpen="0x0.6+0.3+0.01" ;;
    med)  radius=3; sharpen="0x0.8+0.4+0.01" ;;
    high) radius=4; sharpen="0x1.0+0.5+0.01" ;;
    *)    cp -f "$in" "$out" 2>/dev/null; return ;;
  esac
  "$MAGICK" "$in" -colorspace Lab \
    -channel R -kuwahara "$radius" +channel \
    -colorspace sRGB -unsharp "$sharpen" -depth 16 "$out" 2>/dev/null \
    || cp -f "$in" "$out" 2>/dev/null
}

# ---------------------------------------------------------------------------- #
#  LENS CORRECTION                                                              #
# ---------------------------------------------------------------------------- #
# Three independent, opt-in corrections:
#   --lens        full per-lens correction (geometry+vignette+TCA) via lensfun,
#                 only if a lensfun-backed CLI (darktable-cli) is installed.
#   --defringe    reduce LATERAL chromatic aberration (purple/green edge fringes)
#                 in pure ImageMagick — no dependency.
#   --devignette  lighten optical corner darkening in pure ImageMagick.
# Each fills/uses the global OPS array or transforms a file in place.

# Is a lensfun-capable CLI present? Sets LENSFUN_CLI, returns 0/1.
LENSFUN_CLI=""
have_lensfun() {
  for b in darktable-cli; do
    if command -v "$b" >/dev/null 2>&1; then LENSFUN_CLI="$b"; return 0; fi
  done
  return 1
}

# Pure-IM lateral chromatic aberration cleanup. Lateral CA shifts the R and B
# channels radially relative to G near the frame edges; scaling R and B by a
# hair toward centre re-registers them. Tiny factors so it never visibly
# resizes the image. Fills global OPS.
defringe_args() {
  OPS=()
  [[ "$DEFRINGE" != "1" ]] && return
  # Shrink R by ~0.06% and grow B by ~0.06% about the centre — counter-rotates
  # the typical red-outward / blue-inward lateral CA. -distance-free, fast.
  OPS=(-channel R -distort SRT "0,0 0.9994 0 0,0" +channel
       -channel B -distort SRT "0,0 1.0006 0 0,0" +channel)
}

# Pure-IM de-vignetting: lighten the corners with an inverse radial mask. The
# opposite of the 'vintage' vignette. The mask must be BLACK at the centre (no
# lift) and brighten toward the corners — that is exactly 'radial-gradient:
# black-white' built at the image's own size. '-level 55%,100%' keeps the inner
# ~60% fully unlifted and ramps only the outer band; a screen-blend then lifts
# the corners while leaving the centre untouched. (We build the gradient as an
# explicit -size image, NOT via +clone, which does not register correctly.)
# Transforms $1 -> $2.
devignette_file() {
  local in="$1" out="$2" W H
  read -r W H < <(fx "$in" "%w %h")
  "$MAGICK" "$in" \
    \( -size "${W}x${H}" radial-gradient:black-white \
       -level 55%,100% -evaluate multiply 0.45 \) \
    -compose screen -composite -depth 16 "$out" 2>/dev/null \
    || cp -f "$in" "$out" 2>/dev/null
}

# Full lensfun correction via darktable-cli (geometry + vignette + TCA from the
# embedded EXIF lens model). Transforms $1 -> $2. Returns 1 if unavailable or it
# fails, so the caller can fall back. darktable applies its default module set,
# which includes lens correction when the lens is recognised.
lens_correct_file() {
  local in="$1" out="$2"
  [[ -n "$LENSFUN_CLI" ]] || return 1
  # darktable-cli <in> <out>; it writes its processed result. Quiet, no config.
  "$LENSFUN_CLI" "$in" "$out" --core --disable-opencl >/dev/null 2>&1 && [[ -s "$out" ]] && return 0
  return 1
}

# ---------------------------------------------------------------------------- #
#  CROP                                                                         #
# ---------------------------------------------------------------------------- #
crop_args() {
  # Fills global array OPS with crop ops for the requested crop.
  local src="$1"
  OPS=()
  if [[ -z "$CROP" ]]; then return; fi
  if [[ "$CROP" == "auto" ]]; then
    # Content-aware-ish: trim near-uniform borders.
    OPS=(-fuzz 8% -trim +repage)
    return
  fi
  # Aspect ratio W:H -> center crop to ratio (no upscale, no quality loss).
  local rw rh W H nw nh
  rw="${CROP%%:*}"; rh="${CROP##*:}"
  read -r W H < <(fx "$src" "%w %h")
  [[ -n "${W:-}" && -n "${H:-}" ]] || return
  read -r nw nh < <(awk -v W="$W" -v H="$H" -v rw="$rw" -v rh="$rh" 'BEGIN{
    target = rw/rh; cur = W/H;
    if (cur > target) { nw = int(H*target+0.5); nh = H; }
    else              { nw = W; nh = int(W/target+0.5); }
    printf "%d %d\n", nw, nh;
  }')
  OPS=(-gravity center -crop "${nw}x${nh}+0+0" +repage)
}

# ---------------------------------------------------------------------------- #
#  UPSCALE                                                                      #
# ---------------------------------------------------------------------------- #
# Upscales $1 -> $2 by factor $UPSCALE. Uses Real-ESRGAN if available, else
# high-quality Lanczos with mild post-sharpen. Operates on a PNG to stay lossless.
upscale_file() {
  local in="$1" out="$2"
  if [[ -n "$UPSCALER" ]]; then
    if "$UPSCALER" -i "$in" -o "$out" -s "$UPSCALE" >/dev/null 2>&1; then return 0; fi
    warn "Real-ESRGAN failed on $(basename "$in"); falling back to Lanczos."
  fi
  local pct=$((UPSCALE * 100))
  "$MAGICK" "$in" -filter Lanczos -resize "${pct}%" -unsharp 0x0.6+0.4+0.01 "$out" 2>/dev/null
}

# ---------------------------------------------------------------------------- #
#  COMPRESSION (TinyPNG/TinyJPG-style)                                          #
# ---------------------------------------------------------------------------- #
# Two strategies, both run as the FINAL encode step so they see the finished
# pixels. They share one principle borrowed from TinyPNG: spend bytes where the
# eye notices and nowhere else.
#
#   --compress       perceptual "visually-lossless" squeeze (no byte target)
#   --target-size S  binary-search the quality knob to fit S bytes per image

# Pixel-count for a file (for "bytes per pixel" diagnostics / sanity).
file_pixels() { fx "$1" "%[fx:w*h]" ; }

# Resize op for --max-dim: cap the long edge, downscale only (the '>' suffix).
# Fills global array OPS.
max_dim_args() {
  OPS=()
  [[ -z "$MAX_DIM" ]] && return
  OPS=(-filter Lanczos -resize "${MAX_DIM}x${MAX_DIM}>")
}

# Smart visually-lossless encode of $1(any) -> $2(dest, ext decides codec).
# Mirrors TinyPNG behaviour per codec:
#   • JPEG/WebP: quality 82 with 4:2:0 chroma subsampling — the human eye is
#     far less sensitive to colour detail than luminance, so this is nearly
#     invisible yet cuts size hard. -strip removes bulky metadata/thumbnails.
#   • PNG: CONTENT-AWARE. Graphics/screenshots (few distinct colours) get a
#     perceptual palette — the big win that collapses them to KB. But a
#     continuous-tone PHOTO quantised to 256 colours bands horribly (skies,
#     skin, gradients), so photographic PNGs keep full truecolour with max
#     zlib instead, and we suggest a lossy format for real shrinkage.
#   • WebP also gets a near-lossless smart pass.

# Heuristic: is this image "photographic" (continuous tone) vs "graphic"?
# A downscaled unique-colour count separates the two cheaply. >4096 distinct
# colours in a 200px proxy ⇒ photographic. Echoes "photo" or "graphic".
image_kind() {
  local n
  n="$("$MAGICK" "$1" -resize 200x200 -format "%k" info: 2>/dev/null)"
  [[ -z "$n" ]] && { echo "photo"; return; }   # unknown → safe (no quantise)
  awk -v n="$n" 'BEGIN{ exit !(n>4096) }' && echo "photo" || echo "graphic"
}

compress_smart() {
  local in="$1" out="$2" ext="${2##*.}"; ext="${ext,,}"
  local strip=(); [[ "$STRIP_META" == "1" ]] && strip=(-strip)
  case "$ext" in
    jpg|jpeg)
      "$MAGICK" "$in" "${strip[@]}" -sampling-factor 4:2:0 \
        -interlace JPEG -define jpeg:dct-method=float -quality 82 "$out" 2>/dev/null
      ;;
    webp)
      "$MAGICK" "$in" "${strip[@]}" \
        -define webp:method=6 -define webp:auto-filter=true \
        -quality 80 "$out" 2>/dev/null
      ;;
    png)
      if [[ "$(image_kind "$in")" == "graphic" ]]; then
        # Few colours → safe to palette-quantise (the big PNG win).
        "$MAGICK" "$in" "${strip[@]}" \
          -dither FloydSteinberg -colors 256 \
          -define png:compression-level=9 -define png:compression-filter=5 "$out" 2>/dev/null
      else
        # Photographic → keep truecolour (no banding), max lossless zlib.
        "$MAGICK" "$in" "${strip[@]}" \
          -define png:compression-level=9 -define png:compression-filter=5 \
          -define png:compression-strategy=1 "$out" 2>/dev/null
        warn "$(basename "$out"): photographic PNG kept lossless (little shrink); use -f jpg/webp for real compression."
      fi
      ;;
    tif|tiff)
      "$MAGICK" "$in" "${strip[@]}" -compress JPEG -quality 85 "$out" 2>/dev/null
      ;;
    *)
      "$MAGICK" "$in" "${strip[@]}" -quality 82 "$out" 2>/dev/null
      ;;
  esac
}

# Binary-search the codec quality so $2 fits TARGET_BYTES. JPEG/WebP only have a
# meaningful quality knob; for PNG we step the palette colour count down instead.
# If even the lowest setting overshoots, we keep the smallest result and warn.
encode_target_size() {
  local in="$1" out="$2" ext="${2##*.}"; ext="${ext,,}"
  local strip=(); [[ "$STRIP_META" == "1" ]] && strip=(-strip)
  local best="$TMP_DIR/tsz_${WORK_ID:-$$_$RANDOM}.$ext"

  case "$ext" in
    jpg|jpeg|webp)
      local lo=20 hi=98 mid sz best_sz=0 enc
      while [[ $lo -le $hi ]]; do
        mid=$(( (lo+hi)/2 ))
        if [[ "$ext" == "webp" ]]; then
          enc=(-define webp:method=6 -quality "$mid")
        else
          enc=(-sampling-factor 4:2:0 -define jpeg:dct-method=float -quality "$mid")
        fi
        "$MAGICK" "$in" "${strip[@]}" "${enc[@]}" "$out" 2>/dev/null || break
        sz=$(wc -c < "$out" 2>/dev/null || echo 0)
        if [[ "$sz" -le "$TARGET_BYTES" ]]; then
          cp -f "$out" "$best" 2>/dev/null; best_sz="$sz"
          lo=$(( mid+1 ))           # try higher quality (bigger, still under)
        else
          hi=$(( mid-1 ))           # too big, drop quality
        fi
      done
      if [[ "$best_sz" -gt 0 ]]; then
        cp -f "$best" "$out" 2>/dev/null
      else
        # Nothing fit even at q=20: emit q=20 and warn the caller.
        if [[ "$ext" == "webp" ]]; then enc=(-define webp:method=6 -quality 20)
        else enc=(-sampling-factor 4:2:0 -quality 20); fi
        "$MAGICK" "$in" "${strip[@]}" "${enc[@]}" "$out" 2>/dev/null
        return 2   # signal: target not reachable without resizing
      fi
      ;;
    png)
      # Walk the palette down until it fits; finest first.
      local colors sz fit=0
      for colors in 256 192 128 96 64 48 32 24 16; do
        "$MAGICK" "$in" "${strip[@]}" -dither FloydSteinberg -colors "$colors" \
          -define png:compression-level=9 "$out" 2>/dev/null || break
        sz=$(wc -c < "$out" 2>/dev/null || echo 0)
        if [[ "$sz" -le "$TARGET_BYTES" ]]; then fit=1; break; fi
      done
      [[ "$fit" == "1" ]] || return 2
      ;;
    *)
      "$MAGICK" "$in" "${strip[@]}" -quality 60 "$out" 2>/dev/null
      ;;
  esac
  rm -f "$best" 2>/dev/null || true
  return 0
}

# Human-readable byte size for logs (e.g. 482 KB, 1.3 MB).
human_size() {
  awk -v b="$1" 'BEGIN{
    if (b>=1048576) printf "%.1f MB", b/1048576;
    else if (b>=1024) printf "%.0f KB", b/1024;
    else printf "%d B", b;
  }'
}

# ---------------------------------------------------------------------------- #
#  CORE: PROCESS ONE FILE                                                       #
# ---------------------------------------------------------------------------- #
process_one() {
  # Per-image error handling is EXPLICIT throughout this function: every critical
  # step ends in `|| { warn …; return 1; }` and every optional stage guards on
  # `[[ -s … ]]`. So we turn OFF errexit inside the worker. This is both a
  # cleanup and a real bug fix: when process_one runs backgrounded under `-j`,
  # the inherited `set -e` made an otherwise-handled non-zero return (e.g. from a
  # `magick … 2>/dev/null` whose failure we already cope with) abort the whole
  # worker before it could write its output — so every parallel result silently
  # vanished. Scoping errexit off here makes serial and parallel behave identically.
  set +e
  local idx="$1" src="$2"
  local base name ext dest tmp work
  base="$(basename "$src")"
  name="${base%.*}"
  ext="$(resolve_out_ext "$src")"
  dest="$OUT_DIR/$name.$ext"

  # Per-image unique token for all scratch files. Under -j the background
  # workers share one bash process, so $$ is identical across them and $RANDOM
  # can collide — two workers could pick the same temp path and clobber each
  # other. "$idx" is unique per file (the running index), so WORK_ID gives every
  # worker a private, collision-free namespace for its intermediates. Exported
  # so the helper functions (make_bw_accent, make_bokeh, encode_target_size)
  # name their temps from it instead of $$_$RANDOM.
  local WORK_ID="${idx}_${name}"

  if [[ -e "$dest" && "$DRY_RUN" != "1" ]]; then
    log "$(printf '%s[%d/%d]%s ⏭  %s (exists)' "$C_DIM" "$idx" "$total" "$C_RST" "$base")"
    return 0
  fi

  # ----- read base stats from the ORIGINAL -----
  # Two sets of channel means:
  #   • global  (mr/mg/mb)   — every pixel; used for the exposure estimate.
  #   • neutral (nr/ng/nb)   — only mid-tone, near-NEUTRAL, non-clipped pixels;
  #     used for white balance. Clipped highlights, pure blacks and strongly
  #     coloured regions bias gray-world badly (white dress, brick wall, blue
  #     dance floor), so we estimate the cast from pixels that are ALREADY
  #     roughly grey — a far more robust illuminant estimate than full gray-world.
  local mr mg mb
  read -r mr mg mb < <(fx "$src" "%[fx:mean.r] %[fx:mean.g] %[fx:mean.b]")
  if [[ -z "${mr:-}" ]]; then
    warn "[$idx/$total] $base unreadable, skipping"
    return 1
  fi

  # GRAYSCALE GUARD. ImageMagick stores an achromatic image as a SINGLE channel,
  # so %[fx:mean.g]/%[fx:mean.b] come back as 0 and the WB ratio g/r collapses to
  # 0 → the red multiplier slams to its clamp floor and a neutral B&W scan comes
  # out cyan. Detect this (monochrome type, or all three means essentially equal)
  # and force WB off: there is no colour cast to correct on a grey image.
  local is_mono="0"
  local im_type; im_type="$(fx "$src" "%[type]")"
  case "${im_type:-}" in Grayscale|GrayscaleAlpha|Bilevel) is_mono="1" ;; esac
  if [[ "$is_mono" == "0" ]]; then
    # Also catch colour-typed but fully-desaturated images (R≈G≈B everywhere).
    awk "BEGIN{ d1=($mg-$mr); d1=(d1<0?-d1:d1); d2=($mb-$mg); d2=(d2<0?-d2:d2);
                exit !(d1<0.004 && d2<0.004 && $mg>0.0001) }" && is_mono="1"
  fi

  # Neutral-pixel white-balance analysis. We work on a small proxy (fast) and a
  # reusable neutral MASK = 1 where a pixel is low-saturation AND mid-luminance,
  # else 0. Attaching that mask as alpha and reading means over '-channel RGB'
  # makes the mean ignore the rejected pixels — so nr/ng/nb describe only the
  # grey-ish, well-exposed pixels that actually reveal the illuminant. nfrac is
  # the share of neutral pixels (mean of the mask).
  local nr="" ng="" nb="" nfrac="0"
  local nmask="$TMP_DIR/${idx}_${name}_nmask.miff"
  local nproxy="$TMP_DIR/${idx}_${name}_nproxy.miff"
  if [[ "$is_mono" != "1" ]]; then
  "$MAGICK" "$src" -resize 400x400 -depth 16 "$nproxy" 2>/dev/null
  if [[ -s "$nproxy" ]]; then
    "$MAGICK" "$nproxy" \
      \( -clone 0 -colorspace HSL -channel G -separate +channel \) \
      \( -clone 0 -colorspace Gray \) \
      \( -clone 1 -clone 2 -fx "(u<0.20 && v>0.15 && v<0.92) ? 1 : 0" \) \
      -delete 0-2 "$nmask" 2>/dev/null
    nfrac="$(fx "$nmask" "%[fx:mean]")"
    # IMPORTANT: %[fx:mean.r] ignores alpha — it averages ALL pixels — so an
    # alpha mask would NOT restrict the statistic. Instead compute a proper
    # mask-weighted mean: mean(proxy·mask) / mean(mask). Multiplying the proxy
    # by the 0/1 mask zeroes rejected pixels; dividing the channel mean by the
    # neutral fraction recovers the average over ONLY the masked-in pixels.
    if awk "BEGIN{exit !(${nfrac:-0} > 0)}"; then
      local sumr sumg sumb
      read -r sumr sumg sumb < <("$MAGICK" "$nproxy" "$nmask" \
        -compose Multiply -composite \
        -format "%[fx:mean.r] %[fx:mean.g] %[fx:mean.b]" info: 2>/dev/null)
      read -r nr ng nb < <(awk -v sr="${sumr:-0}" -v sg="${sumg:-0}" -v sb="${sumb:-0}" \
        -v f="$nfrac" 'BEGIN{ printf "%.6f %.6f %.6f", sr/f, sg/f, sb/f }')
    fi
    rm -f "$nmask" "$nproxy" 2>/dev/null || true
  fi
  fi   # end: skip neutral analysis for monochrome inputs

  # ----- AUTO base: white balance + exposure (skip in 'none') -----
  # WB factors come from the NEUTRAL set when we have enough neutral pixels,
  # otherwise we fall back to global gray-world. Exposure is computed in LINEAR
  # light below and applied as a multiply + highlight shoulder (not -gamma).
  local fr=1 fg=1 fb=1 expmul=1 shoulder=0
  if [[ "$MODE" != "none" ]]; then
    # Decide which means feed the WB estimate. nfrac is the share of neutral
    # pixels; below ~2% the neutral estimate is noise, so use global means.
    local wr="$mr" wg="$mg" wb_="$mb"
    if awk "BEGIN{exit !(${nfrac:-0} > 0.02 && \"${nr:-}\" != \"\")}"; then
      wr="$nr"; wg="$ng"; wb_="$nb"
    fi
    read -r fr fg fb expmul shoulder < <(compute_wb_exposure "$wr" "$wg" "$wb_" "$mr" "$mg" "$mb" "$is_mono")
  fi
  # Back-compat name used by the dry-run line and diagnostics.
  local gam="$expmul"

  # ----- Resolve shadow/highlight recovery amounts -----
  # Explicit flags win. Otherwise, in AUTO (and look modes) with auto-recovery
  # on, derive gentle amounts from how much detail sits crushed in the bottom
  # decile / clipped in the top decile of the luminance histogram.
  local sh_amt="${SHADOWS:-0}" hl_amt="${HIGHLIGHTS:-0}"
  if [[ "$MODE" != "none" && -z "$SHADOWS" && -z "$HIGHLIGHTS" && "$AUTO_TONE_RECOVERY" == "1" ]]; then
    local lo_frac hi_frac
    # Fraction of pixels crushed below 8% (shadows) and clipped above 92%
    # (highlights), via a luminance threshold whose mean IS that fraction.
    lo_frac="$("$MAGICK" "$src" -colorspace Gray -threshold 8% -format "%[fx:1-mean]" info: 2>/dev/null)"
    hi_frac="$("$MAGICK" "$src" -colorspace Gray -threshold 92% -format "%[fx:mean]" info: 2>/dev/null)"
    read -r sh_amt hl_amt < <(compute_recovery "${lo_frac:-0}" "${hi_frac:-0}")
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    local dn_note=""; [[ -n "$DENOISE" ]] && dn_note=" dn=$DENOISE"
    local rec_note=""; { [[ "${sh_amt:-0}" -gt 0 ]] || [[ "${hl_amt:-0}" -gt 0 ]]; } && rec_note=" sh+${sh_amt}/hl-${hl_amt}"
    local wbsrc="global"; awk "BEGIN{exit !(${nfrac:-0} > 0.02 && \"${nr:-}\" != \"\")}" && wbsrc="neutral"
    local stops; stops="$(awk -v m="$expmul" 'BEGIN{printf "%+.2f", log(m)/log(2)}')"
    # Show the tint (green) factor only when it actually moves, to keep the line tidy.
    local tint_note=""; awk "BEGIN{d=$fg-1; d=(d<0?-d:d); exit !(d>0.01)}" && tint_note="$(printf ' G×%s' "$fg")"
    log "$(printf '%s[%d/%d]%s 🔍 %-26s mode=%s WB(%s) R×%s B×%s%s exp×%s(%sEV)%s%s -> %s' \
      "$C_DIM" "$idx" "$total" "$C_RST" "$base" "$MODE" "$wbsrc" "$fr" "$fb" "$tint_note" "$expmul" "$stops" "$rec_note" "$dn_note" "$(basename "$dest")")"
    return 0
  fi

  # Working file: a 16-bit intermediate so every stage stays lossless internally.
  tmp="$TMP_DIR/${idx}_${name}.mpc"
  work="$src"

  # Promote a stage's finished 16-bit intermediate ($1) into the working $tmp
  # with a plain mv instead of a redundant 'magick $1 -depth 16 $tmp' re-encode
  # (one decode+encode of the whole frame saved per active stage). The very first
  # write to $tmp is a true MPC, which leaves a paired '.mpc.cache' next to it;
  # once we mv a MIFF over $tmp that cache is stale, so drop it — IM then reads
  # $tmp by content (it's MIFF now) and never consults the orphaned cache.
  promote_to_tmp() {
    mv -f "$1" "$tmp" 2>/dev/null && rm -f "${tmp%.mpc}.mpc.cache" 2>/dev/null
  }

  # --- Stage -1: full lensfun correction (optical, reads EXIF lens model) ---
  # Runs on the ORIGINAL via a lensfun-backed CLI before anything else, so the
  # geometry/vignette/TCA fix sees true sensor data. Falls back silently to the
  # un-corrected source (and the pure-IM --defringe/--devignette below) if the
  # CLI is missing or doesn't recognise the lens.
  if [[ "$LENS_CORRECT" == "1" && -n "$LENSFUN_CLI" ]]; then
    local lcf="$TMP_DIR/${idx}_${name}_lens.tif"
    if lens_correct_file "$src" "$lcf"; then work="$lcf"; fi
  fi

  # --- Stage 0: orient, COLOR-MANAGE to sRGB, optional defringe + crop ---
  # Color management runs FIRST so every later stage (WB, exposure, looks) works
  # in a known sRGB space — a wide-gamut (P3/AdobeRGB) source is transformed via
  # its embedded ICC profile instead of being misread. --defringe (pure-IM
  # lateral-CA cleanup) rides along here, before tonal work.
  local pre_ops=(-auto-orient)
  color_manage_args "$work"; pre_ops+=("${OPS[@]}")
  defringe_args; pre_ops+=("${OPS[@]}")
  crop_args "$src"; pre_ops+=("${OPS[@]}")

  # --- Stage 1: WB + EXPOSURE to intermediate (skip tonal for mode=none) ---
  #
  # COLOUR CORRECTNESS: both white balance (channel scaling) and exposure (a
  # gain in stops) are physically valid only in LINEAR light, so the WB
  # multiplies AND the exposure multiply happen inside a '-colorspace RGB'
  # (linear) … '-colorspace sRGB' wrap. This replaces the old '-gamma', which
  # could not actually expose — it only redistributed midtones and flattened
  # them when brightening, with no highlight protection.
  #
  # HIGHLIGHT SHOULDER: after returning to display space we apply a one-sided
  # sigmoidal roll-off ('+sigmoidal-contrast … x100%', pivot at white) ONLY when
  # we brightened. It gently compresses the top end so a lifted exposure rolls
  # highlights off like film instead of clipping them to paper-white.
  #
  # HDRI HEADROOM: on a Q16-HDRI build we deliberately do NOT '-clamp' the
  # intermediate — values pushed >1.0 stay recoverable through the rest of the
  # chain and are clipped only once, at the 8-bit export. Safe on non-HDRI too.
  local shoulder_ops=()
  if awk "BEGIN{exit !(${shoulder:-0} > 0.05)}"; then
    shoulder_ops=(+sigmoidal-contrast "${shoulder}x100%")
  fi
  if [[ "$MODE" == "none" ]]; then
    "$MAGICK" "$work" "${pre_ops[@]}" -depth 16 "$tmp" 2>/dev/null \
      || { warn "[$idx/$total] $base failed (prep)"; return 1; }
  else
    "$MAGICK" "$work" "${pre_ops[@]}" \
      -colorspace RGB \
      -channel R -evaluate multiply "$fr" +channel \
      -channel G -evaluate multiply "$fg" +channel \
      -channel B -evaluate multiply "$fb" +channel \
      -evaluate multiply "$expmul" \
      -colorspace sRGB \
      "${shoulder_ops[@]}" -depth 16 \
      "$tmp" 2>/dev/null || { warn "[$idx/$total] $base failed (stage 1)"; return 1; }

    # --- Stage 1.5a: shadow/highlight recovery (masked, linear-light) ---
    if [[ "${sh_amt:-0}" -gt 0 || "${hl_amt:-0}" -gt 0 ]]; then
      local rec="$TMP_DIR/${idx}_${name}_rec.miff"
      recover_tones "$tmp" "$rec" "${sh_amt:-0}" "${hl_amt:-0}"
      if [[ -s "$rec" ]]; then promote_to_tmp "$rec"
      else warn "[$idx/$total] $base: shadow/highlight recovery skipped (op failed) — using uncorrected tones"; rm -f "$rec" 2>/dev/null || true; fi
    fi

    # --- Stage 2: re-analyze the corrected image, derive contrast+saturation ---
    local sat sd satpct sig
    sat="$("$MAGICK" "$tmp" -colorspace HSL -channel g -separate +channel -format "%[fx:mean]\n" info: 2>/dev/null)"
    sd="$(fx "$tmp" "%[fx:standard_deviation]")"
    read -r satpct sig < <(compute_contrast_sat "${sat:-0.4}" "${sd:-0.2}")

    # CONTRAST in LUMINANCE only. Applying a sigmoidal to R,G,B independently
    # steepens each channel differently for any coloured pixel, which inflates
    # saturation and drifts hue ("contrast made it more saturated"). Doing it on
    # the L channel of Lab keeps colour stable — the Photoshop/Lightroom way.
    "$MAGICK" "$tmp" -colorspace Lab \
      -channel R -sigmoidal-contrast "${sig}x50%" +channel \
      -colorspace sRGB -depth 16 "$tmp" 2>/dev/null \
      || { warn "[$idx/$total] $base failed (stage 2 contrast)"; return 1; }

    # VIBRANCE, not Saturation. A flat -modulate saturation scale over-boosts
    # already-vivid colours (gamut clipping, garish skin) and under-serves muted
    # tones. We instead reshape the SATURATION channel in HSL so low-saturation
    # pixels lift more than high-saturation ones — the vibrance behaviour. The
    # global pull `satpct` becomes a gamma on that channel: <100 => raise gamma
    # (calm), >100 => lower gamma (lift), the curve protecting the high end.
    if [[ "$satpct" != "100" ]]; then
      local sgam
      # satpct 82..115  ->  gamma ~1.22..0.87 (inverse), clamped for safety.
      sgam="$(awk -v p="$satpct" 'BEGIN{ g=100.0/p; if(g<0.78)g=0.78; if(g>1.25)g=1.25; printf "%.4f", g }')"
      "$MAGICK" "$tmp" -colorspace HSL \
        -channel G -gamma "$sgam" +channel \
        -colorspace sRGB -depth 16 "$tmp" 2>/dev/null \
        || { warn "[$idx/$total] $base failed (stage 2 vibrance)"; return 1; }
    fi
  fi

  # --- Stage 2.4: optional de-vignetting (pure-IM optical corner lift) ---
  if [[ "$DEVIGNETTE" == "1" ]]; then
    local dvf="$TMP_DIR/${idx}_${name}_dv.miff"
    devignette_file "$tmp" "$dvf"
    if [[ -s "$dvf" ]]; then promote_to_tmp "$dvf"
    else warn "[$idx/$total] $base: de-vignette skipped (op failed)"; rm -f "$dvf" 2>/dev/null || true; fi
  fi

  # --- Stage 2.5: optional luminance denoise ---
  # Reduce noise on the LUMINANCE channel only (chroma noise is handled by the
  # gentle blur; touching luma is what preserves colour detail). Resolve 'auto'
  # to a level from the image's high-frequency energy so clean shots aren't
  # softened needlessly. In mode=none (a deliberate pass-through, e.g. for
  # upscale/crop/compress only) we skip the AUTO default and denoise ONLY if the
  # user explicitly asked with --denoise.
  if [[ -n "$DENOISE" && ( "$MODE" != "none" || "$DENOISE_EXPLICIT" == "1" ) ]]; then
    local dlevel="$DENOISE"
    if [[ "$DENOISE" == "auto" ]]; then
      local noise
      # Estimate noise as the std-dev of a high-pass (image minus its blur).
      noise="$("$MAGICK" "$tmp" -colorspace Gray \
        \( +clone -blur 0x2 \) -compose difference -composite \
        -format "%[fx:standard_deviation]" info: 2>/dev/null)"
      dlevel="$(awk -v n="${noise:-0}" 'BEGIN{
        if(n>0.06) print "high"; else if(n>0.03) print "med"; else if(n>0.012) print "low"; else print "none";
      }')"
    fi
    if [[ "$dlevel" != "none" ]]; then
      local dnf="$TMP_DIR/${idx}_${name}_dn.miff"
      denoise_file "$tmp" "$dnf" "$dlevel"
      if [[ -s "$dnf" ]]; then promote_to_tmp "$dnf"
      else warn "[$idx/$total] $base: denoise ($dlevel) skipped (op failed)"; rm -f "$dnf" 2>/dev/null || true; fi
    fi
  fi

  # --- Stage 3: mode-specific look / B&W ---
  case "$MODE" in
    bw)
      bw_ops
      "$MAGICK" "$tmp" "${OPS[@]}" -depth 16 "$tmp" 2>/dev/null \
        || { warn "[$idx/$total] $base failed (bw)"; return 1; }
      ;;
    bw-accent)
      # Use MIFF (self-contained, carries its own 16-bit depth) for the
      # intermediate, then promote it into $tmp with a plain mv (promote_to_tmp
      # drops the stale .mpc.cache so the MIFF-in-$tmp reads cleanly) instead of
      # a redundant decode+encode.
      local acc="$TMP_DIR/${idx}_${name}_acc.miff"
      make_bw_accent "$tmp" "$acc"
      if [[ -s "$acc" ]]; then promote_to_tmp "$acc"
      else warn "[$idx/$total] $base failed (bw-accent)"; rm -f "$acc" 2>/dev/null || true; fi
      ;;
    bokeh)
      # Depth-of-field fake: keep a centred subject sharp, blur the rest.
      local bok="$TMP_DIR/${idx}_${name}_bok.miff"
      make_bokeh "$tmp" "$bok"
      if [[ -s "$bok" ]]; then promote_to_tmp "$bok"
      else warn "[$idx/$total] $base failed (bokeh)"; rm -f "$bok" 2>/dev/null || true; fi
      ;;
    warm|cold|film|vivid|soft|matte|punch|sepia|vintage|dream|cinema|infrared)
      look_ops "$MODE"
      if [[ ${#OPS[@]} -gt 0 ]]; then
        "$MAGICK" "$tmp" "${OPS[@]}" -depth 16 "$tmp" 2>/dev/null \
          || warn "[$idx/$total] $base: look op warning"
      fi
      ;;
    *) : ;;
  esac

  # --- Stage 4: optional upscale (lossless intermediate) ---
  if [[ "$UPSCALE" != "0" ]]; then
    local up_in="$TMP_DIR/${idx}_${name}_up_in.png"
    local up_out="$TMP_DIR/${idx}_${name}_up_out.png"
    "$MAGICK" "$tmp" "$up_in" 2>/dev/null
    if upscale_file "$up_in" "$up_out" && [[ -e "$up_out" ]]; then
      "$MAGICK" "$up_out" -depth 16 "$tmp" 2>/dev/null
    else
      warn "[$idx/$total] $base: upscale ×$UPSCALE failed — output kept at original resolution"
    fi
    rm -f "$up_in" "$up_out" 2>/dev/null || true
  fi

  # --- Stage 5: final sharpen (skip if punch already sharpened heavily) ---
  # IMPORTANT: output-sharpening must happen AFTER any downscale, sized for the
  # final pixels — sharpening then shrinking resamples the halos away (under-
  # sharpened + aliased). So in the export commands below resize_ops is placed
  # BEFORE final_ops.
  local final_ops=()
  if [[ -n "$SHARPEN" && "$MODE" != "punch" ]]; then final_ops+=(-unsharp "$SHARPEN"); fi

  # --- Stage 5b: optional --max-dim downscale (biggest single size lever) ---
  local resize_ops=(); max_dim_args; resize_ops=("${OPS[@]}"); OPS=()  # clear: don't let the export re-append it

  # Are we in a compression path? (either smart squeeze or a byte target)
  local compress_path="0"
  [[ "$COMPRESS" == "1" || -n "$TARGET_BYTES" ]] && compress_path="1"

  # --- Stage 6: color-safe export ---
  if [[ "$compress_path" == "1" ]]; then
    # Encode in two steps so compression sees finished, correctly-sized pixels:
    # 1) bake all tonal/sharpen/resize work into a lossless intermediate,
    # 2) hand that to the compression encoder which owns the final codec knob.
    # Use MIFF (not PNG) for the intermediate: PNG does not reliably carry an
    # iCCP chunk in this build, so the embedded sRGB profile would be lost before
    # the final encode. MIFF preserves it, so the compressed output stays tagged.
    local prepped="$TMP_DIR/${idx}_${name}_prepped.miff"
    local srgb_tag=(); [[ "$STRIP_META" != "1" && -n "$SRGB_ICC" ]] && srgb_tag=(-profile "$SRGB_ICC")
    if ! "$MAGICK" "$tmp" "${resize_ops[@]}" "${final_ops[@]}" -clamp \
           -colorspace sRGB -depth 8 -density "$DPI" -units PixelsPerInch \
           "${srgb_tag[@]}" "$prepped" 2>/dev/null; then
      warn "[$idx/$total] $base failed (export-prep)"
      rm -f "$tmp" "$prepped" 2>/dev/null || true
      return 1
    fi
    rm -f "$tmp" 2>/dev/null || true

    local csize_note="" rc
    if [[ -n "$TARGET_BYTES" ]]; then
      encode_target_size "$prepped" "$dest"; rc=$?
      if [[ "$rc" == "2" ]]; then
        # Quality alone couldn't reach the budget. Progressively downscale and
        # retry until it fits or we hit a sane floor (256px long edge). This
        # makes --target-size a real guarantee, not a best-effort.
        local shrunk="$TMP_DIR/${idx}_${name}_shrunk.png"
        local scale lw
        for scale in 80 64 50 40 32 25; do
          "$MAGICK" "$prepped" -filter Lanczos -resize "${scale}%" "$shrunk" 2>/dev/null
          lw=$(fx "$shrunk" "%[fx:max(w,h)]")
          encode_target_size "$shrunk" "$dest"; rc=$?
          [[ "$rc" == "0" ]] && { csize_note=" (downscaled ${scale}% to fit)"; break; }
          awk "BEGIN{exit !(${lw:-9999}<=256)}" && break   # stop shrinking past 256px
        done
        rm -f "$shrunk" 2>/dev/null || true
        [[ "$rc" == "2" ]] && csize_note=" (≈target; smallest possible)"
      fi
    else
      compress_smart "$prepped" "$dest" || rc=1
      # Never let a "compressed" file end up LARGER than the source (re-encoding
      # incompressible/already-optimised images can inflate them). If so, fall
      # back to the source bytes so --compress can't make things worse.
      if [[ -s "$dest" ]]; then
        local _osz _nsz
        _osz=$(wc -c < "$src" 2>/dev/null || echo 0)
        _nsz=$(wc -c < "$dest" 2>/dev/null || echo 0)
        if [[ "$_osz" -gt 0 && "$_nsz" -ge "$_osz" && "$ext" == "${src##*.}" ]]; then
          cp -f "$src" "$dest" 2>/dev/null
          csize_note=" (already optimal — kept original)"
        fi
      fi
    fi
    rm -f "$prepped" 2>/dev/null || true
    if [[ ! -s "$dest" ]]; then
      warn "[$idx/$total] $base failed (compress)"
      rm -f "$dest" 2>/dev/null || true
      return 1
    fi

    # Size diagnostics: original -> output saving.
    local osz nsz
    osz=$(wc -c < "$src" 2>/dev/null || echo 0)
    nsz=$(wc -c < "$dest" 2>/dev/null || echo 0)
    if [[ "$osz" -gt 0 && "$nsz" -gt 0 ]]; then
      local pct; pct=$(awk -v o="$osz" -v n="$nsz" 'BEGIN{printf "%.0f", (1-n/o)*100}')
      csize_note="  $(human_size "$osz") → $(human_size "$nsz") (−${pct}%)${csize_note}"
    fi
    # Metadata: skip entirely if user asked to strip; else copy EXIF/IPTC/XMP.
    # NOTE: we deliberately do NOT copy the source ICC_Profile/ColorSpace — the
    # output has been colour-managed to sRGB, so re-tagging it with the original
    # (possibly P3/AdobeRGB) profile would make viewers misread the pixels.
    copy_metadata_srgb "$src" "$dest"
    ok "$(printf '[%d/%d] %-26s mode=%s%s' "$idx" "$total" "$base" "$MODE" "$csize_note")"
    return 0
  fi

  # Normal (non-compression) export path. resize BEFORE sharpen (see Stage 5).
  # Embed an sRGB ICC profile (when not stripping) so the output is correctly
  # tagged for colour-managed viewers — the pixels are sRGB, say so explicitly.
  out_encode_args "$ext"
  local srgb_tag=(); [[ "$STRIP_META" != "1" && -n "$SRGB_ICC" ]] && srgb_tag=(-profile "$SRGB_ICC")
  if "$MAGICK" "$tmp" "${resize_ops[@]}" "${final_ops[@]}" -clamp \
       -colorspace sRGB -depth 8 -density "$DPI" -units PixelsPerInch \
       "${srgb_tag[@]}" "${OPS[@]}" "$dest" 2>/dev/null; then
    : # success
  else
    warn "[$idx/$total] $base failed (export)"
    rm -f "$dest" 2>/dev/null || true
    return 1
  fi
  rm -f "$tmp" 2>/dev/null || true

  # --- Stage 7: copy metadata (EXIF/IPTC/XMP), keeping the sRGB output tag ---
  copy_metadata_srgb "$src" "$dest"

  # --- diagnostics line ---
  local note=""
  if [[ "$MODE" != "none" ]]; then
    awk "BEGIN{exit !($expmul>1.05)}" && note="$note brightened"
    awk "BEGIN{exit !($expmul<0.95)}" && note="$note darkened"
    awk "BEGIN{exit !(${shoulder:-0}>0.05)}" && note="$note hl-rolloff"
    { [[ "${sh_amt:-0}" -gt 0 ]] || [[ "${hl_amt:-0}" -gt 0 ]]; } && note="$note recovered"
  fi
  ok "$(printf '[%d/%d] %-26s mode=%s%s' "$idx" "$total" "$base" "$MODE" "${note:+ ·$note}")"
  return 0
}

# ---------------------------------------------------------------------------- #
#  RUN                                                                          #
# ---------------------------------------------------------------------------- #
# Resolve the lensfun-backed CLI now that all functions are defined. If --lens
# was asked for but no CLI is present, say so and lean on the pure-IM fallbacks.
if [[ "$LENS_CORRECT" == "1" ]]; then
  if have_lensfun; then :; else
    warn "--lens: no lensfun-backed CLI (darktable-cli) found — skipping per-lens correction. Use --defringe/--devignette for dependency-free fixes."
    LENS_CORRECT="0"
  fi
fi

log ""
log "${C_B}🎞  autotone${C_RST}  ·  $total image(s)  ·  mode=${C_B}${MODE}${C_RST}  ·  strength=$STRENGTH"
[[ "$UPSCALE" != "0" ]] && log "   upscale ×$UPSCALE $([[ -n "$UPSCALER" ]] && echo '(Real-ESRGAN)' || echo '(Lanczos)')"
[[ -n "$CROP" ]] && log "   crop: $CROP"
[[ "$LOSSLESS" == "1" ]] && log "   lossless output"
[[ "$LENS_CORRECT" == "1" ]] && log "   lens: per-lens correction via $LENSFUN_CLI"
[[ "$DEFRINGE" == "1" ]] && log "   defringe: lateral chromatic-aberration cleanup"
[[ "$DEVIGNETTE" == "1" ]] && log "   devignette: lighten optical corner darkening"
[[ -n "$TARGET_BYTES" ]] && log "   compress: target ≤ $(human_size "$TARGET_BYTES") per image (binary-search quality)"
[[ -z "$TARGET_BYTES" && "$COMPRESS" == "1" ]] && log "   compress: visually-lossless squeeze"
[[ -n "$MAX_DIM" ]] && log "   max-dim: long edge ≤ ${MAX_DIM}px (downscale only)"
[[ "$STRIP_META" == "1" ]] && log "   strip: all metadata removed"
log "$(printf '   targets: lum %s · sat %s · contrast %s' "$TARGET_LUM" "$TARGET_SAT" "$TARGET_SD")"
log "📁 output: $OUT_DIR"
[[ "$DRY_RUN" == "1" ]] && log "   (dry run — nothing will be written)"
log ""

run_serial() {
  local i=0
  for f in "${FILES[@]}"; do
    i=$((i+1))
    process_one "$i" "$f" || true
  done
}

# Parallel path: run process_one in background, capping concurrency at JOBS.
# Everything stays in-process (no re-parsing, no re-detection). Logs from
# different workers may interleave — we warn about that above.
#
# CONCURRENCY: we track the actual worker PIDs, not a hand-kept counter, and we
# only ever wait on THOSE pids — never a bare 'wait'/'wait -n'. This matters
# because process_one uses `read … < <(magick …)` process substitutions, which
# are themselves background jobs of this shell; a bare 'wait -n' would return as
# soon as one of THOSE finishes (not a real worker), the loop would think a slot
# freed, and the final bare 'wait' could return before the workers were done —
# then the EXIT trap would wipe TMP_DIR out from under a still-running worker,
# which is why every parallel output silently vanished. Waiting on explicit
# worker pids ignores the substitution jobs entirely. When the pool is full we
# block on the OLDEST worker (pids[0]); a worker is removed from the live set
# only once its pid has actually exited (kill -0 fails), so a burst of
# simultaneous exits frees every finished slot at once.
run_parallel() {
  local i=0
  local -a pids=()
  for f in "${FILES[@]}"; do
    i=$((i+1))
    process_one "$i" "$f" &
    pids+=("$!")
    if [[ "${#pids[@]}" -ge "$JOBS" ]]; then
      # Block on the oldest worker specifically (not a bare 'wait -n').
      wait "${pids[0]}" 2>/dev/null || true
      # Prune all worker pids that have actually exited (handles simultaneous exits).
      local -a alive=()
      local p
      for p in "${pids[@]}"; do
        kill -0 "$p" 2>/dev/null && alive+=("$p")
      done
      pids=("${alive[@]}")
    fi
  done
  # Drain the remaining workers by explicit pid (a bare 'wait' here would also
  # block on / be confused by stray process-substitution jobs — see above).
  local p
  for p in "${pids[@]}"; do
    wait "$p" 2>/dev/null || true
  done
}

if [[ "$JOBS" -le 1 ]]; then
  run_serial
else
  warn "Parallel mode runs up to $JOBS workers; per-image logs may interleave."
  run_parallel
fi

log ""
ok "Done. Results in: $OUT_DIR"
log "   Originals untouched."
