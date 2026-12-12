#!/usr/bin/env bash

# ======================================================
# 🪞 PURE MIRROR — one upstream into one repo
# ======================================================
# Usage: sync.sh REPO UPSTREAM_URL [PREFIX]
# Branches and tags are copied with their original names and hashes.
# PREFIX is put in front of every branch and tag name when one repo mirrors several upstreams.
# Every commit pinned in a workbench manifest is kept alive by a hidden ref, refs/pins/<sha12>,
# and the ref is removed again once no manifest pins that commit.
# PIN_KEYS is a regex over manifest component names whose pins live in this repo.
# FETCH_TIMEOUT (seconds) limits each upstream fetch attempt, default 900.

set -euo pipefail

NAME="${1:?name}"
UPSTREAM="${2:?upstream url}"
PREFIX="${3:-}"
PREFIXES_IN_REPO="${PREFIXES_IN_REPO:-}"
PIN_KEYS="${PIN_KEYS:-^$}"
OWNER="${TARGET_OWNER:?TARGET_OWNER}"
DESCRIPTION="Mirror for Luminaire kernel builds."
TARGET_URL="${TARGET_URL:-https://x-access-token:${SYNC_TOKEN:?SYNC_TOKEN}@github.com/${OWNER}/${NAME}.git}"
WORKBENCH_URL="${WORKBENCH_URL:-https://x-access-token:${SYNC_TOKEN:?SYNC_TOKEN}@github.com/${OWNER}/workbench.git}"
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

pinned_commits() {
    local manifests ref path
    manifests="$(mktemp -d)"
    git init -q --bare "$manifests"
    retry 3 git -C "$manifests" fetch -q --no-tags --depth=1 "$WORKBENCH_URL" '+refs/heads/*:refs/heads/*' || { rm -rf "$manifests"; return 1; }
    while read -r ref; do
        while read -r path; do
            git -C "$manifests" show "${ref}:${path}"
        done < <(git -C "$manifests" ls-tree -r --name-only "$ref" -- kernel/ksu/manifests/ | grep '\.json$' || true)
    done < <(git -C "$manifests" for-each-ref --format='%(refname)' refs/heads) \
        | jq -r --arg keys "$PIN_KEYS" 'to_entries[] | select(.key | test($keys)) | .value | objects | .pin // empty | select(test("^[0-9a-f]{40}$"))' \
        | sort -u
    rm -rf "$manifests"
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

pinned="$(pinned_commits)" || die "workbench manifests unreadable — refusing to touch the mirror"
if [ -n "$PIN_KEYS" ] && [ "$PIN_KEYS" != '^$' ] && [ -z "$pinned" ]; then
    die "no pinned commits found for ${PIN_KEYS} — refusing to touch the mirror"
fi

log "reading current mirror"
retry 3 timeout 900 git fetch -q --no-tags "$TARGET_URL" '+refs/heads/*:refs/tgt/heads/*' '+refs/tags/*:refs/tgt/tags/*' '+refs/pins/*:refs/tgt/pins/*' || true

log "fetching upstream"
retry 3 timeout "$FETCH_TIMEOUT" git fetch --no-tags "$UPSTREAM" '+refs/heads/*:refs/up/heads/*' '+refs/tags/*:refs/up/tags/*' \
    || die "upstream unreachable"
[ -n "$(git for-each-ref refs/up/heads)" ] || die "upstream returned no branches — refusing to touch the mirror"

declare -a pin_updates=() updates=() deletions=()
updated=0 created=0 rewritten=0 removed=0 newtags=0 removedtags=0 pinned_kept=0 pins_added=0 pins_removed=0

for sha in $pinned; do
    git cat-file -e "${sha}^{commit}" 2> /dev/null \
        || timeout 120 git fetch -q --no-tags "$UPSTREAM" "$sha" 2> /dev/null || true
    if ! git cat-file -e "${sha}^{commit}" 2> /dev/null; then
        [ -n "$PREFIXES_IN_REPO" ] || warn "pinned commit ${sha:0:12} is not in the mirror or upstream anymore"
        continue
    fi
    pinned_kept=$((pinned_kept + 1))
    git rev-parse -q --verify "refs/tgt/pins/${sha:0:12}" > /dev/null && continue
    pin_updates+=("${sha}:refs/pins/${sha:0:12}")
    pins_added=$((pins_added + 1))
done

while read -r sha ref; do
    name="${ref#refs/tgt/pins/}"
    grep -q "^${name}" <<< "$pinned" && continue
    deletions+=(":refs/pins/${name}")
    pins_removed=$((pins_removed + 1))
done < <(git for-each-ref --format='%(objectname) %(refname)' refs/tgt/pins)

while read -r sha ref; do
    branch="${PREFIX}${ref#refs/up/heads/}"
    current="$(git rev-parse -q --verify "refs/tgt/heads/${branch}" || true)"
    [ "$current" != "$sha" ] || continue
    if [ -z "$current" ]; then
        created=$((created + 1))
    elif git merge-base --is-ancestor "$current" "$sha"; then
        updated=$((updated + 1))
    else
        rewritten=$((rewritten + 1))
        warn "${branch} was rewritten upstream"
    fi
    updates+=("+${ref}:refs/heads/${branch}")
done < <(git for-each-ref --format='%(objectname) %(refname)' refs/up/heads)

while read -r sha ref; do
    branch="${ref#refs/tgt/heads/}"
    owns_branch "$branch" || continue
    git rev-parse -q --verify "refs/up/heads/${branch#"$PREFIX"}" > /dev/null && continue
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
    owns_branch "$tag" || continue
    git rev-parse -q --verify "refs/up/tags/${tag#"$PREFIX"}" > /dev/null && continue
    deletions+=(":refs/tags/${tag}")
    removedtags=$((removedtags + 1))
done < <(git for-each-ref --format='%(objectname) %(refname)' refs/tgt/tags)

if [ "${#pin_updates[@]}" -gt 0 ]; then
    push_in_chunks "${pin_updates[@]}"
fi
if [ "${#updates[@]}" -gt 0 ]; then
    push_in_chunks "${updates[@]}"
fi
align_default_branch
if [ "${#deletions[@]}" -gt 0 ]; then
    push_in_chunks "${deletions[@]}"
fi

log "done: ${created} new, ${updated} fast-forwarded, ${rewritten} rewritten, ${removed} removed, ${newtags} new tags, ${removedtags} tags removed, pins ${pinned_kept} kept (+${pins_added}/-${pins_removed})"
