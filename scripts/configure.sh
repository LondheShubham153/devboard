#!/usr/bin/env bash
# Points this repo at YOUR fork and YOUR AWS region, in every file that needs it.
#
#   scripts/configure.sh                      # repo from `origin`, region from terraform.tfvars
#   scripts/configure.sh --region us-east-1   # also move everything to another region
#   scripts/configure.sh --dry-run            # show the diffs, change nothing
#   scripts/configure.sh --repo-url https://github.com/you/devboard.git
#
# Files it edits, and only these:
#   gitops/argocd/**/*.yaml                              repoURL: of this repo
#   gitops/external-secrets/cluster-secret-store.yaml    region:
#   terraform/terraform.tfvars                           region = "..."
#   terraform/bootstrap/variables.tf                     the region default
#   ansible/group_vars/devboard.yml                      aws_region:, repo_url:
#
# terraform/terraform.tfvars is the source of truth for the region: everything else is
# brought in line with it (that is what fixes a secret store left on the wrong region).
# It never commits, pushes, or touches AWS. Run scripts/preflight.sh afterwards.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=scripts/lib.sh
source scripts/lib.sh

UPSTREAM_OWNER="LondheShubham153"
REPO_URL=""
REGION=""
ALLOW_UPSTREAM=0

usage() { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --region)         [ $# -ge 2 ] || die "--region needs a value"; REGION="$2"; shift 2 ;;
    --repo-url)       [ $# -ge 2 ] || die "--repo-url needs a value"; REPO_URL="$2"; shift 2 ;;
    --dry-run)        DRY_RUN=1; shift ;;
    --allow-upstream) ALLOW_UPSTREAM=1; shift ;;
    -h|--help)        usage; exit 0 ;;
    *)                die "unknown option: $1 (try --help)" ;;
  esac
done

# --- Work out the two values ---------------------------------------------------
if [ -n "$REPO_URL" ]; then
  REPO_URL="$(normalize_repo_url "$REPO_URL")"
else
  REPO_URL="$(origin_repo_url)"
fi
[ -n "$REPO_URL" ] || die "no 'origin' remote found. Pass --repo-url https://github.com/<you>/devboard.git"
printf '%s' "$REPO_URL" | grep -Eq '^https://github\.com/[^/]+/[^/]+\.git$' \
  || die "cannot understand repo URL '${REPO_URL}'. Expected https://github.com/<owner>/<repo>.git"

OWNER="$(repo_owner "$REPO_URL")"
if [ "$ALLOW_UPSTREAM" != 1 ] && [ "$(printf '%s' "$OWNER" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$UPSTREAM_OWNER" | tr '[:upper:]' '[:lower:]')" ]; then
  die "origin is the upstream repo (${REPO_URL}). Fork it first: Argo CD deploys from GitHub, and you cannot push to someone else's repo."
fi

if [ -z "$REGION" ]; then
  REGION="$(awk -F'"' '/^region[[:space:]]*=/ {print $2; exit}' terraform/terraform.tfvars 2>/dev/null || true)"
  REGION="${REGION:-us-west-2}"
fi
printf '%s' "$REGION" | grep -Eq '^[a-z]{2}(-[a-z]+)+-[0-9]+$' || die "'${REGION}' does not look like an AWS region (e.g. us-west-2)"

say "Configuring for ${REPO_URL} in ${REGION}$([ "$DRY_RUN" = 1 ] && printf ' (dry run)')"

# --- Editing helpers -----------------------------------------------------------
CHANGED=0

# sed replacement strings treat \ & and our # delimiter specially.
sed_escape() { printf '%s' "$1" | sed -e 's/[\\&#]/\\&/g'; }

# apply <file> <new-content-file>: write it (or show the diff) only if it differs.
apply() {
  local f="$1" new="$2"
  if cmp -s "$f" "$new"; then return 0; fi
  CHANGED=$((CHANGED + 1))
  if [ "$DRY_RUN" = 1 ]; then
    printf '  [dry-run] would change %s\n' "$f"
    { diff -u "$f" "$new" || true; } | sed -n '3,$p' | sed 's/^/      /'
  else
    cat "$new" > "$f"   # overwrite in place so permissions and line endings stay as they were
    ok "updated ${f}"
  fi
}

# rewrite <file> <sed -E expression>
rewrite() {
  local f="$1" expr="$2" tmp
  if [ ! -f "$f" ]; then warn "skipping ${f} (not found)"; return 0; fi
  tmp="$(mktemp)"
  sed -E "$expr" "$f" > "$tmp"
  apply "$f" "$tmp"
  rm -f "$tmp"
}

URL_R="$(sed_escape "$REPO_URL")"

# --- 1. Argo CD: every Application that points at this repo --------------------
# Anchored on "repoURL:" so chart repositories (charts.jetstack.io, github.io pages) are
# left alone. Only GitHub repos ending in .git are this project's own.
while IFS= read -r f; do
  rewrite "$f" "s#(repoURL:[[:space:]]*)https://github\.com/[^[:space:]#]+\.git#\1${URL_R}#g"
done < <(find gitops/argocd -type f \( -name '*.yaml' -o -name '*.yml' \) | sort)

# --- 2. The region, everywhere it is written down ------------------------------
rewrite gitops/external-secrets/cluster-secret-store.yaml \
  "s#^([[:space:]]*region:[[:space:]]*)[A-Za-z0-9-]+#\1${REGION}#"
rewrite terraform/terraform.tfvars \
  "s#^(region[[:space:]]*=[[:space:]]*\")[^\"]*\"#\1${REGION}\"#"
rewrite ansible/group_vars/devboard.yml \
  "s#^(aws_region:[[:space:]]*)[A-Za-z0-9-]+#\1${REGION}#"
rewrite ansible/group_vars/devboard.yml \
  "s#^(repo_url:[[:space:]]*)https://github\.com/[^[:space:]#]+\.git#\1${URL_R}#"

# bootstrap/variables.tf has no tfvars file, so the default lives inside the variable block.
BOOT=terraform/bootstrap/variables.tf
if [ -f "$BOOT" ]; then
  tmp="$(mktemp)"
  awk -v r="$REGION" '
    /^variable "region"/ { inblock = 1 }
    inblock && /^[[:space:]]*default[[:space:]]*=/ { sub(/"[^"]*"/, "\"" r "\""); inblock = 0 }
    { print }
  ' "$BOOT" > "$tmp"
  apply "$BOOT" "$tmp"
  rm -f "$tmp"
else
  warn "skipping ${BOOT} (not found)"
fi

# --- Summary -------------------------------------------------------------------
if [ "$CHANGED" = 0 ]; then
  ok "everything already points at ${REPO_URL} in ${REGION}"
elif [ "$DRY_RUN" = 1 ]; then
  say "${CHANGED} file(s) would change. Run again without --dry-run to apply."
else
  say "${CHANGED} file(s) changed"
  cat <<EOF
Next:
  git diff --stat
  scripts/preflight.sh --local      # check the working tree
  git add -A && git commit -m "configure for my fork and region"
  git push
  scripts/preflight.sh              # check what GitHub (and so Argo CD) will see
EOF
fi
