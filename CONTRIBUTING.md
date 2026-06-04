# Contributing to autotone

Thanks for your interest in improving **autotone**! This project is two pieces
that share one source of truth:

- [`autotone.sh`](autotone.sh) — the colour-science engine (a self-contained Bash
  + ImageMagick pipeline). **This is the only place editorial/colour logic lives.**
- [`gui/`](gui/) — a Tauri desktop front-end that *shells out* to the script. It
  never reimplements colour science (see the GUI's [isolation contract](gui/README.md#isolation-contract)).

Please keep that boundary intact when contributing.

## Ways to contribute

- 🐛 **Bug reports** — open an issue with the command you ran, the input (or a
  description of it), what you expected, and what happened. Include your OS and
  `magick --version`.
- 💡 **Feature ideas / looks** — open an issue first so we can agree on scope and
  where it belongs (engine vs. GUI) before you write code.
- 📝 **Docs** — fixes and clarifications to the READMEs are always welcome.
- 🔧 **Code** — see below.

## Development setup

### Engine (`autotone.sh`)

Requires **ImageMagick 7** (`magick`); `exiftool` and `realesrgan-ncnn-vulkan`
are optional. See the [Requirements](README.md#requirements) section.

```bash
chmod +x autotone.sh
./autotone.sh -n ./some/photos      # dry-run: prints the plan, writes nothing
```

### GUI (`gui/`)

Requires **Node + npm** and **Rust + Cargo**, plus ImageMagick and `bash` on PATH.

```bash
cd gui
npm install
npm run tauri dev                   # hot-reload dev app
npm run tauri build                 # native bundle in src-tauri/target/release/bundle
```

## Before you open a pull request

1. **Run the tests.** Both suites live under [`test/`](test/):

   ```bash
   ./test/unit.sh          # fast golden-value checks for the compute_* math
   ./test/run-tests.sh     # full eyeball suite → test/results/
   ```

   The unit suite is the guard against silent numeric regressions in the engine —
   it must pass. If you change the adaptive math, update the golden values in the
   same PR and explain why in the description.

2. **Keep the engine isolated.** Don't add colour/tone logic to the GUI. If the
   GUI needs a new capability, expose it as a flag on `autotone.sh` and call it
   from the bridge.

3. **Match the surrounding style.** Bash: keep it POSIX-friendly and portable
   (macOS/Linux/Windows-via-bash). GUI: vanilla JS/CSS, no new frameworks unless
   discussed in an issue first.

4. **Don't commit build artifacts.** `gui/dist/` and `gui/src-tauri/target/` are
   generated; keep them out of your diff.

## Pull request checklist

- [ ] The change is scoped and described (what + why).
- [ ] `./test/unit.sh` passes; relevant `run-tests.sh` cases were eyeballed.
- [ ] Docs (README / gui/README) updated if behaviour or flags changed.
- [ ] No build artifacts or unrelated reformatting in the diff.

## Commit messages

Short imperative subject line (e.g. `Add teal-orange clamp to cinema look`),
with a body explaining the *why* when it isn't obvious.

## License

By contributing, you agree that your contributions will be licensed under the
[MIT License](LICENSE) that covers this project.
