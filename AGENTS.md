# Agent Chaos Lab contributor notes

## Scope and honesty

Agent Chaos Lab is an experimental, offline, deterministic simulator and visual replay of fictional agent traces (`simulated: true`). It is not a production agent runner, security enforcement tool, or real concurrency harness. Keep claims tied to code and measured results. Do not present synthetic traces as observations of real agents.

Blood is early pre-alpha: there is no backward-compatibility guarantee before 1.0, known ownership-checker gaps exist, and cryptography/TLS are unaudited. Avoid security or production-safety claims.

Strict release-gate boundaries: never execute commands supplied in input receipts; future producer adapters must scrub secrets, absolute user paths, emails, and raw prompts before schema validation. The gate is a local format/policy check, not cryptographic attestation; receipts are only as trustworthy as their producer. Preserve pre-alpha and non-attestation caveats.

## Workspace

- Blood toolchain is pinned to `v0.0.24` in `workspace.blood` (`export PATH="$HOME/.blood/bin:$PATH"`).
- `chaos.sim` (`packages/sim`) is a pure core (`caps: []`); its tests declare `test_caps: [.Fs, .Scheduler, .Stdio]` and `test_deps: [verify]`.
- `chaos.gate` (`packages/gate`) is a pure release-evidence checker (`caps: []`; tests use `test_caps: [.Fs, .Stdio]`); `chaos.cli` and `chaos.app` depend on it.
- `chaos.cli` (`packages/cli`) declares `caps: [.Fs, .Stdio, .Env]` and provides `TraceStore.Fs`.
- `chaos.app` (`packages/app`) declares `caps: [.Stdio, .Clock, .Fs, .Env]` and uses Blood `ui` (`allow_ffi: true`, `allow_callbacks: ["blood_ui_live_relayout_cb"]`) and `motion`.
- Keep scenario IDs, default seeds, and expected outcomes aligned with `fixtures/scenarios.json`.
- Preserve the distinction between `ScenarioOutcome` (`Passed`, `Recovered`, `HaltedUnrecoverable`) and `VerificationReport` (`all_passed`, `invariants_checked`, `checks`, `violations`).
- The six invariants checked by `packages/sim/verifier.blood` are `SingleActiveWriter`, `AtMostOneCommitPerTask`, `RejectStaleRevision`, `FailedNeverVerified`, `BoundedRetriesAndBudget`, and `TerminateOnUnrecoverable`.

## Verification

Run Blood commands **sequentially** in one workspace. Do not run `blood check`, `blood test`, `blood lint`, or `blood build` concurrently; concurrent ownership can fail with `source was superseded by a newer owner`.

```sh
export PATH="$HOME/.blood/bin:$PATH"
blood check && blood test --show-output && blood lint
```

CLI and native Metal screenshot verification (build binaries to `/tmp/`, never commit binaries or caches):

```sh
blood build chaos.cli.main -o /tmp/agent-chaos-cli
/tmp/agent-chaos-cli --list && /tmp/agent-chaos-cli --verify-all && /tmp/agent-chaos-cli --check-planted
blood build chaos.app.main -o /tmp/agent-chaos-lab
/tmp/agent-chaos-lab --scenario quota_exhaustion --seed 42 --step fault --headless-render docs/screenshots/mission_control_fault.png --frames 4
/tmp/agent-chaos-lab --scenario quota_exhaustion --seed 42 --step end --headless-render docs/screenshots/mission_control_recovered.png --frames 4
```

Software-factory release gate demo, CLI, and workbench checks:

```sh
./scripts/run_factory_demo.sh --cli /tmp/agent-chaos-cli --out fixtures/factory_demo_bundle.json
./scripts/test_factory_demo_isolation.sh --cli /tmp/agent-chaos-cli --fixture fixtures/factory_demo_bundle.json
PYTHONPYCACHEPREFIX=/tmp/acl-pycache python3 -m py_compile scripts/acl_receipt.py scripts/run_unittest_junit.py && ./scripts/test_dropin_adapters.sh --cli /tmp/agent-chaos-cli
./scripts/verify_local_ci_parity.sh --cli /tmp/agent-chaos-cli
/tmp/agent-chaos-cli --gate-bundle fixtures/factory_demo_bundle.json
/tmp/agent-chaos-lab --mode gate --gate-bundle fixtures/factory_demo_bundle.json --case stale_after_change --headless-render docs/screenshots/release_gate_stale_hold.png --frames 4
/tmp/agent-chaos-lab --mode gate --gate-bundle fixtures/factory_demo_bundle.json --case current_pass --headless-render docs/screenshots/release_gate_current_pass.png --frames 4
```

JUnit evidence rules: use `scripts/acl_receipt.py run-junit` for execution-bound capture (pre/post `HEAD` and cleanliness check, cleared `GIT_*` env for subprocesses, refuses in-repo/symlink/aliased XML targets, unlinks stale XML pre-run); `from-junit` must never accept `--repo` or stamp live `HEAD` onto pre-existing XML and always downgrades non-failing imports to `unknown` (`HOLD`, exit `3`). `CheckObservation` and UI/Markdown views expose only bounded structured counts, allowlisted `primary_reason`, normalized `observed_status` (`"" | "passed" | "failed" | "interrupted" | "unknown" | "unlisted"`), and template `evidence_note` — never raw producer `summary` or `origin`.

CLI gate mode accepts `--gate --candidate <path> --receipts <path> [--out <path>] [--markdown <path>] [--json]`, `--gate-dir --candidate <path> --receipt-dir <dir> [--out <path>] [--markdown <path>] [--json]`, and `--gate-bundle <path> [--out <path>]` (exit codes: `0` Allow, `1` Block, `3` Hold, `2` usage/IO/malformed JSON/non-regular `.json` entry). Native workbench also accepts `--gate-candidate <path>` paired with either `--gate-receipt-dir <dir>` or `--gate-receipts <path>` (mutually exclusive with `--gate-bundle`).

Note on macOS `v0.0.24` package fetching: if `blood pkg add` hits HTTP 400 from `/usr/bin/git` on GitHub's `blob:none` partial-clone batch request, populate `~/.cache/blood/v1/pkgs/git/a948e0a4bcb56f2d5d34c30dcbf9486f04fd9b066d1fc6bfe72ab50f6a1551a6.git` with a shallow bare clone of tag `v0.0.24` and run `blood pkg add --offline` / `blood pkg lock --offline`.

Document only results observed for the relevant revision. UI and screenshot results belong in the `README.md` measured-results block.
