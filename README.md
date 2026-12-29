# Agent Chaos Lab

A deterministic **software-factory release confidence gate** and **native macOS Metal agent-trace replay workbench**, written in Anomaly's [Blood](https://github.com/anomalyco/blood) language (pinned to **`v0.0.24`**). It binds schema-v1 check receipts to an exact Git revision to catch stale green runs (`HOLD`, exit `3`), enforces current-revision failures (`BLOCK`, exit `1`), and replays fictional multi-agent failure scenarios against six independent protocol invariants.

> **Scope & honesty:** All simulation traces are synthetic (`simulated: true`). This project is **not** a production agent runner, sandbox, live hosted CI service, or security enforcement tool. Release-gate parity tests compare a clean local environment against simulated CI environment variables (`CI=true GITHUB_ACTIONS=true GITHUB_WORKFLOW=release-gate`), not a live hosted CI deployment. The gate is a local format and policy check — receipts are only as trustworthy as their producer, with **no cryptographic attestation, producer authentication, or signing**, and `run-junit`'s two-snapshot Git check cannot detect temporary repository changes made and restored before post-run inspection. Blood `v0.0.24` is early pre-alpha with no backward-compatibility guarantee before 1.0, known ownership-checker gaps, and unaudited cryptography/TLS.

---

## The Concrete Problem

When automated checks run asynchronously or agents edit a branch after a test run, a naive **"latest status is green"** check silently approves broken code:

1. **Commit `A` passes tests.** Passing receipts are saved for commit `A`.
2. **A follow-up edit lands commit `B`.** Tests are not re-run (or stale receipts from `A` are replayed against `B`).
3. **Naive status logic approves `B`.** Every required check's most recent receipt still reads `passed`, even though it never tested `B`.
4. **Revision-Bound Gate fails closed.** It checks every required check against candidate `HEAD`, policy, producer allowlist, cleanliness, and uniqueness with precedence **`Block > Hold > Allow`**:
   - Stale / unbound / mismatched-SHA / missing / duplicate-ID / unknown evidence → **`HOLD` (exit `3`, `WrongRevisionStale`, etc.)**
   - Current-revision failure, conflicting receipts, dirty candidate tree, or invalid candidate policy → **`BLOCK` (exit `1`, `CheckFailed`, etc.)**
   - Clean `HEAD` where every required check has exactly one eligible passing receipt for that exact SHA → **`ALLOW` (exit `0`, `AllRequiredChecksPassed`)**

A companion **Chaos Replay** mode (`chaos.sim`) applies the same determinism-first discipline to fictional agent orchestration: seven fault scenarios (`normal_pass`, `quota_exhaustion`, `delayed_service`, `worker_crash`, `duplicate_completion`, `conflicting_writes`, `budget_exhaustion`) audited by an independent six-invariant trace verifier, alongside a separate bounded single-task finite-state protocol model (`pkg/verify`).

---

## Architecture & Release-Gate Flow

![Agent Chaos Lab Revision-Bound Release Gate Flow](docs/diagrams/release-gate-flow.svg)

*Original standalone SVG ([`docs/diagrams/release-gate-flow.svg`](docs/diagrams/release-gate-flow.svg)) designed for crisp legibility on both light and dark pages with zero external assets, scripts, or `<foreignObject>`. See [`docs/factory-architecture.md`](docs/factory-architecture.md) for the complete schema-v1 contract, strict JSON parser rules, producer-adapter hardening, and comparison against Existing CI, OpenTelemetry, and Agent Traces.*

---

## Native macOS Metal Workbench — Real Captures (`2560 × 1640` Retina)

All screenshots below are genuine headless Apple Silicon Metal + CoreText renders captured directly from `chaos.app.main` (`1280 × 820 @ 2x` = `2560 × 1640` RGBA PNG), verified byte-identical across re-renders (`cmp -s` exit `0`). No mockups, stock graphics, or edited images are used.

### Release Gate — Stale Replay vs. Matched Pass (Fictional Ledger Demo)

| Stale Replay Held (`stale_after_change`) | Matched Run Allowed (`current_pass`) |
| --- | --- |
| ![Stale rev1 receipts replayed against rev2 return HOLD exit 3](docs/screenshots/release_gate_stale_hold.png) | ![Matching rev3 receipts return ALLOW exit 0](docs/screenshots/release_gate_current_pass.png) |
| **`HOLD · EXIT 3`** — `rev1` (`0631cedf`) receipts replayed against `rev2` (`93c142f0`). Naive latest-status logic says `ALLOW`; Blood Gate catches `WrongRevisionStale`. | **`ALLOW · EXIT 0`** — Fixed `rev3` (`88639a51`) with clean matching `unit-tests` and `demo-review` receipts (`AllRequiredChecksPassed`). |

### Local vs. Simulated-CI Parity — Stale `A` at `B` vs. Current Pass

| Stale Commit `A` at Commit `B` (`stale_a_at_b`) | Matching Execution-Bound Commit `C` (`current_pass`) |
| --- | --- |
| ![Stale Commit A JUnit replayed at Commit B returns HOLD exit 3](docs/screenshots/parity_stale_a_at_b_hold.png) | ![Matching execution-bound Commit C run returns ALLOW exit 0](docs/screenshots/parity_current_pass.png) |
| **`HOLD · EXIT 3`** · `#cb0a78a2798e27dc` — Local receipt directory replaying commit `A` evidence against commit `B`. Matches simulated CI output byte-for-byte. | **`ALLOW · EXIT 0`** · `#464d0f0eddadca94` — Execution-bound `run-junit` + review on commit `C`. Raw producer `summary` and `origin` strings never enter UI or Markdown. |

### Mission Control — Agent Fault Injection & Verified Recovery (`quota_exhaustion`, seed `42`)

| Mid-Fault (`--step fault`, step `04/20`) | Verified Recovery (`--step end`, step `20/20`) |
| --- | --- |
| ![Mission Control Mid-Fault — Quota Exhaustion seed 42](docs/screenshots/mission_control_fault.png) | ![Mission Control Verified Recovery — Quota Exhaustion seed 42](docs/screenshots/mission_control_recovered.png) |
| `Worker Alpha` hits a simulated quota fault holding `sim/core` (`T-1 r0`). `Scenario Outcome` reads `FAULT ACTIVE`, kept strictly separate from `Verification & Invariants: 6 / 6`. | After backoff and failover to `Worker Beta`, both tasks commit under Reviewer Gate provenance with zero overlapping leases. Outcome: `RECOVERED`, hash `#9284cfa492f4a8f5`, budget `1/4`. |

---

## Decision Contract & Verified Evidence

### Release Gate Exit Codes — Single Evaluation (`--gate` / `--gate-dir`, `Block > Hold > Allow`)

| Exit Code | Decision | Trigger summary |
| ---: | --- | --- |
| `0` | **Allow** | Zero `Block` or `Hold` reasons; clean `HEAD` and one eligible passed receipt per required check (`AllRequiredChecksPassed`) |
| `1` | **Block** | `CandidateDirtyTree`, `InvalidCandidatePolicy`, `CheckFailed`, or `ConflictingCheckReceipts` (overrides stale/duplicate `Hold`) |
| `3` | **Hold** | Missing, stale (`WrongRevisionStale`), wrong project/source, dirty receipt tree, wrong producer/kind, duplicate ID/check, interrupted/unknown/unbound, unsupported schema, or malformed receipt |
| `2` | **Error** | CLI usage error, IO failure, malformed JSON syntax, invalid UTF-8, symlink/non-regular `.json` entry in `--gate-dir`, missing fixture, or output-path collision |

> **Bundle verification (`--gate-bundle`):** evaluates every case against its declared expected decision and exit code, returning `0` when all cases match (including expected `HOLD` and `BLOCK` cases), `1` on any expectation mismatch, or `2` on usage, IO, or malformed JSON errors.

### Verified Evidence Summary (macOS 27.3 arm64, Blood `v0.0.24`)

| Verification layer | Measured result | Key receipts |
| --- | --- | --- |
| **Blood check, tests & lint** | **`57 / 57` passed**, `0` lint findings | `ok: check`; `15` `chaos.sim` (`3` model + `12` sim/verifier/property) + `29` `chaos.gate` + `13` `chaos.app`; `0` failed, skipped, or refused |
| **Finite-state model (`pkg/verify`)** | **Safety & liveness proved**, `3 / 3` mutants caught | `Safety Proved: states=40 edges=92 depth=8 zero_budget_halt=true retry_limit_halt=true`; `Liveness Proved: states=40 edges=92 depth=7 sccs=30 fair=0` (negative control without weak fairness returns `Violated`); `verify.assert_all_break` catches `BrokenOverlapModel`, `BrokenStaleCommitModel`, `BrokenResurrectionModel` |
| **CLI scenarios & planted faults** | **`7 / 7` scenarios**, **`6 / 6` planted violations** | `--verify-all`: all `7` pass `6` invariants (`replay=true \| hash_diverge=true \| timing_diverge=true`), including `budget_exhaustion` (`HaltedUnrecoverable` + `passed=true`); `--check-planted`: `6/6` exact invariant IDs; `quota_exhaustion` seed `42` = `#9284cfa492f4a8f5` vs seed `99` = `#e9d9c9c6fcacab63` |
| **Fictional-ledger demo & isolation** | **`5 / 5` bundle cases**, isolation `PASS` | [`scripts/run_factory_demo.sh`](scripts/run_factory_demo.sh) regenerates [`fixtures/factory_demo_bundle.json`](fixtures/factory_demo_bundle.json) byte-identically; [`scripts/test_factory_demo_isolation.sh`](scripts/test_factory_demo_isolation.sh) confirms an unrelated temp Git repo and staged work stay untouched under polluted `GIT_*` env |
| **Drop-in offline adapters (`PYTHONOPTIMIZE=1`)** | **`11 / 11` adapter groups passed** | `candidate-clean`, `index-preserved`, `candidate-dirty`, `policy-validation`, `junit-mapping`, `junit-dtd-rejected`, `privacy-review`, `github-checks`, `git-isolation`, `run-junit`, `cli-gate-dir-e2e` (explicit `if not (...): raise SystemExit(...)` checks survive `-O`) |
| **Local vs. simulated-CI parity (`PYTHONOPTIMIZE=1`)** | **`3 / 3` parity scenarios passed** | Byte-identical JSON, PR Markdown, exit code, and `report_hash_hex` across clean local env and simulated `CI=true GITHUB_ACTIONS=true GITHUB_WORKFLOW=release-gate`: `stale` exit `3` (`cb0a78a2798e27dc`), `fail` exit `1` (`50b1a98fc36fab06`), `pass` exit `0` (`464d0f0eddadca94`); injected CI Markdown divergence rejected (`exit 1`) |
| **Native Metal renders (`1280×820@2x`)** | **`6 / 6` PNGs byte-identical on re-render** | `mission_control_fault.png` (`531K`, `128q/202t/132s`, `5360 us` / re-render `3453 us`), `mission_control_recovered.png` (`529K`, `128q/202t/156s`, `2221 us` / re-render `2245 us`), `release_gate_stale_hold.png` (`524K`, `73q/138t/0s`, `2809 us`), `release_gate_current_pass.png` (`443K`, `63q/119t/0s`, `2116 us`), `parity_stale_a_at_b_hold.png` (`506K`, `69q/134t/0s`, `2184 us`), `parity_current_pass.png` (`431K`, `59q/115t/0s`, `2084 us`) |

---

## Integrated Companion Demo (`revctx` × `Agent Chaos Lab`)

A standalone MIT-licensed offline companion demo pairs this repository (`46a23f0418ed3b1fa2d5c00318f79c05a7ede936`) with published [`wanony/revctx`](https://github.com/wanony/revctx) (`d9b3874cc6672cd1985351a4347f3a68bf5130b4`) on a purpose-built Python package (`quota-budget-calc`, zero private/client code):

- **Companion repository:** [`wanony/agent-chaos-revctx-demo`](https://github.com/wanony/agent-chaos-revctx-demo) (pinned commit [`44b4951c0f17cf7d2b9cafe93f3c9f9381476b96`](https://github.com/wanony/agent-chaos-revctx-demo/tree/44b4951c0f17cf7d2b9cafe93f3c9f9381476b96))
- **Walkthrough video (23s, `1920×1080` H.264, `623,873` bytes):** [release `v0.1.0-demo`](https://github.com/wanony/agent-chaos-revctx-demo/releases/tag/v0.1.0-demo) · [direct MP4 download](https://github.com/wanony/agent-chaos-revctx-demo/releases/download/v0.1.0-demo/revctx-agent-chaos-lab-demo-walkthrough.mp4) (`sha256: 71e6fc45a0a61452ce53359af48bea0ce711f6d521b5eb9e264e68bbe0095162`)

| Demo stage | Observed behavior | Exit | `report_hash_hex` |
| --- | --- | ---: | --- |
| **1 — Baseline (`Commit A`)** | Genuine `revctx` MCP pinned queries (`resolved_oid == ec37ebf1`, `blob_oid == c1060150`) + `8/8` real `unittest` passes + `scripted-review` fixture | `0` (`ALLOW`) | `9fcb07cdd063cb86` |
| **2 — Regression (`Commit B`)** | Uncommitted dirty edit excluded from `Commit A` pinned read (`repo_root_mismatch` on linked worktree); `2/10` real test failures on `6d71d768` override stale `Commit A` pass | `1` (`BLOCK`) | `73c5a61974d09da8` |
| **3a — Stale replay (`Commit C`)** | Actual stale `Commit A` passing receipts replayed against fixed `Commit C` (`c97b514f`, new `blob_oid == 64ec4048`) refused (`WrongRevisionStale`) | `3` (`HOLD`) | `f878eab953d0fef3` |
| **3b — Unbound XML (`Commit C`)** | Pre-existing `Commit A` XML imported via `from-junit` (no `--repo`) downgraded to `unknown` | `3` (`HOLD`) | `00d0186db9fc003f` |
| **4 — Fresh run (`Commit C`)** | Execution-bound `10/10` real `unittest` passes on exact `Commit C` (`c97b514f`) + `scripted-review` fixture | `0` (`ALLOW`) | `e090a4d3a38d3305` |

> **Demo caveats & disclosure:** `revctx` MCP queries, stdlib `unittest` runs via `run-junit`, and `chaos.gate` evaluations execute live; `scripted-review` (producer `scripted-fixture`) receipts are **scripted synthetic fixtures** satisfying the two-check demo policy, not independent reviews. This offline example does **not** claim live model agents, production CI, cryptographic security attestation, sandboxing (`allow_ffi: true` and two-snapshot `run-junit` are not sandboxes), or production safety (bounded model checking ≠ production security; Blood `v0.0.24` is early pre-alpha).

---

## Reproducible Quick Start & Demo

### 1. Install pinned Blood `v0.0.24`

Verified on macOS Apple Silicon (`macos-arm64`) with Xcode Command Line Tools 16.3+ (measured on macOS 27.3 arm64, Apple clang 21.0.0). [`package.lock`](package.lock) pins all 11 dependencies (`verify`, `ui`, `motion`, plus transitive `abi`, `color`, `gpu`, `ui.authority`, `ui.doc`, `ui.handoff`, `ui.render_plan`, `ui.tokens`) at `refs/tags/v0.0.24` (`41b020de0f8213cccfbd1d538d937ca0eb4b9c1a`).

```sh
curl -fsSL https://raw.githubusercontent.com/anomalyco/blood/v0.0.24/tools/install/install.sh -o /tmp/blood-install.sh
less /tmp/blood-install.sh
sh /tmp/blood-install.sh --version 0.0.24
rm -f /tmp/blood-install.sh
export PATH="$HOME/.blood/bin:$PATH"
blood --version
```

> **macOS `v0.0.24` package fetch note:** If `/usr/bin/git` returns HTTP 400 from GitHub on Blood's `blob:none` partial-clone batch request, populate `~/.cache/blood/v1/pkgs/git/a948e0a4bcb56f2d5d34c30dcbf9486f04fd9b066d1fc6bfe72ab50f6a1551a6.git` with `git clone --bare --depth 1 --branch v0.0.24 --single-branch https://github.com/anomalyco/blood.git` and run `blood pkg add --offline` / `blood pkg lock --offline`.

### 2. Run checks, factory demo, adapter suite & simulated-CI parity

Run Blood commands **sequentially** in one workspace (concurrent invocations can fail with `source was superseded by a newer owner`):

```sh
export PATH="$HOME/.blood/bin:$PATH"
blood check && blood test --show-output && blood lint

blood build chaos.cli.main -o /tmp/agent-chaos-cli
/tmp/agent-chaos-cli --list && /tmp/agent-chaos-cli --verify-all && /tmp/agent-chaos-cli --check-planted

# Regenerate fictional-ledger bundle into /tmp and verify against committed fixture
./scripts/run_factory_demo.sh --cli /tmp/agent-chaos-cli --out /tmp/factory_demo_bundle.json
diff -u fixtures/factory_demo_bundle.json /tmp/factory_demo_bundle.json
./scripts/test_factory_demo_isolation.sh --cli /tmp/agent-chaos-cli --fixture fixtures/factory_demo_bundle.json
/tmp/agent-chaos-cli --gate-bundle fixtures/factory_demo_bundle.json

# Run stdlib-only adapter checks (11 groups) and local vs. simulated-CI parity suite (3 scenarios) under -O
PYTHONPYCACHEPREFIX=/tmp/acl-pycache python3 -m py_compile scripts/acl_receipt.py scripts/run_unittest_junit.py
PYTHONOPTIMIZE=1 ./scripts/test_dropin_adapters.sh --cli /tmp/agent-chaos-cli
PYTHONOPTIMIZE=1 ./scripts/verify_local_ci_parity.sh --cli /tmp/agent-chaos-cli
```

### 3. Drop-in local workflow (any repo, any agent harness, or CI job)

[`scripts/acl_receipt.py`](scripts/acl_receipt.py) normalizes checks into schema-v1 JSON with built-in privacy scrubbing (common credential patterns, emails, and POSIX/Windows user home paths) and isolated read-only Git inspection. Always prefer **`run-junit`** for JUnit tests: it captures `HEAD` and cleanliness before and after `subprocess.run(..., shell=False)`, clears inherited `GIT_*` overrides, requires an absolute `--junit-out` path outside protected repository roots, refuses symlinks/aliases/hardlinks/FIFOs, unlinks stale XML and `--out` receipt files pre-run, marks mid-run `HEAD` drift as `unbound-checkout-drift` / `unknown` regardless of command exit code, records a dirty receipt if working-tree cleanliness changes without `HEAD` drift, and otherwise forces `failed` on non-zero command exit. **`from-junit`** intentionally never accepts `--repo` or stamps live `HEAD`, always emitting `unbound-imported-junit` (`working_tree_clean: false`) and downgrading non-failing XML to `unknown` (`HOLD`, exit `3`).

```sh
# 1. Build CandidateSpec from policy JSON + read-only Git HEAD
./scripts/acl_receipt.py candidate --repo . --policy fixtures/adapters/policy.json --out /tmp/cand.json

# 2a. Execution-bound JUnit capture (preferred)
./scripts/acl_receipt.py run-junit --repo . --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out /tmp/unit.xml --out /tmp/receipts/01_junit.json -- \
  ./scripts/run_unittest_junit.py --start-dir demo/fictional-ledger --junit-out /tmp/unit.xml

# 2b. Unbound import of pre-existing JUnit XML (non-failing XML always yields HOLD / unknown)
# ./scripts/acl_receipt.py from-junit --project-id fictional-service --check-id unit-tests \
#   --producer junit --source-origin local-ci-demo --junit fixtures/adapters/junit_pass.xml --out /tmp/receipts/01_junit.json

./scripts/acl_receipt.py from-review --repo . --project-id fictional-service --check-id peer-review \
  --producer reviewer --source-origin local-ci-demo --status passed --summary "Clean review" --out /tmp/receipts/02_review.json
./scripts/acl_receipt.py from-gh-checks --project-id fictional-service --check-id gh-ci \
  --producer github-actions --source-origin local-ci-demo --input fixtures/adapters/gh_checks_pass.json --out /tmp/receipts/03_gh.json

# 3. Evaluate sorted regular .json receipts (refuses symlinks/non-regular entries)
# fixtures/adapters/gh_checks_pass.json uses synthetic head_sha "abc123", so against live HEAD this returns
# HOLD (exit 3, WrongRevisionStale). To observe ALLOW (exit 0), generate a matching check-runs export for HEAD:
#   printf '{"check_runs":[{"head_sha":"%s","status":"completed","conclusion":"success"}]}\n' "$(git rev-parse HEAD)" > /tmp/gh_head.json
#   ./scripts/acl_receipt.py from-gh-checks --project-id fictional-service --check-id gh-ci \
#     --producer github-actions --source-origin local-ci-demo --input /tmp/gh_head.json --out /tmp/receipts/03_gh.json
/tmp/agent-chaos-cli --gate-dir --candidate /tmp/cand.json --receipt-dir /tmp/receipts --out /tmp/report.json --markdown /tmp/report.md
```

CLI gate forms: `--gate --candidate <path> --receipts <path> [--out <path>] [--markdown <path>] [--json]`, `--gate-dir --candidate <path> --receipt-dir <dir> [--out <path>] [--markdown <path>] [--json]`, and `--gate-bundle <path> [--out <path>]`.

### 4. Launch the native macOS Metal desktop app

```sh
blood build chaos.app.main -o /tmp/agent-chaos-lab

# Release Gate workbench (bundle or local candidate + receipt dir/file)
/tmp/agent-chaos-lab --mode gate --gate-bundle fixtures/factory_demo_bundle.json --case stale_after_change
# /tmp/agent-chaos-lab --mode gate --gate-candidate /tmp/cand.json --gate-receipt-dir /tmp/receipts

# Chaos Replay Mission Control
/tmp/agent-chaos-lab --scenario quota_exhaustion --seed 42

# Export deterministic simulation trace JSON
/tmp/agent-chaos-cli --scenario quota_exhaustion --seed 42 --out /tmp/quota_trace.json
```

Startup flags: `--mode sim|gate`, `--scenario <slug>`, `--seed <u64>`, `--step <k|fault|end>`, `--gate-bundle <path>` (mutually exclusive with `--gate-candidate <path>` paired with `--gate-receipt-dir <dir>` or `--gate-receipts <path>`), `--case <slug|index>`, `--reduced-motion`, plus host flags `--headless-render <png>` and `--frames <n>` (live window smoke test launched cleanly until terminated; `--frames` auto-exits in headless mode only).

| Mode | Shortcuts |
| --- | --- |
| **Both modes** | `Tab` switch `Chaos Replay` ↔ `Release Gate` · `m` toggle reduced motion · `q` / `Escape` quit |
| **Release Gate** | `Left` / `Right` prev/next case · `1`–`5` jump to case · `d` re-evaluate & verify `report_hash_hex` |
| **Chaos Replay** | `Space` play/pause · `Left` / `Right` step · `r` reset · `f` first fault · `e` end · `d` verify replay hash · `1`–`7` scenario · `[` / `]` seed |

---

## Workspace Architecture & Domain Reference

### Package & Script Capabilities

| Path | Package / Role | Capabilities / Notes |
| --- | --- | --- |
| `packages/sim` | `chaos.sim` — deterministic state machine, `verifier.blood`, `snapshot_at`, planted violations | `caps: []` (tests: `test_caps: [.Fs, .Scheduler, .Stdio]`, `test_deps: [verify]`) |
| `packages/gate` | `chaos.gate` — schema-v1 parser, fail-closed evaluator, PR Markdown reporter, fallback fixtures | `caps: []` (tests: `test_caps: [.Fs, .Stdio]`); exposes bounded `CheckObservation` only (no raw `summary`/`origin`) |
| `packages/cli` | `chaos.cli` — `TraceStore.Fs`, `--list`, `--verify-all`, `--check-planted`, `--gate`, `--gate-dir`, `--gate-bundle`, `--markdown` | `caps: [.Fs, .Stdio, .Env]` |
| `packages/app` | `chaos.app` — native macOS Metal + CoreText UI (`pkg/ui` + `motion`), topology canvas, swimlane timeline, gate compare view | `caps: [.Stdio, .Clock, .Fs, .Env]`; `allow_ffi: true`, `allow_callbacks: ["blood_ui_live_relayout_cb"]` |
| [`scripts/acl_receipt.py`](scripts/acl_receipt.py) | Offline producer adapters (`candidate`, `run-junit`, `from-junit`, `from-review`, `from-gh-checks`) & privacy scrubber | Stdlib-only Python; never executes commands from receipts |
| [`scripts/run_unittest_junit.py`](scripts/run_unittest_junit.py) | Stdlib-only `unittest` JUnit XML writer with isolated bytecode cache & `O_NOFOLLOW`/`O_EXCL` output protections | Refuses symlink targets, hardlinks, FIFOs, and parent swaps |
| [`demo/fictional-ledger/ledger.py`](demo/fictional-ledger/ledger.py) | Fictional Python ledger fixture & [`test_ledger.py`](demo/fictional-ledger/test_ledger.py) used by [`scripts/run_factory_demo.sh`](scripts/run_factory_demo.sh) | Isolated temp Git repo with cleared `GIT_*` overrides |
| [`fixtures/scenarios.json`](fixtures/scenarios.json) | Canonical 7-scenario catalog plus [`fixtures/sample_quota_recovery_trace.json`](fixtures/sample_quota_recovery_trace.json) & [`fixtures/factory_demo_bundle.json`](fixtures/factory_demo_bundle.json) | Synthetic offline fixtures only |

### Fictional-Ledger Gate Demo Cases (`fixtures/factory_demo_bundle.json`)

| Demo case | Candidate | Naive baseline | Blood Gate result |
| --- | --- | --- | --- |
| `base_pass` | `0631cedf` | `ALLOW` (naive latest) | `ALLOW` (exit `0`, `AllRequiredChecksPassed`) |
| `stale_after_change` | `93c142f0` (replayed `rev1` receipts) | `ALLOW` (naive latest) | `HOLD` (exit `3`, `WrongRevisionStale`) |
| `current_fail` | `93c142f0` (real unittest failure) | `NON-GREEN` | `BLOCK` (exit `1`, `CheckFailed`) |
| `current_pass` | `88639a51` (fixed and re-tested) | `ALLOW` (naive latest) | `ALLOW` (exit `0`, `AllRequiredChecksPassed`) |
| `edge_duplicate_unknown` | `dddddddd` (`SIMULATED EDGE FIXTURE`) | `NON-GREEN` | `HOLD` (exit `3`, `DuplicateReceiptId`, `Passed 0`, `unit-tests` `DUPLICATE`, `demo-review` `UNKNOWN`) |

### Bounded Structured `CheckObservation`

Gate reports, PR Markdown tables, and native UI check cards emit only bounded structured counts (`matched_receipts`, `eligible_receipts`, `rejected_receipts`), normalized `observed_status` (`"" | "passed" | "failed" | "interrupted" | "unknown" | "unlisted"`), allowlisted `primary_reason`, and fixed-template `evidence_note`. Raw producer `summary`, `origin`, and unlisted `status` strings are never passed through.

### Simulation Scenarios (`fixtures/scenarios.json`)

`ScenarioOutcome` (`Passed`, `Recovered`, `HaltedUnrecoverable`) describes the simulated run outcome, while `VerificationReport` (`all_passed`, `invariants_checked`, `checks`, `violations`) independently audits the event log so `budget_exhaustion` honestly reports `HaltedUnrecoverable` alongside `6 / 6` invariants verified.

| ID | Scenario | Default seed | Expected outcome | Primary fault / check |
| --- | --- | ---: | --- | --- |
| `normal_pass` | Normal Pass | `42` | `Passed` | Baseline two-task execution (`FailedNeverVerified`) |
| `quota_exhaustion` | Quota Exhaustion | `42` | `Recovered` | `QuotaExhausted` → backoff & failover (`BoundedRetriesAndBudget`) |
| `delayed_service` | Delayed Service | `108` | `Recovered` | `ServiceTimeout` → retry & stale rejection (`RejectStaleRevision`) |
| `worker_crash` | Worker Crash | `77` | `Recovered` | `WorkerCrashed` → lease reclaim & replay (`SingleActiveWriter`) |
| `duplicate_completion` | Duplicate Completion | `204` | `Recovered` | `DuplicateCallbackReceived` suppressed (`AtMostOneCommitPerTask`) |
| `conflicting_writes` | Conflicting Writes | `311` | `Recovered` | Overlapping write & stale commit rejected (`SingleActiveWriter`) |
| `budget_exhaustion` | Budget Exhaustion | `509` | `HaltedUnrecoverable` | `BudgetExhausted` halt with zero commits (`TerminateOnUnrecoverable`) |

The six invariants enforced by [`packages/sim/verifier.blood`](packages/sim/verifier.blood):
1. `SingleActiveWriter` — no overlapping active write leases, no lease turnover/bypass, and matching lease ownership required before verification or commit.
2. `AtMostOneCommitPerTask` — at most one accepted commit per task, plus exact `(worker, task_id, scope, revision, attempt)` matching for duplicate callback suppression.
3. `RejectStaleRevision` — accepted verification/commit must match current task and overlapping scope revisions; retries advance revision and match the scheduled tuple.
4. `FailedNeverVerified` — failed/crashed attempts, missing Reviewer Gate provenance, review-in-flight commits, or unverified work can never be accepted as verified/committed.
5. `BoundedRetriesAndBudget` — trace limits match the scenario plan (`budget_limit`, `max_retries`), retries/dispatches stay within caps, failovers target a distinct worker on the matching scope, and `budget_remaining` matches an independent ledger.
6. `TerminateOnUnrecoverable` — valid accepted halt required when recovery becomes impossible (matching the unresolved failed attempt tuple), zero progress after unrecoverable failure/halt (except lease cleanup), and non-halted traces complete every planned `(task_id, scope)`.

---

## Scope, Limitations & Tradeoffs

| Verified here | Explicitly NOT claimed |
| --- | --- |
| Deterministic synthetic traces (`simulated: true`) & exact JSON replay | Observations of real AI agents, LLM APIs, or production services |
| Bounded `pkg/verify` single-task model (`40` states, `92` edges, weak-fairness liveness) & `3/3` mutants | Full multi-task or real-world concurrency soundness proof |
| Pure local format/policy check (`chaos.gate`, `caps: []`) & deterministic `report_hash_hex` | Cryptographic attestation, signing, producer authentication, or tamper-evident trust |
| Offline parity between clean local env and simulated `CI=true` / `GITHUB_ACTIONS=true` vars | Live hosted CI deployment, GitHub API integration, or external provider enforcement |
| `run-junit` pre/post `HEAD` and cleanliness check + isolated bytecode + `O_NOFOLLOW`/`O_EXCL` outputs | Sandboxing or detection of temporary edits made and restored before post-run inspection |
| Native macOS Metal `pkg/ui` + `motion` desktop app & headless `ui.Scene` tests | Cross-platform desktop/mobile parity, production hardening, or security guarantees |
| Pinned Blood `v0.0.24` (`package.lock`) with explicit pure capability boundaries | Pre-1.0 stability guarantees, ownership-checker completeness, or audited crypto/TLS |

**Key design tradeoffs:** keeping the UI in Blood-native Metal (`pkg/ui` + `motion`) avoids a separate JS/HTML frontend at the cost of macOS arm64 scope; keeping `chaos.sim` and `chaos.gate` pure (`caps: []`) isolates core logic from IO while scoping effects to `chaos.cli` and `chaos.app`; virtual time plus SplitMix64 yields exact reproducibility rather than modelling real network tail latency or wall-clock contention.

---

## License & Attribution

- **License:** MIT License ([`LICENSE`](LICENSE), `Copyright (c) 2026 wanony`). Contributor/agent scope notes live in [`AGENTS.md`](AGENTS.md).
- **Language & dependencies:** Built with Anomaly's [Blood](https://github.com/anomalyco/blood) (`v0.0.24`, locked in [`package.lock`](package.lock) at `41b020de0f8213cccfbd1d538d937ca0eb4b9c1a`, workspace manifest [`workspace.blood`](workspace.blood)).
- **Visual assets:** All six PNG screenshots in `docs/screenshots/` are genuine headless Metal captures from `chaos.app.main`; [`docs/diagrams/release-gate-flow.svg`](docs/diagrams/release-gate-flow.svg) is an original standalone sanitized SVG reusable across light and dark backgrounds.
