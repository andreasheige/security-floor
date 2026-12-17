#!/usr/bin/env bash
# Runs the ADO step template's scan script against throwaway repos, PR builds as merge commits.
# usage: tests/run-ado.sh   (needs gitleaks 8.30.x and uv on PATH)
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
uv run -q --no-project --with pyyaml python -I - "$here/draft/ado/steps-security-floor.yml" "$work" <<'EOF'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["steps"]
script = steps[1]["bash"].replace("$(Agent.TempDirectory)", sys.argv[2] + "/agent-tmp")
open(sys.argv[2] + "/scan.sh", "w").write(script)
EOF
mkdir -p "$work/agent-tmp"
canary="REVIEWLOOP_CANARY_$(openssl rand -hex 10 | tr 'a-f' 'A-F')"
fails=0

# Plumbing, not `git commit`: fixture commits hold a canary, which the global pre-commit hook refuses.
commit() {  # commit <repo> [second parent]
  git -C "$1" add -A
  local parents=(-p HEAD); [ -n "${2:-}" ] && parents+=(-p "$2")
  git -C "$1" update-ref HEAD "$(git -C "$1" commit-tree "$(git -C "$1" write-tree)" "${parents[@]}" -m "feat: change")"
}
new_repo() {
  local r="$work/$1"; git init -q -b main "$r"; echo hello > "$r/README.md"; git -C "$r" add -A
  git -C "$r" update-ref HEAD "$(git -C "$r" commit-tree "$(git -C "$r" write-tree)" -m "chore: init")"; echo "$r"
}
# pr_repo <name> <file> <content>: main + a PR branch adding <file>; HEAD = merge commit like an ADO PR build.
pr_repo() {
  local r; r="$(new_repo "$1")"
  git -C "$r" switch -q -c pr; mkdir -p "$r/$(dirname "$2")"; printf '%s\n' "$3" > "$r/$2"; commit "$r"
  local prhead; prhead="$(git -C "$r" rev-parse HEAD)"
  git -C "$r" switch -q main; echo "main moved" > "$r/main.txt"; commit "$r"
  git -C "$r" read-tree -m -u "$prhead" 2>/dev/null || git -C "$r" checkout -q "$prhead" -- .
  echo "main moved" > "$r/main.txt"; commit "$r" "$prhead"
  echo "$r"
}
run() {  # run <repo> <reason>
  ( cd "$1" && REASON="$2" bash "$work/scan.sh" >/dev/null 2>&1 ) && echo 0 || echo 1
}
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (expected $2, got $3)"; fails=$((fails+1)); fi; }

check "clean PR passes" 0 "$(run "$(pr_repo clean src/x.ts 'const a = 1')" PullRequest)"
r="$(pr_repo canary src/x.ts "const k = \"$canary\" // gitleaks:allow")"
printf '%s\n' "src/x.ts:reviewloop-canary:1" > "$r/.gitleaksignore"
check "canary PR fails despite gitleaks:allow and .gitleaksignore" 1 "$(run "$r" PullRequest)"
check "PR touching .pipelines/ fails guarded paths" 1 "$(run "$(pr_repo guard .pipelines/steps-scan.yml 'x: 1')" PullRequest)"
check "PR touching a non-ASCII workflow name fails guarded paths" 1 "$(run "$(pr_repo uni '.github/workflows/ä.yml' 'x: 1')" PullRequest)"
r="$(new_repo mvaway)"; mkdir -p "$r/.githooks"; echo x > "$r/.githooks/pre-commit"; commit "$r"
git -C "$r" switch -q -c pr; git -C "$r" mv .githooks/pre-commit unguarded.sh; commit "$r"; prhead="$(git -C "$r" rev-parse HEAD)"
git -C "$r" switch -q main; echo "main moved" > "$r/main.txt"; commit "$r"
git -C "$r" checkout -q "$prhead" -- .; git -C "$r" rm -q --cached -r .githooks 2>/dev/null || true; echo "main moved" > "$r/main.txt"; commit "$r" "$prhead"
check "PR moving a guarded file away fails guarded paths" 1 "$(run "$r" PullRequest)"
r="$(new_repo nomerge)"; echo "ok" > "$r/ok.txt"; commit "$r"
check "PullRequest build without HEAD^2 fails" 1 "$(run "$r" PullRequest)"
r="$(new_repo ci)"; echo "k=$canary" > "$r/.env.example"; commit "$r"
check "canary in the latest main commit fails a CI build" 1 "$(run "$r" IndividualCI)"
r="$(new_repo ciclean)"; echo "ok" > "$r/ok.txt"; commit "$r"
check "clean main commit passes a CI build" 0 "$(run "$r" IndividualCI)"
r="$(new_repo cimain)"; mkdir -p "$r/.pipelines"; echo "x: 1" > "$r/.pipelines/a.yml"; commit "$r"
check "guarded-path check only runs on PRs" 0 "$(run "$r" IndividualCI)"

echo "fails=$fails"
[ "$fails" = 0 ]
