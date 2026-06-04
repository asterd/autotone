# autotone GUI

A lightweight cross-platform desktop front-end for [`../autotone.sh`](../autotone.sh),
built with **Tauri v2** (system webview + small Rust core). Bundle is a few MB,
not a bundled browser.

## Isolation contract

This GUI **never reimplements colour science** and **never modifies the script**:

- **Live preview** (look chips, interactive crop) → the Rust bridge shells out to
  `magick` on a small **proxy** of the source. Fast, throwaway, for the eye only.
  Look previews are a *representative approximation*, not the full adaptive
  pipeline — duplicating that would break isolation. The label says so.
- **Export** → the bridge shells out to **`autotone.sh`** with composed flags.
  The script stays the single source of truth; output is byte-identical to running
  it from the CLI.

The only geometric step the GUI does itself is the **interactive pixel crop**
(`autotone.sh` has no pixel-rect crop flag). It pre-crops the *active* image to a
temp full-res copy and feeds that to the script; the colour pipeline is still the
script's. Ratio crops (4:5, 1:1, 16:9, auto) pass straight through to autotone and
apply to the whole batch.

## Requirements

- Node + npm, Rust + Cargo (for building)
- ImageMagick on PATH (the GUI detects it; same dependency as the script)
- `bash` on PATH to run `autotone.sh` (native on macOS/Linux; Git Bash/WSL on Windows)

## Develop

```bash
cd gui
npm install
npm run tauri dev      # opens the app with hot-reload
```

## Build

```bash
cd gui
npm run tauri build    # produces a native app bundle in src-tauri/target/release/bundle
```

## Layout

```
gui/
  index.html          UI markup
  src/
    main.js           front-end logic (import, grid, chips, crop, export)
    styles.css        styling (vanilla, no framework)
  src-tauri/
    src/main.rs       Rust bridge: detection, proxy/preview, export
    tauri.conf.json   window + security config
    capabilities/     Tauri v2 permissions
```

## Bridge commands (IPC)

| Command | Purpose |
|---|---|
| `engine_status` | detect `magick` + locate `autotone.sh` |
| `list_folder_images` | non-recursive image listing for "Choose folder…" |
| `make_thumbnail` | small thumb for the strip (magick) |
| `make_look_preview` | representative look preview on a proxy (magick) |
| `export_images` | the real render — runs `autotone.sh` |

## Known v1 limits

- Look previews approximate the pipeline (see isolation contract above).
- Interactive crop applies to the **active** image only; the rest of the batch
  uses the ratio/none crop. (A drawn rectangle has no meaning across differently-
  sized photos.)
- `bw-accent` preview is a hint; the real colour isolation happens at export.
