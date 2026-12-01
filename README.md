# Parallel DB-upgrade orchestrator

A headless, RAM-budgeted scheduler that runs many database upgrades concurrently on one machine,
classifies each as pass or fail, and automatically retries the ones that do not pass. It coordinates
throwaway containers across four engines (MySQL, PostgreSQL, SQL Server, Oracle), one imported
database per upgrade, and a shared search service, while staying inside a memory budget so a laptop
does not fall over.

> This is a generalized, sanitized extract of an internal tool. The engine workers (Docker
> containers, dump import, the vendor upgrade client) are specific to private data and infrastructure,
> so they are replaced here by a small mock (`lib_workers.sh`) that simulates the work. There is no
> real customer data, no credentials, and no internal references in this repository. The interesting
> part, the orchestration, is real.

## Why it exists

Validating that a batch of databases all survive a product upgrade used to mean running one upgrade
at a time, or hand-launching many by hand and babysitting them. Doing it in parallel is not just
"run them all at once": a single box has finite memory, database engines have very different resource
profiles, some engines cannot safely run two upgrades at once, and any individual upgrade can flake
for transient reasons. This orchestrator encodes those constraints so a full batch runs unattended
and lands in a clean pass/fail report.

## How it works

### RAM-budgeted admission

The scheduler computes a memory budget once at startup from the host, subtracts a reservation for the
shared search service and one per active engine, and admits a job only when its cost (heap plus
overhead) fits the remaining budget. Engine reservations are charged once and held for the run. A
`--dry-run` prints the plan as admission "waves" without starting anything, so you can see how a batch
will schedule before committing to it.

### Linux and macOS

The same scripts run on Linux and macOS (bash 4 or newer; on a Mac, `brew install bash`). The few
things that differ between the two, such as reading total and free memory, file times and date math,
live in `lib_platform.sh`. On macOS the budget splits into two pools, because Docker Desktop runs
every container inside a VM with a fixed memory size: engine reservations are admitted against
Docker's memory, and the upgrade JVMs, which run on the Mac itself, against what is left of the
host. A batch also keeps the Mac awake until it finishes.

### Per-engine concurrency caps

Global concurrency is capped (default 3), and each engine has its own cap on top of that. Oracle is
hard-capped at 1 because the free engine used for validation is memory-constrained and does not
tolerate two concurrent upgrades. The caps and the budget together decide what runs when.

### Auto-retry of not-green databases

Most non-pass results in this kind of work are transient: an import race, search-service timing, a
container starved under load, or an import that silently produced an empty database. After the main
pass, every database that is not PASS (FAIL, UNKNOWN, or did-not-start) is re-run in place, serially,
while the box is now idle, up to `BATCH_RETRIES` times. A job that passes on retry flips to PASS in
the final summary; one that keeps failing is a real issue to chase. The demo shows this: the job
`customer-fail-once` fails on its first attempt and passes on the retry.

### Empty-import check

An import can report success and still leave an empty or near-empty database (a truncated archive, a
wrong password that produced no output, a schema remap that matched nothing). The upgrade then fails
much later with an error that points somewhere else entirely. So right after each import, the
scheduler asks the worker for the imported table count and stops the job before the upgrade if it is
below `BATCH_MIN_IMPORT_TABLES` (default 100; a real application schema has several hundred). The job
lands as DID-NOT-START with `import-empty` in the summary notes and goes through the usual retry. If
the count itself cannot be read, the job carries on: the check never blocks on its own hiccup. In the
demo, `customer-empty-once` comes back empty on its first import and passes on the retry.

### SQL Server NULL-key backfill

SQL Server treats NULLs as equal in a UNIQUE index, while MySQL, PostgreSQL and Oracle allow many.
When an upgrade adds a unique index on `(tenantId, key)` to a table whose older rows have no key, the
same data upgrades cleanly everywhere except SQL Server, where the index fails with a duplicate-key
error. `lib_sqlserver.sh` fixes the data right after the restore: it finds the named tables in any
schema and gives each NULL or empty key a unique value, before the upgrade ever sees it. On a failure
it warns and lets the import continue. `SQLSERVER_BACKFILL_NULL_KEYS=0` turns it off.

### File store archives

Most customers send only a database dump, so those upgrades run without stored files and with the
upgrade's file store check off. Some also send their file store (uploaded documents) as a zip. Leaving
it out would hide the upgrade steps that read stored files, so `lib_files.sh` maps those customers to
their archive: the zip is unpacked into the bundle before the upgrade, and the check is on for that run
only. Every other database keeps it off. `UPGRADE_FILES=0` runs them all database-only.

### Disk watch

Disk runs out as quietly as memory does: a full disk mid-import crashes the database engine instead of
failing the job cleanly. The scheduler checks free disk on every pass of its loop, writes it to the run
log and `batch-runs/<ts>/disk.log` every 5 minutes (`BATCH_DISK_LOG_SECS`), and when free disk drops
below `BATCH_MIN_FREE_GB` (default 25) it stops admitting jobs the same way Ctrl-C does. Running jobs
finish, queued ones are recorded did-not-start with the reason, and the summary is written as usual.
The log also records how low disk went, so the next batch can be sized from a real number. When the
toolkit runs from inside a Linux disk image (a loop-mounted file, for example a compressed Btrfs image
on an ext4 laptop), the free space it sees is the image's, not the real disk's, so `lib_platform.sh`
also finds the disk that holds the image file and the watch uses the smaller number.
`BATCH_HOST_DISK=<dir>` adds another folder to check.

### Dump-name resolution

Real dump files are named inconsistently across machines. The catalog's dump field accepts a glob, and
a git-ignored `dumps.local` file lets each machine map a database id to its actual filename without
editing the shared catalog. A name that matches nothing is reported, and a glob that matches more than
one file is reported as ambiguous rather than guessed.

Dumps also arrive still compressed. If the catalog names `foo.sql` and only `foo.sql.7z`, `.gz`,
`.zip` or `.zst` is present (or `foo.bak.7z` / `foo.bak.zst` for a SQL Server backup, `foo.dmp.zst` for
an Oracle export), the compressed file is used as-is and streamed into the database, so nobody has to
extract or rename anything first.

Storing dumps as zstd is the cheap way to save disk. Plain SQL dumps and SQL Server backups shrink by
85 to 99%, and zstd decompresses at several GB/s, far faster than any engine imports rows, so a
compressed dump imports as fast as an uncompressed one.

### Password-protected dumps

Shared dumps are often 7z archives with encrypted headers, each with its own password. A headless batch
cannot answer a password prompt, so `lib_dumps.sh` looks the password up from the environment by
filename: `DUMPS_<NAME>_7Z_PASSWORD`, where `<NAME>` is a word from the dump's filename, matched ignoring
case and punctuation, with the longest match winning (so `DUMPS_CUSTOMER_C_7Z_PASSWORD` beats a broader
`DUMPS_CUSTOMER_7Z_PASSWORD` for `customer-c.bak.7z`). `DUMPS_7Z_PASSWORD` is the fallback. With no
password the import fails immediately instead of hanging the run.

### Version-driven database sets

A bundle version selects which set of databases to validate via `release_sets.conf`, so one parameter
drives both the artifact and the set. `make_manifest.sh` builds a run manifest from the catalog,
including only entries whose dump is present, with `--only` and `--skip` to scope a run.

### Versioned runs

The toolkit version lives in `VERSION`, with a git tag per version. Every run records the version and
the commit it ran from (e.g. `v3.9.2 (1a2b3c4)`) in `batch-runs/<ts>/toolkit.txt`, the run banner, the
summary, and `status_batch.sh` output, with a `+local-changes` suffix when tracked files had
uncommitted edits. When two people compare results, that line says whether they ran the same logic.

### Status and triage

`status_batch.sh` prints a per-database status snapshot at any time, mid-run or after (PASS, FAIL,
RUNNING, QUEUED, did-not-start), plus a one-line summary for CI. The design also includes deterministic
failure triage that fingerprints failures into a report, with no LLM or tokens involved.

## Try the demo

No Docker and no data needed. The workers are mocked, so this runs on Linux or macOS with bash 4 or newer.

```bash
# see the plan (nothing runs)
BATCH_RUN_TS=$(date +%Y%m%d-%H%M%S) ./batch_upgrade.sh --dry-run sample.manifest

# run the mock batch end to end (watch customer-fail-once fail and customer-empty-once get stopped
# by the empty-import check, then both pass on the retry)
./demo.sh

# per-database status of the most recent run
./status_batch.sh
```

## File tour

| File | Role |
|---|---|
| `batch_upgrade.sh` | The scheduler: budget, admission, concurrency, retry, summary. |
| `lib_workers.sh` | Mock engine workers for the demo (the real ones are internal). |
| `lib_dumps.sh` | Per-dump 7z password lookup and streaming decompression for compressed dumps. |
| `lib_sqlserver.sh` | SQL Server post-restore fix-up: unique values for NULL keys before a unique index. |
| `lib_files.sh` | File store archives that come with some dumps, unpacked into the bundle before the upgrade. |
| `lib_platform.sh` | The Linux and macOS differences: memory, free disk (including under a disk image), file times, date math, a bash 4 check. |
| `lib_version.sh` | Toolkit version plus commit, stamped into every run. |
| `lib_diagnostics.sh` | Result classification and error-blurb extraction from an upgrade log. |
| `make_manifest.sh` | Builds a run manifest from the catalog: version sets, `--only`, `--skip`, dump resolution. |
| `status_batch.sh` | At-a-glance per-database status of a run, plus `--oneline` for CI. |
| `run_gaps.sh` | Retry the not-green databases from earlier runs. |
| `sample.manifest` | Fake catalog for the demo. |
| `release_sets.conf` | Version-to-set mapping (fake sets). |
| `dumps.local.example` | Template for per-machine dump-name overrides. |
| `demo.sh` | Runs the mock batch with demo-appropriate settings. |

## Notice

Internal working tooling. All rights reserved, no license granted.
See `NOTICE.md`.
