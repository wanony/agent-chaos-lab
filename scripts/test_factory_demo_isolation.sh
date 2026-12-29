#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CLI=/tmp/agent-chaos-cli
FIXTURE="$ROOT/fixtures/factory_demo_bundle.json"

while (($#)); do
  case "$1" in
    --cli)
      (($# >= 2)) || { echo "--cli requires a path" >&2; exit 2; }
      CLI=$2
      shift 2
      ;;
    --fixture)
      (($# >= 2)) || { echo "--fixture requires a path" >&2; exit 2; }
      FIXTURE=$2
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--cli PATH] [--fixture PATH]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [[ "$CLI" != /* ]]; then
  CLI="$PWD/$CLI"
fi
if [[ "$FIXTURE" != /* ]]; then
  FIXTURE="$PWD/$FIXTURE"
fi

[[ -x "$CLI" ]] || { echo "Blood CLI is missing or not executable: $CLI" >&2; exit 2; }
[[ -f "$FIXTURE" ]] || { echo "Fixture file is missing or not a regular file: $FIXTURE" >&2; exit 2; }

# Clear inherited git overrides before the test creates its own disposable unrelated repo.
while IFS='=' read -r k _; do
  if [[ "$k" == GIT_* ]]; then
    unset "$k"
  fi
done < <(env)
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_TERMINAL_PROMPT=0

TMP=$(mktemp -d "${TMPDIR:-/tmp}/acl-demo-isolation.XXXXXX")
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

UNREL="$TMP/unrelated"
mkdir -p "$UNREL"
git -C "$UNREL" -c init.defaultBranch=main init -q
git -C "$UNREL" config user.name 'Unrelated Owner'
git -C "$UNREL" config user.email 'owner@unrelated.invalid'
printf 'unrelated repo sentinel\n' > "$UNREL/README.txt"
git -C "$UNREL" add README.txt
GIT_AUTHOR_NAME='Unrelated Owner' GIT_AUTHOR_EMAIL='owner@unrelated.invalid' \
  GIT_COMMITTER_NAME='Unrelated Owner' GIT_COMMITTER_EMAIL='owner@unrelated.invalid' \
  git -C "$UNREL" -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm 'initial unrelated'
printf 'staged work\n' > "$UNREL/staged.txt"
git -C "$UNREL" add staged.txt

before_head=$(git -C "$UNREL" rev-parse HEAD)
before_name=$(git -C "$UNREL" config --local user.name)
before_email=$(git -C "$UNREL" config --local user.email)
before_status=$(git -C "$UNREL" status --porcelain)

OUT="$TMP/out.json"
env \
  GIT_DIR="$UNREL/.git" \
  GIT_WORK_TREE="$UNREL" \
  GIT_INDEX_FILE="$UNREL/.git/index" \
  GIT_AUTHOR_NAME='Polluted Author' \
  GIT_AUTHOR_EMAIL='polluted@example.invalid' \
  GIT_COMMITTER_NAME='Polluted Committer' \
  GIT_COMMITTER_EMAIL='polluted@example.invalid' \
  GIT_CONFIG_COUNT=1 \
  GIT_CONFIG_KEY_0='user.name' \
  GIT_CONFIG_VALUE_0='Polluted Config' \
  "$ROOT/scripts/run_factory_demo.sh" --cli "$CLI" --out "$OUT" >/dev/null

after_head=$(git -C "$UNREL" rev-parse HEAD)
after_name=$(git -C "$UNREL" config --local user.name)
after_email=$(git -C "$UNREL" config --local user.email)
after_status=$(git -C "$UNREL" status --porcelain)

[[ "$after_head" == "$before_head" ]] || { echo "FAIL: unrelated HEAD changed ($before_head -> $after_head)" >&2; exit 1; }
[[ "$after_name" == "$before_name" ]] || { echo "FAIL: unrelated user.name changed ($before_name -> $after_name)" >&2; exit 1; }
[[ "$after_email" == "$before_email" ]] || { echo "FAIL: unrelated user.email changed ($before_email -> $after_email)" >&2; exit 1; }
[[ "$after_status" == "$before_status" ]] || { echo "FAIL: unrelated status changed ($before_status -> $after_status)" >&2; exit 1; }
[[ ! -e "$UNREL/ledger.py" && ! -e "$UNREL/test_ledger.py" ]] || { echo "FAIL: demo files leaked into unrelated repo" >&2; exit 1; }

diff -u "$FIXTURE" "$OUT" || { echo "FAIL: polluted Git env changed generated bundle output" >&2; exit 1; }

echo "PASS: factory demo isolation test (unrelated repo and staged work untouched, deterministic output matched)"
