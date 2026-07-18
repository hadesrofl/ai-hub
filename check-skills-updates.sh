#!/usr/bin/env bash
# check-skills-updates.sh
# Checks all skills in the current folder and subfolders via meta.json for remote updates.
# One-shot execution — no watcher loop.

set -euo pipefail

# ── Config ───────────────────────────────────────────────────
CACHE_DIR=".skills-check-cache"
LAST_COMMITS_FILE="$CACHE_DIR/.last-commits"

# ── Global state ─────────────────────────────────────────────
declare -a SKILL_REPO_URLS=()
declare -a SKILL_DIR_INSIDE=()
declare -a SKILL_LOCAL_DIRS=()
declare -a SKILL_NAMES=()
UPDATED_SKILLS=()             # names of skills with new commits

# Bash 3.2 compat: use pipe-separated string instead of associative array
_cloned_slugs=""   # pipe-separated list of already-cloned repo slugs

_slug_is_cloned() {
    local slug="$1"
    [[ " $_cloned_slugs " == *" $slug "* ]]
}

_mark_slug_cloned() {
    _cloned_slugs+=" ${1}"
}
UPDATED_SKILLS=()             # names of skills with new commits

# ── Helpers ──────────────────────────────────────────────────
die()   { echo "❌  $*" >&2; exit 1; }
info()  { printf "🔍  %s\n" "$*"; }
ok()    { printf "✅  %s\n" "$*"; }
ok_with_indent()    { printf "  ✅  %s\n" "$*"; }
warn()  { printf "⚠️   %s\n" "$*"; }
warn_with_indent()  { printf "  ⚠️   %s\n" "$*"; }

# ── Ensure commit cache is initialized ───────────────────────
load_last_commits() {
    mkdir -p "$CACHE_DIR" 2>/dev/null
    if [[ ! -f "$LAST_COMMITS_FILE" ]]; then
        jq -n '{}' > "$LAST_COMMITS_FILE" 2>/dev/null \
            || warn "Cannot initialize commit cache file" >&2
        return 0
    fi

    # Validate that the cache file contains valid JSON
    if ! jq empty "$LAST_COMMITS_FILE" 2>/dev/null; then
        warn "Commit cache file is corrupted, reinitializing..."
        jq -n '{}' > "$LAST_COMMITS_FILE" 2>/dev/null \
            || warn "Cannot reinitialize commit cache file" >&2
        return 0
    fi

    ok "Loaded $(jq 'keys | length' "$LAST_COMMITS_FILE") cached commits."
}

# ── Ensure jq availability ───────────────────────────────────
ensure_jq() {
    if ! command -v jq &>/dev/null; then
        die "jq is required. Install: brew install jq (macOS) | apt install jq (Linux)"
    fi
}

# ── Discover all skills via meta.json ────────────────────────
discover_skills() {
    while IFS= read -r -d '' meta_file; do
        local repo_url dir_in_repo
        local meta_raw
        meta_raw=$(jq -r '(.["git-repository"]) + " " + (.["dir-within-repository"])' "$meta_file") || continue
        read -r repo_url dir_in_repo <<< "$meta_raw"

        [[ -z "$repo_url" || -z "$dir_in_repo" ]] && continue

        local local_dir meta_basename
        local_dir=$(cd "$(dirname "$meta_file")" && pwd)
        meta_basename=$(basename "$(dirname "$meta_file")")

        SKILL_REPO_URLS+=("$repo_url")
        SKILL_DIR_INSIDE+=("$dir_in_repo")
        SKILL_LOCAL_DIRS+=("$local_dir")
        SKILL_NAMES+=("$meta_basename")
    done < <(find . -name "meta.json" -type f ! -path "./$CACHE_DIR/*" -print0 2>/dev/null)

    if [[ ${#SKILL_NAMES[@]} -eq 0 ]]; then
        die "No meta.json files found."
    fi
}

# ── Get unique repo slug from URL ────────────────────────────
repo_slug() {
    local url="${1##*://}"       # strip protocol
    url="${url##*@}"              # strip user@ (SSH)
    echo "${url##*/}" | sed 's/\.git$//'
}

# ── Clone or fetch a repository into the cache ───────────────
ensure_cloned() {
    local repo_url="$1"
    local slug="$2"

    if _slug_is_cloned "$slug"; then
        return 0          # already cloned in this run
    fi

    local repo_cache="$CACHE_DIR/$slug"

    if git -C "$repo_cache" rev-parse --git-dir >/dev/null 2>&1; then
        info "Fetch: $slug ..."
        local remote_name="origin"
        local remotes
        remotes=$(git -C "$repo_cache" remote 2>/dev/null) || true
        if [[ -n "$remotes" ]]; then
            remote_name=$(echo "$remotes" | head -1)
        fi
        git -C "$repo_cache" fetch --depth=1 "$remote_name" HEAD >/dev/null 2>&1 || true
    else
        mkdir -p "$CACHE_DIR"
        info "Clone: $slug ..."
        git clone --quiet --depth=1 --single-branch "$repo_url" "$repo_cache" 2>/dev/null \
            || die "Cannot clone repo: $repo_url"
    fi

    _mark_slug_cloned "$slug"
}

# ── Load last commit SHAs from cache file ────────────────────
save_git_commit() {
    local key="$1" value="$2"
    jq --arg k "$key" --arg v "$value" \
        '. + {($k): $v}' "$LAST_COMMITS_FILE" > "${LAST_COMMITS_FILE}.tmp" 2>/dev/null \
        && mv "${LAST_COMMITS_FILE}.tmp" "$LAST_COMMITS_FILE" \
        || warn "Cannot write commit cache" >&2
}

get_git_commit() {
    local key="$1"
    jq -r --arg k "$key" '.[$k] // empty' "$LAST_COMMITS_FILE" 2>/dev/null
}

has_new_commits() {
    local slug="$1" current_sha="$2"
    local last_sha
    last_sha=$(get_git_commit "$slug")
    [[ -z "$last_sha" && -n "$current_sha" ]] || [[ "$current_sha" != "$last_sha" ]]
}

persist_current_sha() {
    local slug="$1" sha="$2"
    save_git_commit "$slug" "$sha"
}

# ── Download latest versions interactively ───────────────────
ask_download() {
    if [[ ${#UPDATED_SKILLS[@]} -eq 0 ]]; then return; fi

    echo ""
    echo "══════════════⚡ Updates available ══════════"
    for s in "${UPDATED_SKILLS[@]}"; do
        printf "   • %s\n" "$s"
    done

    echo ""
    printf "📥 Download files from remote? [y/N]: "
    local answer=""
    read -r answer || answer="n"
    answer=$(echo "$answer" | tr '[:upper:]' '[:lower:]' | xargs)

    if [[ "$answer" == y ]]; then
        for skill_name in "${UPDATED_SKILLS[@]}"; do
            download_skill "$skill_name"
        done
    else
        warn "Download skipped."
    fi
}

download_skill() {
    local name="$1"
    
    # find matching skill entry by index across parallel arrays
    for idx in "${!SKILL_NAMES[@]}"; do
        [[ "${SKILL_NAMES[$idx]}" != "$name" ]] && continue

        local repo_url="${SKILL_REPO_URLS[$idx]}"
        local dir_in_repo="${SKILL_DIR_INSIDE[$idx]}"
        local local_dir="${SKILL_LOCAL_DIRS[$idx]}"

        local slug repo_cache src_dir
        slug=$(repo_slug "$repo_url")
        repo_cache="$CACHE_DIR/$slug"
        src_dir="${repo_cache}/${dir_in_repo}"

        [[ ! -d "$src_dir" ]] && continue

        info "Download: $name ..."

        # backup old version before replacing
        local backup_dir="$local_dir/.bkp-$(date +%s)"
        mkdir -p "$backup_dir"

        while IFS= read -r -d '' src_file; do
            local rel_path="${src_file#"$src_dir"/}"
            local dest="$local_dir/$rel_path"
            local bkp_dest="$backup_dir/$rel_path"
            mkdir -p "$(dirname "$bkp_dest")" "$(dirname "$dest")"

            # backup original if exists
            [[ -f "$dest" ]] && cp -- "$dest" "$bkp_dest" 2>/dev/null || true

            cp -- "$src_file" "$dest"
            echo "    → $(basename "$rel_path")"
        done < <(find "$src_dir" -type f ! -name "meta.json" -print0 | sort -z)

        ok "$name aktualisiert."
        break
    done
}

# ── Diff files in one skill ──────────────────────────────────
check_skill_diff() {
    local repo_cache="$1" dir_in_repo="$2" local_dir="$3" name="$4"

    local repo_subdir="${repo_cache}/${dir_in_repo}"
    if [[ ! -d "$repo_subdir" ]]; then
        warn "  → $dir_in_repo does not exist in the remote."
        return 0
    fi

    local changed=0

    # --- compare all local files against remote ────────────────
    while IFS= read -r -d '' local_file; do
        local rel_path="${local_file#"$local_dir"/}"
        local remote_file="${repo_subdir}/${rel_path}"

        if [[ ! -f "$remote_file" ]]; then
            echo "  📄 $rel_path (not in remote)"
            changed=1
            continue
        fi

        if ! cmp -s -- "$local_file" "$remote_file"; then
            local diff_output add_count sub_count
            diff_output=$(diff -- "$local_file" "$remote_file" 2>/dev/null) || true
            add_count=$(printf '%s\n' "$diff_output" | grep -c '^+' || true)
            sub_count=$(printf '%s\n' "$diff_output" | grep -c '^-' || true)
            echo "  📦 $rel_path (+${add_count} / -${sub_count})"
            changed=1
        fi
    done < <(find "$local_dir" -type f ! -name "meta.json" -print0 | sort -z)

    # --- detect files only in remote ───────────────────────────
    while IFS= read -r -d '' remote_file; do
        local rel_path="${remote_file#"$repo_subdir"/}"
        local local_file="${local_dir}/${rel_path}"

        if [[ ! -f "$local_file" ]]; then
            echo "  🆕 $rel_path (only in remote)"
            changed=1
        fi
    done < <(find "$repo_subdir" -type f ! -name "meta.json" -print0 | sort -z)

    if [[ $changed -eq 0 ]]; then
        ok_with_indent "$name: No differences."
        return 0
    else
        warn_with_indent "Differences found (→ ${name})" 
        return 1
    fi
}

# ── Main entry point ─────────────────────────────────────────
main() {
    ensure_jq
    discover_skills
    load_last_commits

    info "Skills found: ${#SKILL_NAMES[@]}"
    echo ""

    for i in "${!SKILL_NAMES[@]}"; do
        local repo_url="${SKILL_REPO_URLS[$i]}"
        local dir_in_repo="${SKILL_DIR_INSIDE[$i]}"
        local local_dir="${SKILL_LOCAL_DIRS[$i]}"
        local meta_name="${SKILL_NAMES[$i]}"

        local slug
        slug=$(repo_slug "$repo_url")
        ensure_cloned "$repo_url" "$slug"

        # get current remote HEAD SHA
        local rem_sha
        rem_sha=$(git -C "$CACHE_DIR/$slug" rev-parse HEAD 2>/dev/null) || continue

        local file_changed=0
        check_skill_diff "$CACHE_DIR/$slug" "$dir_in_repo" "$local_dir" "$meta_name" || file_changed=1

        # track for interactive download prompt — updated by new commit OR file differences
        if has_new_commits "$slug" "$rem_sha" || [[ $file_changed -eq 1 ]]; then
            UPDATED_SKILLS+=("$meta_name")
        fi

        # persist remote HEAD so we know what we've last seen
        persist_current_sha "$slug" "$rem_sha"
    done

    # ask user to download if there are updates
    if [[ ${#UPDATED_SKILLS[@]} -gt 0 ]]; then
        ask_download
    else
        echo ""
        ok "All skills are up to date."
    fi

    info "Done."
}

main "$@"
