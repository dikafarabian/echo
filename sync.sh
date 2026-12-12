#!/usr/bin/env bash

# ======================================================
# 🪞 PURE MIRROR — one upstream into one repo
# ======================================================
# Usage: sync.sh REPO UPSTREAM_URL [PREFIX]
# FETCH_TIMEOUT (seconds) limits each upstream fetch attempt, default 900.
# PREFIX is put in front of every branch and tag name when one repo mirrors several upstreams.
# Branches and tags are copied with their original names and hashes.
# A branch that is rewritten or deleted upstream keeps its old tip as the branch retired/<sha12>.
# Retired tips are branches, not tags, so git describe in upstream build scripts never picks them.

set -euo pipefail

NAME="${1:?name}"
UPSTREAM="${2:?upstream url}"
PREFIX="${3:-}"
PREFIXES_IN_REPO="${PREFIXES_IN_REPO:-}"
OWNER="${TARGET_OWNER:?TARGET_OWNER}"
KEEP_PREFIXES="${KEEP_PREFIXES:-pin/ base/ retired/}"
DESCRIPTION="Mirror for Luminaire kernel builds."
TARGET_URL="${TARGET_URL:-https://x-access-token:${SYNC_TOKEN:?SYNC_TOKEN}@github.com/${OWNER}/${NAME}.git}"
CHUNK=100
FETCH_TIMEOUT="${FETCH_TIMEOUT:-900}"

log() { echo "[LOG] ${NAME}: $*"; }
warn() { echo "[WARN] ${NAME}: $*"; }
die() { echo "::error::${NAME}: $*"; exit 1; }

retry() {
    local n="$1" attempt=1; shift
    until "$@"; do
        [ "$attempt" -lt "$n" ] || return 1
        warn "attempt ${attempt}/${n} failed — retrying in $((attempt * 10))s"
        sleep $((attempt * 10))
        attempt=$((attempt + 1))
    done
}

ensure_repo() {
    [ -z "${SKIP_API:-}" ] || return 0
    gh repo view "${OWNER}/${NAME}" > /dev/null 2>&1 \
        || gh repo create "${OWNER}/${NAME}" --public --description "$DESCRIPTION"
    gh api -X PATCH "repos/${OWNER}/${NAME}" -f description="$DESCRIPTION" > /dev/null
}

align_default_branch() {
    [ -z "${SKIP_API:-}" ] || return 0
    [ -z "$PREFIX" ] || return 0
    local upstream_default
    upstream_default="$(git ls-remote --symref "$UPSTREAM" HEAD | awk '/^ref:/{sub("refs/heads/", "", $2); print $2}')"
    [ -n "$upstream_default" ] || return 0
    git rev-parse -q --verify "refs/up/heads/${upstream_default}" > /dev/null || return 0
    gh api -X PATCH "repos/${OWNER}/${NAME}" -f default_branch="$upstream_default" > /dev/null \
        || warn "could not set default branch to ${upstream_default}"
}

push_in_chunks() {
    local -a batch=()
    local spec
    for spec in "$@"; do
        batch+=("$spec")
        if [ "${#batch[@]}" -ge "$CHUNK" ]; then
            retry 3 git push -q "$TARGET_URL" "${batch[@]}" || die "push failed"
            batch=()
        fi
    done
    [ "${#batch[@]}" -eq 0 ] || retry 3 git push -q "$TARGET_URL" "${batch[@]}" || die "push failed"
}

is_kept_prefix() {
    local ref="$1" prefix
    for prefix in $KEEP_PREFIXES; do
        [[ "$ref" == "$prefix"* ]] && return 0
    done
    return 1
}

owns_branch() {
    local branch="$1" prefix
    if [ -n "$PREFIX" ]; then
        [[ "$branch" == "$PREFIX"* ]]
        return
    fi
    for prefix in $PREFIXES_IN_REPO; do
        [[ "$branch" == "$prefix"* ]] && return 1
    done
    return 0
}

ensure_repo

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
git init -q --bare "$work"
cd "$work"
git config http.postBuffer 524288000
git config http.version HTTP/1.1
git config http.lowSpeedLimit 1000
git config http.lowSpeedTime 120

log "reading current mirror"
retry 3 timeout 900 git fetch -q --no-tags "$TARGET_URL" '+refs/heads/*:refs/tgt/heads/*' '+refs/tags/*:refs/tgt/tags/*' || true

log "fetching upstream"
retry 3 timeout "$FETCH_TIMEOUT" git fetch --no-tags "$UPSTREAM" '+refs/heads/*:refs/up/heads/*' '+refs/tags/*:refs/up/tags/*' \
    || die "upstream unreachable"
[ -n "$(git for-each-ref refs/up/heads)" ] || die "upstream returned no branches — refusing to touch the mirror"

declare -A retire=()
declare -a updates=() deletions=()
updated=0 created=0 rewritten=0 removed=0 newtags=0 removedtags=0

while read -r sha ref; do
    branch="${PREFIX}${ref#refs/up/heads/}"
    current="$(git rev-parse -q --verify "refs/tgt/heads/${branch}" || true)"
    [ "$current" != "$sha" ] || continue
    if [ -z "$current" ]; then
        created=$((created + 1))
    elif git merge-base --is-ancestor "$current" "$sha"; then
        updated=$((updated + 1))
    else
        retire["$current"]=1
        rewritten=$((rewritten + 1))
        warn "${branch} was rewritten upstream — keeping ${current:0:12} as retired/${current:0:12}"
    fi
    updates+=("+${ref}:refs/heads/${branch}")
done < <(git for-each-ref --format='%(objectname) %(refname)' refs/up/heads)

while read -r sha ref; do
    branch="${ref#refs/tgt/heads/}"
    owns_branch "$branch" || continue
    git rev-parse -q --verify "refs/up/heads/${branch#"$PREFIX"}" > /dev/null && continue
    is_kept_prefix "$branch" && continue
    retire["$sha"]=1
    deletions+=(":refs/heads/${branch}")
    removed=$((removed + 1))
done < <(git for-each-ref --format='%(objectname) %(refname)' refs/tgt/heads)

while read -r sha ref; do
    tag="${PREFIX}${ref#refs/up/tags/}"
    current="$(git rev-parse -q --verify "refs/tgt/tags/${tag}" || true)"
    if [ -z "$current" ]; then
        updates+=("${ref}:refs/tags/${tag}")
        newtags=$((newtags + 1))
    elif [ "$current" != "$sha" ]; then
        warn "tag ${tag} moved upstream — keeping the mirror's copy"
    fi
done < <(git for-each-ref --format='%(objectname) %(refname)' refs/up/tags)

while read -r sha ref; do
    tag="${ref#refs/tgt/tags/}"
    [[ "$tag" != retired/* ]] || continue
    owns_branch "$tag" || continue
    git rev-parse -q --verify "refs/up/tags/${tag#"$PREFIX"}" > /dev/null && continue
    [ -n "$(git for-each-ref --contains "$sha" --count=1 refs/up/heads)" ] || retire["$sha"]=1
    deletions+=(":refs/tags/${tag}")
    removedtags=$((removedtags + 1))
done < <(git for-each-ref --format='%(objectname) %(refname)' refs/tgt/tags)

retire_specs=()
for sha in "${!retire[@]}"; do
    git rev-parse -q --verify "refs/tgt/heads/retired/${sha:0:12}" > /dev/null && continue
    git update-ref "refs/retire/${sha:0:12}" "$sha"
    retire_specs+=("refs/retire/${sha:0:12}:refs/heads/retired/${sha:0:12}")
done

if [ "${#retire_specs[@]}" -gt 0 ]; then
    push_in_chunks "${retire_specs[@]}"
fi
if [ "${#updates[@]}" -gt 0 ]; then
    push_in_chunks "${updates[@]}"
fi
align_default_branch
if [ "${#deletions[@]}" -gt 0 ]; then
    push_in_chunks "${deletions[@]}"
fi

log "done: ${created} new, ${updated} fast-forwarded, ${rewritten} rewritten, ${removed} removed, ${newtags} new tags, ${removedtags} tags removed, ${#retire_specs[@]} retired"
