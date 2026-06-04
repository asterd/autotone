// autotone GUI — Rust bridge (interactive editor model).
//
// MODEL: the front-end keeps an ordered HISTORY of edit steps for the single
// open image. This bridge renders that history by translating each step into
// ImageMagick ops and applying the whole stack in ONE magick invocation —
// either on a small PROXY (live preview) or on the FULL-RES image (export).
// Undo/redo is just rendering a shorter prefix of the stack, so it is always
// reversible and the original file is never modified.
//
// The one special step is `autotune`, which shells out to autotone.sh (the
// batch script stays usable and is the source of truth for the auto correction).
// Everything else (crop, adjustments, looks, B&W) is plain magick here so it can
// be live and composable — by design, an interactive editor can't route every
// keystroke through a fire-and-forget batch script.

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use std::path::{Path, PathBuf};
use std::process::Command;

use serde::{Deserialize, Serialize};
use tauri::Manager;

// ---------------------------------------------------------------------------
//  Tool discovery
// ---------------------------------------------------------------------------

fn magick_bin() -> Option<String> {
    for b in ["magick", "convert"] {
        if Command::new(b).arg("-version").output().map(|o| o.status.success()).unwrap_or(false) {
            return Some(b.to_string());
        }
    }
    None
}

fn find_autotone(app: &tauri::AppHandle) -> Option<PathBuf> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Ok(res_dir) = app.path().resource_dir() {
        candidates.push(res_dir.join("autotone.sh"));
    }
    if let Ok(cwd) = std::env::current_dir() {
        candidates.push(cwd.join("autotone.sh"));
        candidates.push(cwd.join("../autotone.sh"));
        candidates.push(cwd.join("../../autotone.sh"));
    }
    candidates.into_iter().find(|p| p.exists())
}

#[derive(Serialize)]
struct EngineStatus {
    magick: Option<String>,
    magick_version: Option<String>,
    autotone: Option<String>,
}

#[tauri::command]
fn engine_status(app: tauri::AppHandle) -> EngineStatus {
    let magick = magick_bin();
    let magick_version = magick.as_ref().and_then(|b| {
        Command::new(b).arg("-version").output().ok().and_then(|o| {
            String::from_utf8_lossy(&o.stdout).lines().next().map(|l| l.to_string())
        })
    });
    let autotone = find_autotone(&app).map(|p| p.to_string_lossy().to_string());
    EngineStatus { magick, magick_version, autotone }
}

// ---------------------------------------------------------------------------
//  Scratch + helpers
// ---------------------------------------------------------------------------

fn scratch_dir() -> PathBuf {
    let d = std::env::temp_dir().join("autotone-gui");
    let _ = std::fs::create_dir_all(&d);
    d
}

fn key_for(src: &str) -> String {
    src.bytes().map(|b| match b {
        b'a'..=b'z' | b'A'..=b'Z' | b'0'..=b'9' => b as char,
        _ => '_',
    }).collect()
}

fn image_dims(magick: &str, src: &str) -> Option<(u32, u32)> {
    let out = Command::new(magick).arg(src).args(["-format", "%w %h", "info:"]).output().ok()?;
    let s = String::from_utf8_lossy(&out.stdout);
    let mut it = s.split_whitespace();
    Some((it.next()?.parse().ok()?, it.next()?.parse().ok()?))
}

/// Build (once) a proxy capped to `max_px` long edge for fast preview work.
fn ensure_proxy(magick: &str, src: &str, max_px: u32) -> Result<PathBuf, String> {
    let proxy = scratch_dir().join(format!("{}_proxy_{}.png", key_for(src), max_px));
    if proxy.exists() {
        return Ok(proxy);
    }
    let ok = Command::new(magick)
        .arg(src).args(["-auto-orient", "-resize"]).arg(format!("{}x{}>", max_px, max_px))
        .arg(&proxy).status().map(|s| s.success()).unwrap_or(false);
    if !ok || !proxy.exists() { return Err(format!("could not build proxy for {src}")); }
    Ok(proxy)
}

/// Full-resolution pixel dimensions of the source (for client-side crop mapping).
#[tauri::command]
fn full_dims(src: String) -> Result<(u32, u32), String> {
    let magick = magick_bin().ok_or("ImageMagick not found")?;
    image_dims(&magick, &src).ok_or_else(|| format!("could not read dims for {src}"))
}

#[tauri::command]
fn make_thumbnail(src: String) -> Result<String, String> {
    let magick = magick_bin().ok_or("ImageMagick not found")?;
    let thumb = scratch_dir().join(format!("{}_thumb.jpg", key_for(&src)));
    if !thumb.exists() {
        let ok = Command::new(&magick).arg(&src)
            .args(["-auto-orient", "-thumbnail", "192x144^", "-gravity", "center",
                   "-extent", "192x144", "-quality", "80"])
            .arg(&thumb).status().map(|s| s.success()).unwrap_or(false);
        if !ok || !thumb.exists() { return Err(format!("thumbnail failed for {src}")); }
    }
    Ok(thumb.to_string_lossy().to_string())
}

// ---------------------------------------------------------------------------
//  Edit step model
// ---------------------------------------------------------------------------

/// One edit operation. The front-end sends an ordered list as JSON. Geometry
/// (crop/rotate/flip) and colour (look/bw/recolor) and composited layers
/// (paint/text) are all steps; live ADJUST is sent separately (applied last).
#[derive(Deserialize, Clone, Debug)]
#[serde(tag = "op")]
enum Step {
    /// Absolute pixel crop in FULL-RES coordinates (scaled to the render size).
    #[serde(rename = "crop")]
    Crop { x: f64, y: f64, w: f64, h: f64 },
    /// Rotate by a multiple of 90° (90/180/270, clockwise).
    #[serde(rename = "rotate")]
    Rotate { degrees: f64 },
    /// Mirror horizontally ("h") or vertically ("v").
    #[serde(rename = "flip")]
    Flip { axis: String },
    /// A creative look (mode name) at a strength.
    #[serde(rename = "look")]
    Look { mode: String, #[serde(default = "one")] strength: f64 },
    /// Black & white with a darkroom filter.
    #[serde(rename = "bw")]
    Bw { #[serde(default)] filter: String },
    /// Recolour: global hue rotation (degrees), or replace pixels near `from`
    /// (hex) with `to` (hex) within `fuzz` percent.
    #[serde(rename = "recolor")]
    Recolor {
        #[serde(default)] hue: f64,              // -180..180 degrees
        #[serde(default)] from: String,          // "#rrggbb" or empty
        #[serde(default)] to: String,            // "#rrggbb" or empty
        #[serde(default = "ten")] fuzz: f64,      // % tolerance for from→to
    },
    /// Composite a layer image (paint or text), stored on disk by the front-end.
    /// `path` is a PNG sized to the full image; we scale it to the render size
    /// and overlay it at `opacity` (0..1).
    #[serde(rename = "layer")]
    Layer { path: String, layer_w: f64, layer_h: f64, #[serde(default = "one")] opacity: f64 },
    /// Erase pixels from the current composited image using an alpha mask.
    #[serde(rename = "erase")]
    Erase { path: String, layer_w: f64, layer_h: f64, #[serde(default = "one")] opacity: f64 },
    /// Bucket flood-fill: from full-res point (x,y), replace the contiguous
    /// region within `fuzz` percent with `color` (hex). Like Photoshop's bucket.
    #[serde(rename = "fill")]
    Fill { x: f64, y: f64, color: String, #[serde(default = "ten")] fuzz: f64 },
}
fn one() -> f64 { 1.0 }
fn ten() -> f64 { 10.0 }

/// Live, persistent adjustment stage — NOT a history step. Applied after all
/// steps so moving a slider re-renders without spawning history entries.
#[derive(Deserialize, Clone, Debug, Default)]
struct Adjust {
    #[serde(default)] exposure: f64,    // stops -2..2
    #[serde(default)] contrast: f64,    // -50..50
    #[serde(default)] saturation: f64,  // -100..100
    #[serde(default)] temperature: f64, // -100..100
    #[serde(default)] shadows: f64,     // 0..100 lift
    #[serde(default)] highlights: f64,  // 0..100 recover
    #[serde(default)] sharpen: f64,     // 0..100
}

/// Append the magick args for one history step. `dims_scale` maps full-res
/// coordinates onto the render size (1.0 for full-res, proxy/full for a proxy).
fn step_args(step: &Step, dims_scale: f64, out: &mut Vec<String>) {
    let mut p = |s: String| out.push(s);
    match step {
        Step::Crop { x, y, w, h } => {
            let (cx, cy, cw, ch) = (
                (x * dims_scale).round() as i64,
                (y * dims_scale).round() as i64,
                ((w * dims_scale).round() as i64).max(1),
                ((h * dims_scale).round() as i64).max(1),
            );
            p("-crop".into());
            p(format!("{}x{}+{}+{}", cw, ch, cx, cy));
            p("+repage".into());
        }
        Step::Rotate { degrees } => {
            // Only right-angle rotations (lossless, no canvas growth surprises).
            let d = ((degrees.round() as i64) % 360 + 360) % 360;
            if d != 0 { p("-rotate".into()); p(format!("{}", d)); }
        }
        Step::Flip { axis } => {
            if axis == "h" { p("-flop".into()); } else if axis == "v" { p("-flip".into()); }
        }
        Step::Recolor { hue, from, to, fuzz } => {
            // Global hue rotation: modulate hue channel (100 = no change → 100+200*(h/180)).
            if *hue != 0.0 {
                let hmod = 100.0 + (hue / 180.0) * 100.0; // -180→0, +180→200
                p("-modulate".into()); p(format!("100,100,{:.1}", hmod));
            }
            // Targeted colour replace: from→to within fuzz%.
            if !from.is_empty() && !to.is_empty() {
                p("-fuzz".into()); p(format!("{:.0}%", fuzz));
                p("-fill".into()); p(to.clone());
                p("-opaque".into()); p(from.clone());
            }
        }
        Step::Look { mode, strength } => {
            let s = *strength;
            match mode.as_str() {
                "warm"   => { p("-channel".into()); p("R".into()); p("-evaluate".into()); p("multiply".into()); p(format!("{:.4}", 1.0+0.06*s)); p("+channel".into());
                              p("-channel".into()); p("B".into()); p("-evaluate".into()); p("multiply".into()); p(format!("{:.4}", 1.0-0.06*s)); p("+channel".into());
                              p("-modulate".into()); p(format!("100,{:.0},100", 100.0+4.0*s)); }
                "cold"   => { p("-channel".into()); p("R".into()); p("-evaluate".into()); p("multiply".into()); p(format!("{:.4}", 1.0-0.05*s)); p("+channel".into());
                              p("-channel".into()); p("B".into()); p("-evaluate".into()); p("multiply".into()); p(format!("{:.4}", 1.0+0.06*s)); p("+channel".into()); }
                "vivid"  => { p("-modulate".into()); p(format!("100,{:.0},100", 100.0+16.0*s));
                              p("-sigmoidal-contrast".into()); p(format!("{:.2}x50%", 2.2*s)); }
                "soft"   => { p("-brightness-contrast".into()); p(format!("0x-{}", (8.0*s) as i32));
                              p("-modulate".into()); p(format!("100,{:.0},100", 100.0-4.0*s)); }
                "matte"  => { p("+level".into()); p(format!("{}%,96%", (8.0*s) as i32));
                              p("-modulate".into()); p(format!("100,{:.0},100", 100.0-8.0*s)); }
                "punch"  => { p("-modulate".into()); p(format!("100,{:.0},100", 100.0+10.0*s));
                              p("-sigmoidal-contrast".into()); p(format!("{:.2}x50%", 2.8*s));
                              p("-unsharp".into()); p("0x1.2+0.8+0.01".into()); }
                "film"   => { p("+level".into()); p(format!("{}%,100%", (6.0*s) as i32));
                              p("-sigmoidal-contrast".into()); p(format!("{:.2}x48%", 2.2*s));
                              p("-modulate".into()); p(format!("100,{:.0},100", 100.0-6.0*s)); }
                "sepia"  => { p("-sepia-tone".into()); p("80%".into()); }
                "cinema" => { p("-channel".into()); p("R".into()); p("-sigmoidal-contrast".into()); p(format!("{:.2}x42%", 1.8*s)); p("+channel".into());
                              p("-channel".into()); p("B".into()); p("-sigmoidal-contrast".into()); p(format!("{:.2}x58%", 1.8*s)); p("+channel".into());
                              p("-modulate".into()); p(format!("100,{:.0},100", 100.0+6.0*s)); }
                _ => {}
            }
        }
        Step::Bw { filter } => {
            let (wr, wg, wb) = match filter.as_str() {
                "portrait"  => (0.55, 0.33, 0.12),
                "landscape" => (0.22, 0.62, 0.16),
                "red"       => (0.72, 0.24, 0.04),
                "infrared"  => (0.18, 0.74, 0.08),
                _           => (0.30, 0.59, 0.11),
            };
            // Mix to neutral grey via the 3-identical-rows matrix, then a gentle
            // darkroom sigmoidal. We drop any stale ICC profile (+profile icc)
            // before writing so a grayscale-looking PNG isn't tagged with an RGB
            // profile (which makes IM warn "RGB not permitted on grayscale PNG").
            p("-color-matrix".into());
            p(format!("{} {} {}  {} {} {}  {} {} {}", wr, wg, wb, wr, wg, wb, wr, wg, wb));
            p("+profile".into()); p("icc".into());
            p("-colorspace".into()); p("sRGB".into());
            p("-sigmoidal-contrast".into()); p("2.5x50%".into());
        }
        Step::Layer { path, layer_w, layer_h, opacity } => {
            // Composite a paint/text layer, scaled to the current render size and
            // applied at `opacity` (we pre-multiply the layer's alpha by opacity
            // so a partial-opacity stroke blends correctly over the image).
            let lw = (*layer_w * dims_scale).round().max(1.0) as i64;
            let lh = (*layer_h * dims_scale).round().max(1.0) as i64;
            let op = opacity.clamp(0.0, 1.0);
            p("(".into());
            p(path.clone());
            p("-resize".into()); p(format!("{}x{}!", lw, lh));
            if op < 1.0 {
                // Scale the alpha channel by `op`.
                p("-channel".into()); p("A".into());
                p("-evaluate".into()); p("multiply".into()); p(format!("{:.3}", op));
                p("+channel".into());
            }
            p(")".into());
            p("-compose".into()); p("over".into()); p("-composite".into());
        }
        Step::Erase { path, layer_w, layer_h, opacity } => {
            let lw = (*layer_w * dims_scale).round().max(1.0) as i64;
            let lh = (*layer_h * dims_scale).round().max(1.0) as i64;
            let op = opacity.clamp(0.0, 1.0);
            p("-alpha".into()); p("set".into());
            p("(".into());
            p(path.clone());
            p("-resize".into()); p(format!("{}x{}!", lw, lh));
            if op < 1.0 {
                p("-channel".into()); p("A".into());
                p("-evaluate".into()); p("multiply".into()); p(format!("{:.3}", op));
                p("+channel".into());
            }
            p(")".into());
            p("-compose".into()); p("DstOut".into()); p("-composite".into());
        }
        Step::Fill { x, y, color, fuzz } => {
            let px = (x * dims_scale).round().max(0.0) as i64;
            let py = (y * dims_scale).round().max(0.0) as i64;
            p("-fuzz".into()); p(format!("{:.0}%", fuzz));
            p("-fill".into()); p(color.clone());
            p("-draw".into()); p(format!("color {},{} floodfill", px, py));
        }
    }
}

/// Append the live ADJUST stage (applied once, after all steps).
fn adjust_args(a: &Adjust, out: &mut Vec<String>) {
    let mut p = |s: String| out.push(s);
    // Exposure in stops → linear-light multiply.
    if a.exposure != 0.0 {
        let mul = 2f64.powf(a.exposure);
        p("-colorspace".into()); p("RGB".into());
        p("-evaluate".into()); p("multiply".into()); p(format!("{:.4}", mul));
        p("-colorspace".into()); p("sRGB".into());
    }
    // Shadows lift / highlights recover via a gentle level on the dark/bright ends.
    if a.shadows != 0.0 {
        let lift = (a.shadows / 100.0 * 18.0).clamp(0.0, 18.0); // up to +18% black point lift
        p("+level".into()); p(format!("{:.1}%,100%", lift));
    }
    if a.highlights != 0.0 {
        let pull = (a.highlights / 100.0 * 12.0).clamp(0.0, 12.0);
        p("-level".into()); p(format!("0%,{:.1}%", 100.0 - pull));
    }
    // Temperature.
    if a.temperature != 0.0 {
        let t = a.temperature / 100.0;
        p("-channel".into()); p("R".into()); p("-evaluate".into()); p("multiply".into()); p(format!("{:.4}", 1.0 + 0.18 * t)); p("+channel".into());
        p("-channel".into()); p("B".into()); p("-evaluate".into()); p("multiply".into()); p(format!("{:.4}", 1.0 - 0.18 * t)); p("+channel".into());
    }
    // Contrast on Lab L (no hue drift).
    if a.contrast != 0.0 {
        let sig = (a.contrast.abs() / 50.0 * 5.0).clamp(0.1, 6.0);
        p("-colorspace".into()); p("Lab".into()); p("-channel".into()); p("R".into());
        if a.contrast > 0.0 { p("-sigmoidal-contrast".into()); p(format!("{:.2}x50%", sig)); }
        else { p("+sigmoidal-contrast".into()); p(format!("{:.2}x50%", sig)); }
        p("+channel".into()); p("-colorspace".into()); p("sRGB".into());
    }
    // Saturation.
    if a.saturation != 0.0 {
        let s = (100.0 + a.saturation).clamp(0.0, 300.0);
        p("-modulate".into()); p(format!("100,{:.0},100", s));
    }
    // Sharpen.
    if a.sharpen != 0.0 {
        let amt = (a.sharpen / 100.0 * 2.0).clamp(0.0, 2.0);
        p("-unsharp".into()); p(format!("0x{:.2}+{:.2}+0.01", 0.6 + amt, amt));
    }
}

/// Render `steps` + final `adjust` for `src` into `out`. `max_px` caps the long
/// edge for a proxy (0 = full-res).
fn render_to(
    magick: &str, src: &str, steps: &[Step], adjust: &Adjust, max_px: u32, out: &Path,
) -> Result<(), String> {
    let (full_w, full_h) = image_dims(magick, src).ok_or("could not read image dimensions")?;

    // dims_scale maps full-res coordinates (crop rects, layer sizes) onto the
    // proxy when previewing.
    let proxy_long = if max_px > 0 { max_px } else { full_w.max(full_h) };
    let dims_scale = if max_px > 0 {
        (proxy_long as f64 / full_w.max(full_h) as f64).min(1.0)
    } else { 1.0 };

    let mut args: Vec<String> = vec![src.to_string(), "-auto-orient".into()];
    if max_px > 0 {
        args.push("-resize".into());
        args.push(format!("{}x{}>", max_px, max_px));
    }
    // Ordered history steps, then the persistent adjust stage last.
    for s in steps { step_args(s, dims_scale, &mut args); }
    adjust_args(adjust, &mut args);
    args.push(out.to_string_lossy().to_string());

    let ok = Command::new(magick).args(&args).status().map(|s| s.success()).unwrap_or(false);
    if !ok || !out.exists() { return Err("render failed".into()); }
    Ok(())
}

/// Live preview: render steps + adjust onto a proxy, return the preview path.
#[tauri::command]
fn render_preview(src: String, steps: String, adjust: String) -> Result<String, String> {
    let magick = magick_bin().ok_or("ImageMagick not found")?;
    let steps: Vec<Step> = serde_json::from_str(&steps).map_err(|e| format!("bad steps: {e}"))?;
    let adjust: Adjust = serde_json::from_str(&adjust).unwrap_or_default();
    let _ = ensure_proxy(&magick, &src, 1400)?;
    let out = scratch_dir().join(format!("{}_preview.png", key_for(&src)));
    render_to(&magick, &src, &steps, &adjust, 1400, &out)?;
    Ok(out.to_string_lossy().to_string())
}

#[derive(Serialize)]
struct ExportResult { ok: bool, path: String, log: String }

/// Export: render steps + adjust onto the FULL-RES image into `out_path`.
#[tauri::command]
fn export_image(
    src: String, steps: String, adjust: String, out_path: String,
) -> Result<ExportResult, String> {
    let magick = magick_bin().ok_or("ImageMagick not found")?;
    let steps: Vec<Step> = serde_json::from_str(&steps).map_err(|e| format!("bad steps: {e}"))?;
    let adjust: Adjust = serde_json::from_str(&adjust).unwrap_or_default();
    let out = PathBuf::from(&out_path);
    match render_to(&magick, &src, &steps, &adjust, 0, &out) {
        Ok(()) => Ok(ExportResult { ok: true, path: out_path, log: "ok".into() }),
        Err(e) => Ok(ExportResult { ok: false, path: out_path, log: e }),
    }
}

/// Persist a paint/text layer (a base64 data URL "data:image/png;base64,...")
/// to a temp PNG so a `layer` step can reference it. Returns the file path.
#[tauri::command]
fn save_layer(src: String, id: String, data_url: String) -> Result<String, String> {
    use std::io::Write;
    let b64 = data_url.split(",").nth(1).ok_or("not a data URL")?;
    // Minimal base64 decode (standard alphabet, no external crate).
    let bytes = b64_decode(b64).ok_or("bad base64")?;
    let path = scratch_dir().join(format!("{}_layer_{}.png", key_for(&src), key_for(&id)));
    let mut f = std::fs::File::create(&path).map_err(|e| format!("write failed: {e}"))?;
    f.write_all(&bytes).map_err(|e| format!("write failed: {e}"))?;
    Ok(path.to_string_lossy().to_string())
}

/// Tiny standard-alphabet base64 decoder (avoids pulling a crate for one use).
fn b64_decode(s: &str) -> Option<Vec<u8>> {
    fn val(c: u8) -> Option<u8> {
        match c {
            b'A'..=b'Z' => Some(c - b'A'),
            b'a'..=b'z' => Some(c - b'a' + 26),
            b'0'..=b'9' => Some(c - b'0' + 52),
            b'+' => Some(62), b'/' => Some(63),
            _ => None,
        }
    }
    let s: Vec<u8> = s.bytes().filter(|&c| c != b'\n' && c != b'\r').collect();
    let mut out = Vec::with_capacity(s.len() / 4 * 3);
    for chunk in s.chunks(4) {
        let a = val(chunk[0])?;
        let b = val(chunk[1])?;
        out.push((a << 2) | (b >> 4));
        if chunk.len() > 2 && chunk[2] != b'=' {
            let c = val(chunk[2])?;
            out.push((b << 4) | (c >> 2));
            if chunk.len() > 3 && chunk[3] != b'=' {
                let d = val(chunk[3])?;
                out.push((c << 6) | d);
            }
        }
    }
    Some(out)
}

fn main() {
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_shell::init())
        .invoke_handler(tauri::generate_handler![
            engine_status,
            full_dims,
            make_thumbnail,
            save_layer,
            render_preview,
            export_image
        ])
        .run(tauri::generate_context!())
        .expect("error while running autotone GUI");
}
