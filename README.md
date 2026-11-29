# git-weight

**See what's weighing down your Git repository — in storage *and* in code.**

`git-weight` is a fast, standalone CLI that reads Git storage formats directly — packfiles, pack indexes, loose objects, refs — with no dependency on the Git executable, Python, or any other runtime. It is strictly read-only: it never modifies packs, refs, or the working tree.

It answers two kinds of question:

- **Storage forensics** — where is my repository's disk weight going, and why is it still retained? (`summary`, `largest`, `explain`, `packs`, `dupes`, `growth`, `refs`, `unreachable`, `check`)
- **Complexity & work analysis** — how much complexity does the active source tree carry, and how much change did a branch or PR introduce? (`complexity`, `pr`) See [Complexity and work analysis](#complexity-and-work-analysis).

Unlike `git-sizer` (which flags structural characteristics that make a repository awkward to work with), `git-weight` explains where storage is going, why it is retained, and — through its scoring commands — how heavy the code itself is.

## Getting started

Install with Homebrew on macOS 14+ or Linux (Intel and ARM64):

```sh
brew install kris-hansen/git-weight/git-weight
git-weight --version
```

Go to a Git repository and find what's taking up space:

```sh
cd /path/to/your/repository
git-weight                       # overall storage report
git-weight largest --limit 10    # largest files in repository history
git-weight largest --historical  # files no longer present at HEAD
```

To investigate a file from the report, replace `path/to/large-file` below with
its path. You can also export the summary as JSON:

```sh
git-weight explain path/to/large-file
git-weight --json > weight-report.json
```

Or score the code itself — the complexity of the active source tree, or the work a branch introduced:

```sh
git-weight complexity --json                 # complexity of the source tree at HEAD
git-weight complexity --base v0.5.0 --rev HEAD   # net change in complexity between two snapshots
git-weight pr --json                         # work/complexity a PR branch adds vs. its base
```

See [Complexity and work analysis](#complexity-and-work-analysis) for what these scores mean. All analysis is read-only.

> **Seeing `error: not inside a Git repository`?** You are inside a repo but git-weight can't find it? See [Troubleshooting](#troubleshooting-not-inside-a-git-repository).

### Remediation guidance

`explain` doesn't just diagnose bloat — it prints the fix. A **Remediation**
section tailors exact commands to the verdict: `git reflog expire --expire=now
--all && git gc --prune=now --aggressive` for unreachable objects,
`git filter-repo`/`bfg` one-liners for files retained only by history (with
the caveat that rewriting history means force-pushing and having collaborators
re-clone), and a commit-then-rewrite note for files still present at HEAD.
Blobs that belong in Git LFS — logical size ≥ 5 MiB or a known-binary
extension — get a `git lfs migrate import` suggestion. `--json` exposes all of
this as a structured `remediation` object, and `largest --json` marks each
blob with `lfs_candidate` for automation.

Update to the latest release with:

```sh
brew update
brew upgrade git-weight
```

### Other installation options

Download a prebuilt archive from [GitHub Releases](https://github.com/kris-hansen/git-weight/releases),
or build from a checkout of this repository with [Zig](https://ziglang.org) 0.16+:

```sh
zig build -Doptimize=ReleaseFast
./zig-out/bin/git-weight --version
```

Put the resulting `zig-out/bin/git-weight` binary on your `$PATH` to use `git-weight`.

## Usage

```text
git-weight [COMMAND] [PATH] [OPTIONS]

Commands:
  summary      High-level repository report (default)
  largest      Largest blobs in repository history
  objects      Per-type object counts and logical sizes
  packs        Packfile statistics (delta chains, fragmentation)
  explain      Explain why a path or object contributes to repository weight
  refs         Refs retaining historical weight
  unreachable  Unreachable objects reclaimable via git gc
  changed      Whether a path changed between two revisions (CI)
  check        Threshold checks for CI gating (see --max-* options)
  dupes        Duplicate content: identical blobs at multiple paths
  growth       Repository growth by calendar month
  pr           Score changed source between two commits (PR pre/post merge)
  complexity   Score active source complexity at a commit (snapshot)

Options:
  --json             Machine-readable JSON output
  --limit N          Maximum entries to list (default 20; applies to largest/refs/dupes)
  --min-size SIZE    Only include blobs at least SIZE (e.g. 10MB, 500KiB)
  --months N         For 'growth': show only the last N month buckets
  --threads N        Worker thread count (default: CPU count)
  --base REF         Base revision for 'changed' (HEAD~1), 'pr', or 'complexity' comparison
  --to REF           Target revision for 'changed' (default HEAD)
  --rev REF          Snapshot revision for 'complexity' (default HEAD)
  --exit-code        For 'changed': exit 1 when changed, 0 when unchanged
  --max-size SIZE    For 'check': fail if total .git size exceeds SIZE
  --max-historical SIZE  For 'check': fail if historical deleted bytes exceed SIZE
  --max-unreachable SIZE For 'check': fail if gc-reclaimable bytes exceed SIZE
  --max-blob SIZE    For 'check': fail if the largest blob exceeds SIZE
  --max-growth SIZE  For 'check': fail if the most recent month's new bytes exceed SIZE
  --current          Only blobs present in the tree at HEAD (largest/dupes)
  --historical       Only blobs not present in the tree at HEAD (largest/dupes)
  --no-color         Disable colored output
  --verbose          Additional diagnostics on stderr
  --quiet            Suppress non-essential output
  --repo PATH        Repository path (equivalent to positional PATH)
  --version          Print version and exit
  --help             Print help and exit
```

A bare `git-weight` (no arguments) prints a dot heartbeat on stderr while the
summary is computed, when stderr is a terminal. The dot line is ended before
any report or error text, stdout is unchanged, and any explicit command or
option (including `summary`) runs without it.

## Complexity and work analysis

Beyond disk weight, git-weight scores the **code** in a repository. Two
commands share the same scoring engine (no `git` subprocess, no network, no
GitHub access) but answer different questions:

| Command | Question it answers | Default comparison |
|---------|---------------------|--------------------|
| [`git-weight complexity`](#repository-complexity-stock-score) | How much complexity does the **active source tree** carry *right now* (or at any commit/tag)? | A snapshot; `--base` gives a signed delta between two snapshots |
| [`git-weight pr`](#pr-complexity-change-score) | How much **work and new complexity** did a branch or PR introduce? | `origin/main` (or `main`) → `HEAD` |

```sh
# Stock complexity of the tree at HEAD, and how it changed since a tag.
git-weight complexity --json
git-weight complexity --base v0.5.0 --rev HEAD --json

# Work + complexity a PR branch adds over its base (run on the checked-out branch).
git-weight pr --json
git-weight pr --base <merge-base-sha> --to <pr-tip-sha> --max-points 500
```

Both scores decompose into dimensions you can inspect in the JSON:

- **`complexity` (stock)** sums `size_points` (active source lines),
  `structural_points` (branching, files, internal imports, external URL hosts,
  dependency manifests, UI components, crypto/algorithm signals) and
  `domain_points` (Terraform and SQL constructs), and reports both a total and
  per-KLOC densities.
- **`pr` (change)** separates `work_points` (lines added/removed, new branching,
  changed files) from `complexity_points` (new imports, URL hosts, manifests,
  UI components, crypto/algorithm signals, added Terraform/SQL constructs).

Both scores are **versioned** (`complexity-2`, `pr-2`) so trend lines stay
comparable, and both are heuristic inventories, **not** quality or productivity
grades — `semantic_complexity` is always reported as `unknown`. The precise
formulas, caveats, and CI recipes are in
[Repository complexity](#repository-complexity-stock-score) and
[PR complexity](#pr-complexity-change-score) below, plus the
[GitHub Actions complexity guide](docs/complexity-in-github-actions.md).

### Repository complexity (stock score)

> Experimental: the score version is `complexity-2`; weights may change between releases.

`git-weight complexity` scores the **active source tree at one commit**, not all code
ever committed. Use `--rev` with a commit or tag to compare snapshots over time:

```sh
git-weight complexity --json
git-weight complexity --rev v0.5.0 --json
git-weight complexity --base v0.5.0 --rev HEAD --json
```

The independent `complexity-2` score is a stock measure, separate from the PR
change/work score. It uses the same supported source extensions and
generated/vendor exclusions as `pr`:

```text
size_points = active nonblank source lines
structural_points = 4 × active branch lines + 3 × active source files
                  + 6 × distinct internal import lines per file
                  + 12 × distinct URL hosts per file
                  + 4 × dependency manifests + 6 × UI component files
                  + 10 × files with crypto keywords + 8 × files with algorithm keywords
domain_points = Terraform: 8 × resources + 6 × data sources + 10 × modules
              + 6 × providers + 4 × dynamic blocks + 3 × iterations
              + 5 × explicit dependencies + 3 × conditionals
              + SQL: 8 × tables + 8 × foreign references + 4 × indexes
              + 10 × views + 24 × procedures/functions + 20 × triggers
              + 4 × joins + 5 × CTEs + 3 × unions
total_points = size_points + structural_points + domain_points
points_per_kloc = total_points / active source lines × 1,000 (rounded)
structural_points_per_kloc = structural_points / active source lines × 1,000 (rounded)
domain_points_per_kloc = domain_points / active source lines × 1,000 (rounded)
```

JSON includes the resolved commit and commit timestamp, total and dimension
counts, both densities, and score version. With `--base`, it also includes the
base commit, base score, and a **signed** `comparison.delta_points`. Removing
source or Terraform/SQL constructs can therefore produce a negative change.
A deleted file stops contributing to future snapshots even though its historical
Git objects remain. Compare snapshots
only with the same score version; show the source-line count and dimension
breakdown alongside totals when comparing different repositories. This is a
heuristic inventory, **not** a quality grade: internal imports include relative
imports, Rust crate imports, and references to the repository's Go module;
they are not a resolved dependency graph. Literal URL hosts are not confirmed external
partners; a manifest is not a count of dependencies; and keyword signals do
not establish that cryptography or a novel algorithm is actually in use.
The analysis currently counts nonblank lines, including comments, and has
limited language coverage. Terraform `.tf` and SQL `.sql` files are included.
Terraform blocks/expressions and SQL DDL/query constructs are lightweight
static signals, not a Terraform plan or SQL parser. In particular, versioned
SQL migration files may describe *historical operations*, not objects still
present in a live database; `dimensions.sql.migration_files` exposes that
count. Do not interpret a migration-heavy repository's score as a live schema
inventory. `semantic_complexity` remains `unknown`.

The PR score remains a work/churn measure; the difference between two
`complexity` snapshots is *net retained complexity*, which
can decrease after a substantial simplifying refactor. If comparing a PR to
its repository, calculate both repository snapshots at the PR base and tip;
the change in repo points and its percentage of the base are more meaningful
than dividing PR work points by the repository's stock score.

For a copyable PR and main-branch workflow, see the
[GitHub Actions complexity guide](docs/complexity-in-github-actions.md).

### PR complexity (change score)

> Experimental: the score version is `pr-2`; weights may change between releases.

`git-weight pr` compares two commit trees directly, without GitHub access or a `git` subprocess. By default, the base is `origin/main` if present, otherwise `main`; the target is `HEAD`. Thus on a checked-out PR branch, `git-weight pr --json` gives a quick score. It does **not** calculate the merge base: if main advanced after the PR branched, pass the actual merge-base SHA with `--base` to avoid counting unrelated main changes. Run it before merge against the saved base and PR-tip SHAs; run it again after merge against the target branch's pre-merge SHA and the landed commit. Save those SHAs in CI because squash/rebase can replace PR commits and deleted branch objects may later be pruned.

```sh
git-weight pr --base <base-sha> --to <pr-tip-sha> --json
git-weight pr --base <pre-merge-target-sha> --to <landed-sha> --max-points 500
```

The report separates *work points* from *observable complexity points*:

```text
work_points = added source lines + removed source lines
            + 4 × added branching lines + 3 × changed source files
complexity_points = 6 × new relative imports + 12 × new URL hosts
                  + 4 × changed dependency manifests
                  + 6 × new or changed shared UI components
                  + 10 × crypto signals + 8 × algorithm signals
                  + added Terraform/SQL constructs at the domain weights above
total_points = work_points + complexity_points
```

The score is versioned (`pr-2`). `--json` writes one compact JSON object per invocation to stdout for line-oriented pipeline logging, including base/target commit hashes, dimensions, and up to 64 evidence entries. `--max-points N` exits 6 when *total_points* exceeds N. Source extensions are listed in `src/analysis/pr.zig`; generated/vendor/build paths and binary files are excluded. Component reuse is reported as context but adds no complexity points.

For historical PRs, supply a UTF-8 tab-separated file with five columns (`pr_id`, `merged_at`, `stage`, `base`, `to`). `stage` is `pre` or `post`; `base` and `to` should be retained full commit SHAs. `merged_at` is an ISO-8601 timestamp supplied by the caller. The first header row is optional. Each record produces one JSON line; missing commits fail explicitly.

```sh
git-weight pr --input historical-prs.tsv --json > historical-scores.jsonl
```

Git history does not reliably identify squash-merged PR numbers or reconstruct pruned branch tips; obtain the historical PR-to-commit mapping separately. Run all backfills with the same score version for comparable trend lines.

This is an *uncalibrated change-complexity proxy*, not a measure of engineer productivity or semantic difficulty. Lines are compared as multisets: reordering does not add points, while rewritten lines count as removals plus additions. Internal reach currently means distinct new *relative import statements*, not a resolved call graph. External reach means literal new URL hosts, not verified partner integrations. A changed dependency manifest does not prove a dependency was added; UI component paths do not establish consumer reach. Crypto and algorithm signals are keyword heuristics. The report marks semantic complexity `unknown`; a reviewer should assess whether the observed complexity is justified. Calibrate weights against historical PRs before using thresholds as a merge gate. Files absent from the target tree (deletions) are counted as work, but added Terraform/SQL constructs alone add domain points; use `complexity --base <base> --rev <tip>` to see the signed net codebase effect.


## Storage forensics

### Pack forensics

`git-weight packs` reports per-pack delta statistics (delta count, max/mean chain depth, physical bytes stored for delta objects versus their logical size) plus a fragmentation summary — pack count, smallest/largest pack, and a one-line repack hint when the pack set looks suboptimal:

```text
$ git-weight packs

PACK                          OBJECTS     PHYSICAL SIZE
pack-0ccfab66....pack         151         106 KB

Delta compression
  pack-0ccfab66....pack       66 deltas   max depth 4   mean 1.59   13.0 KB stored for 372 KB logical (3%)

Pack fragmentation
  Packs               1
  Smallest            106 KB (pack-0ccfab66....pack)
  Largest             106 KB (pack-0ccfab66....pack)
```

### Duplicate content

`git-weight dupes` finds blobs with identical content (the same object id) living at two or more distinct paths — the copies past the first are pure overhead. Groups are sorted by reclaimable bytes (`size × (path count − 1)`) and list every path (up to 32 per blob, then a `+` truncated marker; `--json` sets `truncated: true` and the counts become lower bounds):

```text
$ git-weight dupes

WASTED     SIZE       PATHS  OID
195 KB     97.7 KB    3      3e63ec9
  bak/data.bin
  data-copy.bin
  data.bin

Total reclaimable if deduplicated: 195 KB across 1 group
```

`--current` counts only duplicate paths within the tree at HEAD (what you could reclaim today); the default covers all reachable history. With `--json`, output is `{"dupes": [{"oid", "size", "paths", "path_count", "truncated", "wasted_bytes"}], "total_wasted_bytes"}`.

### Growth over time

`git-weight growth` buckets every reachable commit by committer calendar month and attributes each blob's logical size to the month of its introducing commit — the earliest commit (by committer time) whose parents do not already contain the blob. The cumulative column is the running total of introduced bytes, so it measures how fast history accumulates weight (content that was later deleted still counts):

```text
$ git-weight growth --months 6

MONTH      INTRODUCED   CUMULATIVE
2026-04    12.4 MB      81.2 MB
2026-05    3.10 MB      84.3 MB
2026-06    900 KB       85.2 MB
```

`--months N` shows the most recent N buckets; `--json` emits `{"buckets": [{"month", "introduced_bytes", "cumulative_bytes"}], "total_introduced_bytes"}`.

Example:

```text
$ git-weight

Repository: my-project

Repository weight
  Total .git size             6.23 MB
  Object database             6.20 MB
  Working tree                1.43 MB

Objects
  Blobs                       6.20 MB
  Trees                       490 B
  Commits                     489 B
  Tags                        112 B

Storage
  Packfiles                   6.20 MB
  Loose objects               0 B

Largest contributors

  SIZE       PATH                         STATUS
  2.86 MB    database/prod.sql            historical
  1.91 MB    models/model.bin             historical
  977 KB     assets/demo.mov              current
  488 KB     models/model.bin             current

Potential cleanup
  Historical deleted files    4.77 MB
  Unreachable objects         0 B

Largest contributor:
  database/prod.sql

Run:

  git-weight explain database/prod.sql
```

### Change detection for CI

`git-weight changed` compares the tree (or blob) hash of a path between two revisions — a native, `git`-free `git diff --quiet` for automation:

```sh
# Rebuild services/api only if it changed since the base branch.
if git-weight changed services/api --base origin/main --exit-code; then
    echo "no changes under services/api"
else
    echo "services/api changed — running build"
fi
```

`--base` defaults to `HEAD~1` and `--to` to `HEAD`; both accept ref names, full hex oids, and ancestry suffixes (`~N`, `^N`, e.g. `HEAD~2^1`). Annotated tags are peeled to their commits. With `--json`, each side is reported as `{"ref": ..., "commit": ..., "tree": ...}`, where `tree` holds the subtree or blob oid at the path (null when the path is absent on that side).

### CI gating

`git-weight check` fails the build when repository storage crosses configured thresholds. It runs the same analysis as `summary` and evaluates one or more `--max-*` limits, exiting 0 when all pass and 6 when any threshold is exceeded:

```sh
# Fail CI if the repository is getting too heavy.
git-weight check \
    --max-size 500MB \
    --max-historical 100MB \
    --max-unreachable 50MB \
    --max-blob 20MB
```

Each threshold compares against a value from the summary report: `--max-size` against the total `.git` size, `--max-historical` against bytes of deleted-at-HEAD content, `--max-unreachable` against physical bytes reclaimable via `git gc`, and `--max-blob` against the largest single blob. `--max-growth SIZE` fails when the most recent calendar month's introduced bytes (the same attribution as `git-weight growth`) exceed SIZE:

```sh
# Fail CI if last month added more than 10 MB to history.
git-weight check --max-growth 10MB
```

At least one threshold is required. With `--json`, results are reported as `{"repository": {...}, "thresholds": [{"name", "limit", "actual", "ok"}], "ok": ...}` for machine-readable CI logs.

### Terminology

| Term        | Meaning                                                        |
|-------------|----------------------------------------------------------------|
| Logical size | Full reconstructed Git object size                            |
| Physical size | Actual storage consumed in a packfile or loose object file    |
| Current     | Object reachable from the tree at `HEAD`                       |
| Historical  | Object in reachable history, but not in the current `HEAD` tree|
| Unreachable | Object not reachable from any ref                             |

## Troubleshooting: `not inside a Git repository`

If git-weight exits with code 3 and prints `error: not inside a Git
repository` even though `git` commands work in the same directory, the cause is
almost always **how git-weight locates the repository**.

git-weight discovers the repository by starting at the current directory (or the
`--repo`/positional path) and walking **upward** until it finds a `.git`
directory, a `.git` pointer file (worktree or submodule), or a bare repository
layout. That covers normal clones, subdirectories, linked worktrees, submodules,
and bare repos.

It deliberately does **not** consult the `GIT_DIR` or `GIT_WORK_TREE`
environment variables that `git` itself honors. So the discrepancy appears when
the repository is addressed through those variables rather than by location —
for example inside a Git hook, in some CI runners, or in a shell where `GIT_DIR`
is exported (e.g. by `direnv` or a dotfiles setup). In that situation `git`
resolves the repo from the environment while git-weight, walking up from a
working directory that is *not* inside the repo, finds nothing.

Checklist:

1. **Confirm your location.** Run `git rev-parse --show-toplevel`. If the path it
   prints is not an ancestor of your current directory, you are relying on
   `GIT_DIR`/`GIT_WORK_TREE`.
2. **Point git-weight at the repo explicitly** instead of relying on the
   environment:

   ```sh
   git-weight --repo "$(git rev-parse --show-toplevel)"
   ```

3. **Or run from inside the working tree.** `cd` into the repository (or any
   subdirectory of it) and run git-weight with no path, or with
   `env -u GIT_DIR -u GIT_WORK_TREE git-weight` to drop stale variables.
4. **Check the path you passed.** A positional path or `--repo` that does not
   exist, or that resolves (after symlinks) to a location with no repository
   above it, produces the same message. git-weight does not distinguish these
   cases in the error text.

Note that git-weight analyzes Git's **on-disk** storage, so the repository must
be a real checkout or bare repo on the local filesystem — it cannot read a
remote URL or a repository exposed only through the Git protocol.

## Exit codes

| Code | Meaning               |
|------|-----------------------|
| 0    | success               |
| 1    | general error         |
| 2    | invalid arguments     |
| 3    | repository not found  |
| 4    | unsupported Git format|
| 5    | corrupt repository    |
| 6    | threshold exceeded (`check`) |

## Performance

git-weight aims to be the fastest way to interrogate a Git repository. It reads packfiles, indexes, loose objects, and refs directly — no `git` subprocess, no runtime — with memory-mapped I/O, memoized delta-chain resolution, a shared delta-base payload cache, lazy indexing so cheap commands (`changed`) never pay for a full object scan, and a parallel worker pool: whole-store passes shard across `--threads N` workers (default: CPU count), and the history walk splits a sequential commit-graph traversal from a perfectly-sharded parallel tree walk.

Benchmarks with [hyperfine](https://github.com/sharkdp/hyperfine) (mean of 10+ runs; 2 runs for the huge repo), Apple Silicon, `zig build -Doptimize=ReleaseFast`. Reproduce with `test/bench.sh REPO LABEL PATH`.

**comanda** — 22MB `.git`, 6.6k objects, 544 refs:

| benchmark | alternative | git-weight | result |
|---|---|---|---|
| `summary` | git-sizer (194ms) | 125ms | **1.5× faster** |
| `changed` | `git diff --quiet` (10ms) | 7ms | **1.5× faster** |
| `packs` | `git verify-pack` (129ms) | 87ms | **1.5× faster** |
| `unreachable` | `git fsck --unreachable` (207ms) | 122ms | **1.7× faster** |

**ollama** — 84MB `.git`, 50k objects, 7k commits:

| benchmark | alternative | git-weight | result |
|---|---|---|---|
| `summary` | git-sizer (228ms) | 142ms | **1.6× faster** |
| `changed` | `git diff --quiet` (10ms) | 9ms | **1.2× faster** |
| `packs` | `git verify-pack` (1242ms) | 14ms | **91× faster** |

**homebrew-core** — 949MB `.git`, 2.5M objects, 595k commits:

| benchmark | alternative | git-weight | result |
|---|---|---|---|
| `summary` | git-sizer (144s) | 47s | **3.1× faster** |
| `changed` | `git diff --quiet` (17ms) | 8ms | **2.1× faster** |
| `packs` | `git verify-pack` (62s) | 342ms | **181× faster** |
| `largest` | rev-list + cat-file pipeline (45s) | 49s | parity |

Remaining gaps: `explain` trails `git log --all -- <path>` (its history and retention phases are still sequential), and `largest` is at parity with the `git rev-list --objects --all | git cat-file --batch-check` pipeline — though both plumbing commands compute strictly less (no physical sizes, retention, or reachability). Closing those is the roadmap:

- **Parallel `explain` phases** — per-ref retention walks and commit-history analysis shard like the rest.
- **Zero-copy payload reads** — borrowed cache entries instead of copy-on-hit.
- **System zlib option** — the pure-Zig inflater trades a little speed for zero dependencies.

Performance is a feature: every command reports per-phase timings and peak RSS with `--verbose`, and regressions are meant to be caught with `test/bench.sh`.

## Development

```sh
zig build          # debug build
zig build test     # unit tests
test/verify.sh     # integration checks against Git plumbing (uses git as a test oracle)
test/bench.sh REPO LABEL PATH [heavy|huge]  # benchmark against git plumbing and git-sizer (needs hyperfine, git-sizer)
```

## Status and roadmap

Maintainers: see [Releasing](docs/releasing.md) for the GitHub Actions and Homebrew pipeline.

**v0.7** (current): storage forensics (`summary`, `largest`, `explain`, `packs`,
`dupes`, `growth`, `refs`, `unreachable`, `check`) plus the experimental code
scoring commands (`complexity`, `pr`, including Terraform and SQL domain
signals), on top of a bounded worker pool (`--threads N`, default CPU count):
parallel whole-store passes and a parallel history tree walk with deterministic
output, a shared thread-safe delta-base payload cache, memoized delta-chain
resolution, and lazy store indexing.

Known limitations:

- SHA-256 repositories are not yet supported
- Windows is not yet supported

Planned:

- **v1.0**: SHA-256 support, parallel `explain` phases, zero-copy payload reads, full "why is this still here?" story per spec

See `spec.md` (in the project repository) for the full product definition.

## License

MIT
