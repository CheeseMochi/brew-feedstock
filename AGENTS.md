## repo: brew-feedstock — Homebrew packaged for conda environments

### Build & test

```bash
conda env create -f environment.yml             # first time: creates the condabrew env
conda activate condabrew                        # activate the project's test/build env first
conda-build -c conda-forge recipe/               # build conda package
bash tests/run.sh quick                         # default: scripts + patch + build (fast)
bash tests/run.sh e2e                           # full pipeline: build → install → brew run → deactivate
bash tests/run.sh all                           # everything including e2e
```

Tests assume `condabrew` is already the active conda env (activate it before running `tests/run.sh`) — they call `conda-build`/`python3` directly rather than wrapping each command in `conda run -n condabrew`, which double-resolves the env path when already inside it.

### Updating recipe version

See `RELEASING.md` for the full strategy (automation, release cutting, reproducibility).
Short version: `recipe/meta.yaml`'s version is Jinja-templated (`{% set version = "X.Y.Z" %}`),
so `source.url` and `about.license_file` derive from it automatically — only `version`,
`source.sha256`, and `build.number` (reset to `0`) need touching in that file, plus
`build.sh`'s separate `BREW_VERSION` line (build.sh isn't Jinja-rendered by conda-build,
so it can't reference `{{ version }}`). `.github/scripts/bump_brew_version.py --version X.Y.Z`
does all of that in one shot, including computing `source.sha256`. A daily scheduled
workflow (`version-check.yml`) also runs this automatically and opens a PR — it does not
auto-merge, since the path-rewrite patch below needs human verification that it still
does the right thing, not just that it still applies.

### Patch (the core logic)

`recipe/conda-brew-path-rewrite.patch` rewrites brew's bottle relocation so bottles built for
`/opt/homebrew` or `/usr/local` install into `$CONDA_PREFIX/homebrew`. `build.sh` applies it to
the copy at `$PREFIX/homebrew` (not `$SRC_DIR`, which is build.sh's default cwd) and the build now
fails loudly if it doesn't apply cleanly. The patch touches `bin/brew` and four Ruby files:
- `Library/Homebrew/bottle_specification.rb` — relaxes `compatible_locations?`
- `Library/Homebrew/formula_installer.rb` — forces `skip_linkage = false`
- `Library/Homebrew/keg_relocate/placeholders.rb` — adds `/opt/homebrew` and `/usr/local` as
  replacement pairs, additively alongside the original `:repository` pair (an earlier version of this
  patch dropped `:repository` entirely — don't reintroduce that)
- `Library/Homebrew/keg_relocate/build_prefix.rb` — warns and skips instead of raising when the conda
  prefix is longer than the bottle's build prefix

### Structure

```
recipe/
  meta.yaml                    # conda recipe (package name: "brew", not "condabrew")
  build.sh                     # extracts source, applies patch, generates configs
  post-link.sh                 # mkdir required dirs + `brew doctor` (--warn-only was removed upstream)
  conda-brew-path-rewrite.patch
  etc/conda/
    activate.d/brew-activate.sh     # prepends $CONDA_PREFIX/homebrew/{bin,sbin} to PATH, sets HOMEBREW_* vars
    deactivate.d/brew-deactivate.sh # removes brew from PATH, unsets HOMEBREW_* vars
tests/
  run.sh                       # orchestrator
  test_scripts.sh              # validates activate/deactivate/post-link with mock $CONDA_PREFIX
  test_version_check.sh        # version-check.yml's retry of unstarted checks, with a fake `gh` (offline)
  test_patch.sh                # clones brew source, dry-runs patch, diffs changes
  test_build.sh                # runs conda-build, extracts and validates the .conda artifact
  test_e2e.sh                  # build → install in temp env → brew install hello + sqlite +
                                # openssl@3 → verify bottle used, relocation actually rewrote paths,
                                # and the build-prefix size mismatch warns instead of aborting → deactivate
.github/
  scripts/bump_brew_version.py # bumps meta.yaml + build.sh to a given/latest brew version
  scripts/retry_unstarted_checks.py # re-dispatches a bump PR's checks that never got a runner
  workflows/
    test.yml                   # tests/run.sh quick on push to main + every PR
    e2e.yml                    # tests/run.sh e2e on PRs touching recipe/**
    version-check.yml          # daily: opens/updates a version-bump PR (see RELEASING.md)
    release.yml                # on `vX.Y.Z` tag push: build, test, publish to anaconda.org
```

See `RELEASING.md` for what each release-related workflow actually does and why.

### Constraints

- macOS only (`skip: true  # [not osx]` in recipe), and only `osx-arm64` is actually built
  and published (see RELEASING.md's Known limitations — Intel isn't wired up)
- Ruby comes from conda (`ruby >=4.0,<4.1`), not bundled
- `brew update` is dangerous — it replaces the patched binary; reinstall the conda package instead
- Package name is `brew` (in meta.yaml), not `condabrew` — conflicting with system brew if both installed
- Collisions between conda-installed and brew-installed packages of the same name are not handled
  beyond the narrow mitigations already in place (only the `brew` CLI itself is symlinked into
  `$PREFIX/bin`; the activate/deactivate hooks use package-specific filenames). A broader
  conda/homebrew integration is a separate, bigger future project.
- Bottles that bake *literal* absolute paths into binary data (openssl@3's `OPENSSLDIR`,
  `MODULESDIR`) can only be partially relocated. `relocate_build_prefix` rewrites in place with
  null padding, so it can shrink or hold length but never grow — and a conda prefix is always
  longer than `/opt/homebrew` (13 chars). The patch downgrades upstream's hard "Patching failed!"
  raise to a warning and skips the file; the consequence is that brew's openssl keeps looking for
  `cert.pem` under `/opt/homebrew`, so TLS verification fails for anything linked against it
  (workaround: `SSL_CERT_FILE`/`SSL_CERT_DIR`). Dylib *linkage* is unaffected — those references
  are `@@HOMEBREW_PREFIX@@` placeholders handled by a separate code path. `test_e2e.sh` Step 3c
  and the `keg_relocate.rb` assertions in `test_patch.sh`/`test_build.sh` guard this.
- `post-link.sh` runs as a conda link script and gets `$PREFIX` (the env being linked into) --
  *not* `$CONDA_PREFIX`, which is only set during activation. Don't use `$CONDA_PREFIX` in that
  file; it silently turns every path into a filesystem-root path with no error (the exact class
  of bug that already shipped once via `build.sh`'s dropped `|| true`).

### Key env path convention

All brew artifacts live under `$CONDA_PREFIX/homebrew`, not `/opt/homebrew` or `/usr/local`. The patch
rewrites bottle paths so standard macOS bottles (ARM `/opt/homebrew`, Intel `/usr/local`) work without
rebuilding from source.
