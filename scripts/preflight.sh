#!/usr/bin/env bash
# Catches the mistakes that otherwise surface 20 minutes into a deploy.
#
#   scripts/preflight.sh            tools + repo config + git + AWS login
#   scripts/preflight.sh --config   only the repo / region / git checks (deploy.sh runs this)
#   scripts/preflight.sh --local    check your working tree instead of what is on GitHub
#
# By default it reads the branch as it is ON GITHUB, because that is what Argo CD deploys.
# A fix that exists only on your laptop does nothing, which is how a wrong region or an
# upstream repoURL slips through a "looks fine locally" check. Use --local right after
# scripts/configure.sh, before you have pushed.
#
# It reports every problem it finds, not just the first, and exits 1 if there are any.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=scripts/lib.sh
source scripts/lib.sh

CONFIG_ONLY=0
LOCAL=0
for arg in "$@"; do
  case "$arg" in
    --config) CONFIG_ONLY=1 ;;
    --local)  LOCAL=1 ;;
    -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $arg (try --help)" ;;
  esac
done

UPSTREAM_OWNER="LondheShubham153"
FAILS=0
bad() { printf '\033[1;31m  ✗ %s\033[0m\n' "$*"; FAILS=$((FAILS + 1)); }

# --- 1. Tools -------------------------------------------------------------------
if [ "$CONFIG_ONLY" = 0 ]; then
  say "Tools"
  for bin in aws terraform kubectl helm git jq; do
    if command -v "$bin" >/dev/null 2>&1; then ok "$bin"; else bad "missing tool: $bin"; fi
  done
  if command -v terraform >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    tfv="$(terraform version -json 2>/dev/null | jq -r '.terraform_version // empty' || true)"
    if [ -z "$tfv" ]; then
      warn "could not read the Terraform version"
    elif [ "$(printf '%s\n1.11.0\n' "$tfv" | sort -V | head -n1)" = "1.11.0" ]; then
      ok "terraform ${tfv} (>= 1.11 is needed for S3 state locking)"
    else
      bad "terraform ${tfv} is too old: this project needs >= 1.11 for S3 state locking"
    fi
  fi
fi

# --- 2. Git ---------------------------------------------------------------------
say "Git"
git rev-parse --git-dir >/dev/null 2>&1 || die "not inside a git repository"
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
ORIGIN_URL="$(origin_repo_url)"
TREE=""   # empty = read the working tree; otherwise a tree-ish to read from

if [ -z "$ORIGIN_URL" ]; then
  bad "no 'origin' remote: Argo CD needs a GitHub repo to read from"
else
  owner="$(repo_owner "$ORIGIN_URL")"
  if [ "$(printf '%s' "$owner" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$UPSTREAM_OWNER" | tr '[:upper:]' '[:lower:]')" ]; then
    bad "origin is the upstream repo (${ORIGIN_URL}): fork it, you cannot push to someone else's repo"
  else
    ok "origin is ${ORIGIN_URL}"
  fi
fi

if [ "$LOCAL" = 1 ]; then
  warn "--local: checking your working tree, not GitHub"
elif [ -n "$ORIGIN_URL" ]; then
  if GIT_TERMINAL_PROMPT=0 git fetch -q origin "$BRANCH" 2>/dev/null; then
    TREE="FETCH_HEAD"
    ok "branch '${BRANCH}' is on origin; checking it as GitHub has it"
    if ! git diff --quiet FETCH_HEAD -- gitops k8s helm 2>/dev/null; then
      warn "your working tree differs from GitHub in gitops/, k8s/ or helm/. Argo CD deploys GitHub: commit and push first"
    fi
    if [ -n "$(git log "FETCH_HEAD..HEAD" --oneline 2>/dev/null)" ]; then
      warn "you have local commits that are not pushed"
    fi
  else
    bad "branch '${BRANCH}' is not on origin (or origin is unreachable): git push -u origin ${BRANCH}"
  fi
fi

# read_file <path>: the file from GitHub's copy of the branch, or from disk with --local.
read_file() {
  if [ -n "$TREE" ]; then git show "${TREE}:$1" 2>/dev/null; else cat "$1" 2>/dev/null; fi
}

# --- 3. Argo CD points at your repo ---------------------------------------------
say "Argo CD repo URLs"
if [ -z "$ORIGIN_URL" ]; then
  warn "skipped (no origin)"
else
  if [ -n "$TREE" ]; then
    lines="$(git grep -nH -e 'repoURL: https://github.com/' "$TREE" -- gitops/argocd 2>/dev/null || true)"
  else
    lines="$(git grep -nH -e 'repoURL: https://github.com/' -- gitops/argocd 2>/dev/null || true)"
  fi
  total=0
  wrong=""
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    total=$((total + 1))
    url="$(printf '%s' "$line" | sed -E 's/.*repoURL:[[:space:]]*(https:\/\/[^[:space:]#]+).*/\1/')"
    url="$(normalize_repo_url "$url")"
    if [ "$(printf '%s' "$url" | tr '[:upper:]' '[:lower:]')" != "$(printf '%s' "$ORIGIN_URL" | tr '[:upper:]' '[:lower:]')" ]; then
      wrong="${wrong}${line}"$'\n'
    fi
  done <<< "$lines"

  if [ "$total" = 0 ]; then
    bad "found no GitHub repoURL lines under gitops/argocd (wrong directory?)"
  elif [ -n "$wrong" ]; then
    count="$(printf '%s' "$wrong" | grep -c . || true)"
    bad "${count} of ${total} Argo CD source(s) do not point at ${ORIGIN_URL}. Fix: scripts/configure.sh, then push. First few:"
    printf '%s' "$wrong" | head -n 3 | sed 's/^/      /'
  else
    ok "all ${total} Argo CD sources point at ${ORIGIN_URL}"
  fi
fi

# --- 4. The region is the same everywhere ---------------------------------------
say "Region"
REGION_TF="$(read_file terraform/terraform.tfvars | awk -F'"' '/^region[[:space:]]*=/ {print $2; exit}' || true)"
if [ -z "$REGION_TF" ]; then
  bad "no region found in terraform/terraform.tfvars"
else
  ok "terraform/terraform.tfvars: ${REGION_TF}"
  store="$(read_file gitops/external-secrets/cluster-secret-store.yaml | awk '/^[[:space:]]*region:/ {print $2; exit}' || true)"
  if [ -z "$store" ]; then
    bad "no region found in gitops/external-secrets/cluster-secret-store.yaml"
  elif [ "$store" != "$REGION_TF" ]; then
    bad "the External Secrets store is on ${store} but the cluster is in ${REGION_TF}: the Secret would never sync. Fix: scripts/configure.sh"
  else
    ok "the External Secrets store matches (${store})"
  fi

  ans="$(read_file ansible/group_vars/devboard.yml | awk '/^aws_region:/ {print $2; exit}' || true)"
  if [ -n "$ans" ] && [ "$ans" != "$REGION_TF" ]; then warn "ansible/group_vars/devboard.yml says ${ans} (cluster is ${REGION_TF})"; fi

  boot="$(read_file terraform/bootstrap/variables.tf | awk '/^variable "region"/ {f=1} f && /default/ {gsub(/[" ]/, "", $3); print $3; exit}' || true)"
  if [ -n "$boot" ] && [ "$boot" != "$REGION_TF" ]; then warn "terraform/bootstrap/variables.tf defaults to ${boot} (cluster is ${REGION_TF}); pass -var region=${REGION_TF}"; fi
fi

# --- 5. AWS ---------------------------------------------------------------------
if [ "$CONFIG_ONLY" = 0 ]; then
  say "AWS"
  if command -v aws >/dev/null 2>&1; then
    if arn="$(aws sts get-caller-identity --query Arn --output text 2>/dev/null)"; then
      ok "logged in as ${arn}"
    else
      bad "AWS rejected your credentials (aws sts get-caller-identity failed). Run aws configure, or check the key and region"
    fi
  fi
fi

# --- Result ---------------------------------------------------------------------
echo
if [ "$FAILS" -gt 0 ]; then
  printf '\033[1;31m%s problem(s) found. Fix them and run this again.\033[0m\n' "$FAILS" >&2
  exit 1
fi
printf '\033[1;32mAll checks passed.\033[0m\n'
