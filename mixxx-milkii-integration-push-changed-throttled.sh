#!/bin/bash

# Mixxx integration throttled content-changed branch push driver.
# Pushes exact explicitly authorized commits with persistent start-to-start spacing.
# MUST be committed to the integration branch - see INTEGRATION.md.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
MIXXX_MAIN="$SCRIPT_DIR"
MIXXX_DEV="$(dirname "$MIXXX_MAIN")"
INTEGRATION_DOC="$MIXXX_MAIN/INTEGRATION.md"
INTEGRATION_CONFIG="${MIXXX_INTEGRATION_CONFIG:-$HOME/.config/mixxx-integration/config.sh}"
INTEGRATION_CONFIG_VARIABLES=(
    MIXXX_INTEGRATION_CACHE_DIR
    MIXXX_INTEGRATION_EXTERNAL_MOUNT
    MIXXX_INTEGRATION_EXTERNAL_UUID
    MIXXX_INTEGRATION_EXTERNAL_FSTYPE
    MIXXX_INTEGRATION_EXTERNAL_STATE_ROOT
    MIXXX_INTEGRATION_PUSH_STATE_DIR
    MIXXX_INTEGRATION_PUSH_INTERVAL_SECONDS
)
declare -A INTEGRATION_ENV_OVERRIDES=()
for config_var in "${INTEGRATION_CONFIG_VARIABLES[@]}"; do
    if [[ -v "$config_var" ]]; then
        INTEGRATION_ENV_OVERRIDES["$config_var"]="${!config_var}"
    fi
done
if [[ -f "$INTEGRATION_CONFIG" ]]; then
    source "$INTEGRATION_CONFIG"
fi
for config_var in "${INTEGRATION_CONFIG_VARIABLES[@]}"; do
    if [[ ${INTEGRATION_ENV_OVERRIDES[$config_var]+set} == set ]]; then
        printf -v "$config_var" '%s' "${INTEGRATION_ENV_OVERRIDES[$config_var]}"
    fi
done
CACHE_DIR="${MIXXX_INTEGRATION_CACHE_DIR:-$HOME/.cache/mixxx-integration}"
EXTERNAL_MOUNT="${MIXXX_INTEGRATION_EXTERNAL_MOUNT:-}"
EXTERNAL_UUID="${MIXXX_INTEGRATION_EXTERNAL_UUID:-}"
EXTERNAL_FSTYPE="${MIXXX_INTEGRATION_EXTERNAL_FSTYPE:-}"
EXTERNAL_STATE_ROOT="${MIXXX_INTEGRATION_EXTERNAL_STATE_ROOT:-}"
if [[ -n "$EXTERNAL_MOUNT" ]]; then
    EXTERNAL_STATE_ROOT="${EXTERNAL_STATE_ROOT:-$EXTERNAL_MOUNT/active/state}"
fi
EXPECTED_CACHE_DIR="$EXTERNAL_STATE_ROOT/cache-mixxx-integration"
STATE_DIR="${MIXXX_INTEGRATION_PUSH_STATE_DIR:-$CACHE_DIR/push-changed}"
STATE_FILE="push-events.tsv"
ASSESSMENT_FILE="latest-assessment.tsv"
AUTHORIZATION_FILE="authorized-batch.tsv"
DEFERRED_FILE="deferred-branches.tsv"
LOG_FILE="driver.log"
INTERVAL_SECONDS="${MIXXX_INTEGRATION_PUSH_INTERVAL_SECONDS:-1200}"
PRIVATE_COMMIT_EMAIL="git@milkmiruku.com"

usage() {
    printf 'Usage: %s [--dry-run|--authorize]\n' "$(basename "$0")" >&2
}

DRY_RUN=0
AUTHORIZE=0
case "${1:-}" in
    "") ;;
    --dry-run) DRY_RUN=1 ;;
    --authorize) AUTHORIZE=1 ;;
    *) usage; exit 2 ;;
esac

if ! [[ "$INTERVAL_SECONDS" =~ ^[0-9]+$ ]]; then
    printf 'ABORT: MIXXX_INTEGRATION_PUSH_INTERVAL_SECONDS must be an integer, got %s\n' \
        "$INTERVAL_SECONDS" >&2
    exit 2
fi

manifest_query() {
    python3 - "$INTEGRATION_DOC" "$@" <<'PY'
import json
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1])
action = sys.argv[2]
text = path.read_text()
match = re.search(
    r"<!-- MIXXX_INTEGRATION_MANIFEST_START -->\s*```json\s*(.*?)\s*```\s*<!-- MIXXX_INTEGRATION_MANIFEST_END -->",
    text,
    re.DOTALL,
)
if not match:
    raise SystemExit(f"{path}: integration manifest markers not found")
data = json.loads(match.group(1))
defaults = data["branch_defaults"]
branches = [{**defaults, **branch} for branch in data["branches"]]

if action == "branch-records":
    for branch in branches:
        if not branch["rebase"]:
            continue
        fields = (
            branch["ref"],
            branch["worktree"],
            branch["base"],
            str(branch["rebase"]).lower(),
            str(branch["test"]).lower(),
            str(branch["integrate"]).lower(),
            str(branch["gate"]).lower(),
            branch["dependencies"][0] if branch["dependencies"] else "-",
            branch.get("pr_head", "-"),
            str(branch.get("external", False)).lower(),
        )
        print("\t".join(fields))
else:
    raise SystemExit(f"unknown manifest query: {action}")
PY
}

ensure_state_layout() {
    local real_cache real_state mount_line uuid fstype
    if [[ -z "$EXTERNAL_MOUNT" ]]; then
        mkdir -p "$CACHE_DIR" "$STATE_DIR" || {
            printf 'ABORT: could not create local push state directories\n' >&2
            exit 1
        }
        if [[ ! -w "$STATE_DIR" ]]; then
            printf 'ABORT: push state directory is not writable: %s\n' "$STATE_DIR" >&2
            exit 1
        fi
        return 0
    fi

    if [[ ! -d "$EXTERNAL_STATE_ROOT" ]]; then
        printf 'ABORT: external state root is absent: %s\n' "$EXTERNAL_STATE_ROOT" >&2
        exit 1
    fi
    mount_line=$(findmnt -n -o UUID,FSTYPE "$EXTERNAL_MOUNT" 2>/dev/null || true)
    read -r uuid fstype <<< "$mount_line"
    if [[ -n "$EXTERNAL_UUID" && "$uuid" != "$EXTERNAL_UUID" ]]; then
        printf 'ABORT: external storage UUID mismatch at %s: uuid=%s, expected %s\n' \
            "$EXTERNAL_MOUNT" "${uuid:-missing}" "$EXTERNAL_UUID" >&2
        exit 1
    fi
    if [[ -n "$EXTERNAL_FSTYPE" && "$fstype" != "$EXTERNAL_FSTYPE" ]]; then
        printf 'ABORT: external storage filesystem mismatch at %s: fstype=%s, expected %s\n' \
            "$EXTERNAL_MOUNT" "${fstype:-missing}" "$EXTERNAL_FSTYPE" >&2
        exit 1
    fi
    real_cache=$(readlink -f "$CACHE_DIR" 2>/dev/null || true)
    if [[ "$real_cache" != "$EXPECTED_CACHE_DIR" ]]; then
        printf 'ABORT: cache path resolves to %s, expected %s\n' \
            "${real_cache:-unresolved}" "$EXPECTED_CACHE_DIR" >&2
        exit 1
    fi
    mkdir -p "$STATE_DIR"
    real_state=$(readlink -f "$STATE_DIR")
    case "$real_state" in
        "$EXTERNAL_STATE_ROOT"/*) ;;
        *)
            printf 'ABORT: push state path resolves outside external storage: %s\n' "$real_state" >&2
            exit 1
            ;;
    esac
    if [[ ! -w "$STATE_DIR" ]]; then
        printf 'ABORT: push state directory is not writable: %s\n' "$real_state" >&2
        exit 1
    fi
}

ensure_state_layout
STATE_PATH="$STATE_DIR/$STATE_FILE"
ASSESSMENT_PATH="$STATE_DIR/$ASSESSMENT_FILE"
AUTHORIZATION_PATH="$STATE_DIR/$AUTHORIZATION_FILE"
DEFERRED_PATH="$STATE_DIR/$DEFERRED_FILE"
LOG_PATH="$STATE_DIR/$LOG_FILE"

log() {
    printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" | tee -a "$LOG_PATH"
}

record_event() {
    local name="$1" ref="$2" target="$3" sha="$4" result="$5" detail="${6:--}"
    local now iso
    now=$(date +%s)
    iso=$(date -u -d "@$now" '+%Y-%m-%dT%H:%M:%SZ')
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$now" "$iso" "$name" "$ref" "$target" "$sha" "$result" "$detail" >> "$STATE_PATH"
}

last_push_start_epoch() {
    [[ -f "$STATE_PATH" ]] || { printf '0\n'; return; }
    awk -F '\t' '$7 == "push-start" { last = $1 } END { print last + 0 }' "$STATE_PATH"
}

throttle_wait() {
    local last now elapsed remaining
    ensure_state_layout
    last=$(last_push_start_epoch)
    (( last > 0 )) || return 0
    now=$(date +%s)
    elapsed=$(( now - last ))
    (( elapsed < INTERVAL_SECONDS )) || return 0
    remaining=$(( INTERVAL_SECONDS - elapsed ))
    log "throttle: waiting ${remaining}s before next push start (configured spacing ${INTERVAL_SECONDS}s)"
    sleep "$remaining"
    ensure_state_layout
}

validate_manifest() {
    local output
    if output=$(env GIT_PAGER=cat bash "$MIXXX_MAIN/mixxx-milkii-integration-update-branches.sh" \
            --validate-manifest 2>&1); then
        return 0
    fi
    log "ABORT: manifest validation failed"
    printf '%s\n' "$output" | tee -a "$LOG_PATH" >&2
    return 1
}

gate_passed() {
    local output
    if output=$(env GIT_PAGER=cat bash "$MIXXX_MAIN/mixxx-milkii-integration-update-branches.sh" \
            --validate-local-gate 2>&1); then
        return 0
    fi
    printf '%s\n' "$output" | tee -a "$LOG_PATH" >&2
    return 1
}

worktree_dirty() {
    ! env GIT_PAGER=cat git -C "$1" diff --quiet 2>/dev/null || \
    ! env GIT_PAGER=cat git -C "$1" diff --cached --quiet 2>/dev/null
}

scan_candidates() {
    local assessment_tmp scan_epoch scan_iso records_tmp
    assessment_tmp=$(mktemp "$STATE_DIR/latest-assessment.XXXXXX")
    records_tmp=$(mktemp "$STATE_DIR/branch-records.XXXXXX")
    if ! manifest_query branch-records > "$records_tmp"; then
        rm -f "$assessment_tmp" "$records_tmp"
        log "ABORT: failed to read integration manifest branch records"
        return 1
    fi
    scan_epoch=$(date +%s)
    scan_iso=$(date -u -d "@$scan_epoch" '+%Y-%m-%dT%H:%M:%SZ')
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        scan_epoch scan_iso worktree ref push_target local_sha dirty remote_exists classification detail \
        > "$assessment_tmp"

    local branch_name name base _rebase _test _integrate _gate _dependency pr_head external
    local dir push_target local_sha dirty remote_exists classification detail local_pids origin_pids
    local local_identity_count remote_identity_count identity_rewrite
    while IFS=$'\t' read -r branch_name name base _rebase _test _integrate _gate _dependency pr_head external; do
        dir="$MIXXX_DEV/$name"
        push_target="$branch_name"
        [[ "$pr_head" != "-" && -n "$pr_head" ]] && push_target="$pr_head"
        local_sha="-"
        dirty="missing"
        remote_exists="no"
        classification=""
        detail="-"

        if [[ ! -d "$dir" ]]; then
            classification="error"
            detail="worktree-missing"
        elif ! local_sha=$(env GIT_PAGER=cat git -C "$dir" rev-parse HEAD 2>/dev/null); then
            local_sha="-"
            classification="error"
            detail="head-unresolved"
        else
            dirty="clean"
            worktree_dirty "$dir" && dirty="dirty"
            local_identity_count=$(env GIT_PAGER=cat git -C "$dir" log \
                --format='%ae%n%ce' "${base}..HEAD" 2>/dev/null | \
                awk -v email="$PRIVATE_COMMIT_EMAIL" '$0 == email { count++ } END { print count + 0 }')
            if [[ "$external" == "true" ]]; then
                classification="external-skip"
                detail="not-owned"
            elif (( local_identity_count > 0 )); then
                classification="private-email"
                detail="local-range-contains-private-commit-email"
            elif env GIT_PAGER=cat git -C "$dir" rev-parse --verify \
                    "refs/remotes/origin/$push_target" >/dev/null 2>&1; then
                remote_exists="yes"
                local_pids=$(env GIT_PAGER=cat git -C "$dir" log --no-merges -p "${base}..HEAD" 2>/dev/null | \
                    git patch-id --stable 2>/dev/null | awk '{print $1}' | sort)
                origin_pids=$(env GIT_PAGER=cat git -C "$dir" log --no-merges -p \
                    "${base}..origin/${push_target}" 2>/dev/null | \
                    git patch-id --stable 2>/dev/null | awk '{print $1}' | sort)
                remote_identity_count=$(env GIT_PAGER=cat git -C "$dir" log \
                    --format='%ae%n%ce' "${base}..origin/${push_target}" 2>/dev/null | \
                    awk -v email="$PRIVATE_COMMIT_EMAIL" '$0 == email { count++ } END { print count + 0 }')
                identity_rewrite="no"
                if (( remote_identity_count > 0 && local_identity_count == 0 )); then
                    identity_rewrite="yes"
                fi
                if [[ "$local_pids" == "$origin_pids" ]]; then
                    if [[ "$identity_rewrite" == "yes" ]]; then
                        classification="identity-rewrite"
                        detail="same-patch-id-private-email-removed"
                    else
                        classification="unchanged"
                        detail="same-patch-id"
                    fi
                else
                    classification="content-changed"
                    detail="patch-id-differs"
                    [[ "$identity_rewrite" == "yes" ]] && detail="patch-id-differs+private-email-removed"
                fi
            else
                classification="new-remote"
                detail="remote-ref-missing"
            fi
        fi

        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$scan_epoch" "$scan_iso" "$name" "$branch_name" "$push_target" "$local_sha" \
            "$dirty" "$remote_exists" "$classification" "$detail" >> "$assessment_tmp"

        case "$classification" in
            content-changed|identity-rewrite|new-remote)
                SCAN_PENDING_NAMES+=("$name")
                SCAN_PENDING_REFS+=("$branch_name")
                SCAN_PENDING_DIRS+=("$dir")
                SCAN_PENDING_TARGETS+=("$push_target")
                SCAN_PENDING_SHAS+=("$local_sha")
                SCAN_PENDING_CLASSES+=("$classification")
                ;;
            unchanged)
                SCAN_UNCHANGED+=("$name")
                ;;
            external-skip)
                SCAN_EXTERNAL+=("$name")
                ;;
            error|private-email)
                SCAN_ERRORS+=("$name")
                ;;
        esac
    done < "$records_tmp"

    rm -f "$records_tmp"
    mv -f "$assessment_tmp" "$ASSESSMENT_PATH"
}

write_authorized_batch() {
    local tmp i
    tmp=$(mktemp "$STATE_DIR/authorized-batch.XXXXXX")
    printf '%s\t%s\t%s\t%s\t%s\n' worktree ref push_target local_sha classification > "$tmp"
    for (( i = 0; i < ${#SCAN_PENDING_NAMES[@]}; i++ )); do
        printf '%s\t%s\t%s\t%s\t%s\n' \
            "${SCAN_PENDING_NAMES[$i]}" "${SCAN_PENDING_REFS[$i]}" \
            "${SCAN_PENDING_TARGETS[$i]}" "${SCAN_PENDING_SHAS[$i]}" \
            "${SCAN_PENDING_CLASSES[$i]}" >> "$tmp"
    done
    mv -f "$tmp" "$AUTHORIZATION_PATH"
    log "authorization state written: $AUTHORIZATION_PATH (${#SCAN_PENDING_NAMES[@]} exact commits)"
}

is_authorized() {
    local name="$1" ref="$2" target="$3" sha="$4"
    [[ -f "$AUTHORIZATION_PATH" ]] || return 1
    awk -F '\t' -v name="$name" -v ref="$ref" -v target="$target" -v sha="$sha" \
        '$1 == name && $2 == ref && $3 == target && $4 == sha { found = 1 } END { exit(found ? 0 : 1) }' \
        "$AUTHORIZATION_PATH"
}

is_deferred() {
    local name="$1" ref="$2" target="$3" sha="$4"
    [[ -f "$DEFERRED_PATH" ]] || return 1
    awk -F '\t' -v name="$name" -v ref="$ref" -v target="$target" -v sha="$sha" \
        '$1 == name && $2 == ref && $3 == target && $4 == sha { found = 1 } END { exit(found ? 0 : 1) }' \
        "$DEFERRED_PATH"
}

filter_pending_to_authorized() {
    local old_names=("${SCAN_PENDING_NAMES[@]}")
    local old_refs=("${SCAN_PENDING_REFS[@]}")
    local old_dirs=("${SCAN_PENDING_DIRS[@]}")
    local old_targets=("${SCAN_PENDING_TARGETS[@]}")
    local old_shas=("${SCAN_PENDING_SHAS[@]}")
    local old_classes=("${SCAN_PENDING_CLASSES[@]}")
    local i name

    SCAN_PENDING_NAMES=()
    SCAN_PENDING_REFS=()
    SCAN_PENDING_DIRS=()
    SCAN_PENDING_TARGETS=()
    SCAN_PENDING_SHAS=()
    SCAN_PENDING_CLASSES=()
    UNAUTHORIZED_PENDING=()
    DEFERRED_PENDING=()

    for i in "${!old_names[@]}"; do
        name="${old_names[$i]}"
        if is_deferred "$name" "${old_refs[$i]}" "${old_targets[$i]}" "${old_shas[$i]}"; then
            DEFERRED_PENDING+=("$name")
        elif is_authorized "$name" "${old_refs[$i]}" "${old_targets[$i]}" "${old_shas[$i]}"; then
            SCAN_PENDING_NAMES+=("$name")
            SCAN_PENDING_REFS+=("${old_refs[$i]}")
            SCAN_PENDING_DIRS+=("${old_dirs[$i]}")
            SCAN_PENDING_TARGETS+=("${old_targets[$i]}")
            SCAN_PENDING_SHAS+=("${old_shas[$i]}")
            SCAN_PENDING_CLASSES+=("${old_classes[$i]}")
        else
            UNAUTHORIZED_PENDING+=("$name")
        fi
    done
}

push_one() {
    local idx="$1"
    local name="${SCAN_PENDING_NAMES[$idx]}"
    local ref="${SCAN_PENDING_REFS[$idx]}"
    local dir="${SCAN_PENDING_DIRS[$idx]}"
    local target="${SCAN_PENDING_TARGETS[$idx]}"
    local sha="${SCAN_PENDING_SHAS[$idx]}"
    local classification="${SCAN_PENDING_CLASSES[$idx]}"

    throttle_wait
    if (( DRY_RUN )); then
        log "DRY-RUN [$(( idx + 1 ))/${#SCAN_PENDING_NAMES[@]}] $name - would push $sha to origin/$target ($classification)"
        return 0
    fi

    log "push [$(( idx + 1 ))/${#SCAN_PENDING_NAMES[@]}] $name - $sha to origin/$target ($classification)"
    record_event "$name" "$ref" "$target" "$sha" "push-start" "$classification"
    local push_output
    if push_output=$(env GIT_PAGER=cat git -C "$dir" push --force-with-lease origin "$sha:refs/heads/$target" 2>&1); then
        [[ -z "$push_output" ]] || printf '%s\n' "$push_output" | tee -a "$LOG_PATH"
        record_event "$name" "$ref" "$target" "$sha" "pushed" "$classification"
        log "  OK $name - pushed to $target"
        PUSHED+=("$name")
    else
        [[ -z "$push_output" ]] || printf '%s\n' "$push_output" | tee -a "$LOG_PATH" >&2
        record_event "$name" "$ref" "$target" "$sha" "push-failed" "$classification"
        log "  FAIL $name - push failed"
        PUSH_FAILED+=("$name")
    fi
}

main() {
    log "PHASE push-changed-throttled - scan only changed patch content, spacing ${INTERVAL_SECONDS}s"
    validate_manifest || return 1
    if ! env GIT_PAGER=cat git -C "$MIXXX_MAIN" fetch origin --prune; then
        log "ABORT: origin fetch failed"
        return 1
    fi

    SCAN_PENDING_NAMES=()
    SCAN_PENDING_REFS=()
    SCAN_PENDING_DIRS=()
    SCAN_PENDING_TARGETS=()
    SCAN_PENDING_SHAS=()
    SCAN_PENDING_CLASSES=()
    SCAN_UNCHANGED=()
    SCAN_EXTERNAL=()
    SCAN_ERRORS=()
    PUSHED=()
    PUSH_FAILED=()
    UNAUTHORIZED_PENDING=()
    DEFERRED_PENDING=()

    scan_candidates

    local total=$(( ${#SCAN_PENDING_NAMES[@]} + ${#SCAN_UNCHANGED[@]} + ${#SCAN_EXTERNAL[@]} + ${#SCAN_ERRORS[@]} ))
    log "assessment: $total branches - ${#SCAN_PENDING_NAMES[@]} pending, ${#SCAN_UNCHANGED[@]} unchanged, ${#SCAN_EXTERNAL[@]} external, ${#SCAN_ERRORS[@]} errors"
    log "assessment state: $ASSESSMENT_PATH"

    if (( ${#SCAN_ERRORS[@]} > 0 )); then
        printf 'scan errors: %s\n' "${SCAN_ERRORS[@]}" | tee -a "$LOG_PATH" >&2
        return 1
    fi

    if (( AUTHORIZE )); then
        if (( ${#SCAN_PENDING_NAMES[@]} == 0 )); then
            log "DONE authorization scan - nothing pending, no authorization state written"
        else
            write_authorized_batch
            log "DONE authorization scan - exact current commits authorized; no pushes performed"
        fi
        return 0
    fi

    if (( ${#SCAN_PENDING_NAMES[@]} == 0 )); then
        log "DONE push-changed-throttled - nothing pending"
        return 0
    fi

    if (( ! DRY_RUN )); then
        if ! gate_passed; then
            log "BLOCKED: exact local integration test gate has not passed for the current integration SHA and manifest"
            return 1
        fi
        if [[ ! -f "$AUTHORIZATION_PATH" ]]; then
            log "BLOCKED: no authorized batch state exists; run --authorize only after explicit human authorization"
            return 1
        fi
        filter_pending_to_authorized
        if (( ${#DEFERRED_PENDING[@]} > 0 )); then
            log "deferred exact commits skipped: ${DEFERRED_PENDING[*]}"
        fi
        if (( ${#UNAUTHORIZED_PENDING[@]} > 0 )); then
            printf 'unauthorized pending branches skipped: %s\n' "${UNAUTHORIZED_PENDING[@]}" | tee -a "$LOG_PATH" >&2
        fi
        if (( ${#SCAN_PENDING_NAMES[@]} == 0 )); then
            if (( ${#DEFERRED_PENDING[@]} > 0 && ${#UNAUTHORIZED_PENDING[@]} == 0 )); then
                log "DONE push-changed-throttled - only explicitly deferred commits remain"
                return 0
            fi
            log "BLOCKED: no pending branch exactly matches the authorized batch"
            return 1
        fi
        log "authorization: ${#SCAN_PENDING_NAMES[@]} authorized pending, ${#DEFERRED_PENDING[@]} deferred, ${#UNAUTHORIZED_PENDING[@]} unauthorized skipped"
    fi

    local i
    for (( i = 0; i < ${#SCAN_PENDING_NAMES[@]}; i++ )); do
        push_one "$i"
    done

    if (( DRY_RUN )); then
        log "DRY-RUN DONE push-changed-throttled - ${#SCAN_PENDING_NAMES[@]} pushes would be spaced by ${INTERVAL_SECONDS}s"
        return 0
    fi

    log "DONE push-changed-throttled - ${#PUSHED[@]} pushed, ${#PUSH_FAILED[@]} failed, ${#SCAN_UNCHANGED[@]} unchanged, ${#SCAN_EXTERNAL[@]} external, ${#DEFERRED_PENDING[@]} deferred, ${#UNAUTHORIZED_PENDING[@]} unauthorized skipped"
    if (( ${#PUSH_FAILED[@]} > 0 )); then
        printf 'push failures: %s\n' "${PUSH_FAILED[@]}" | tee -a "$LOG_PATH" >&2
        return 1
    fi
    if (( ${#UNAUTHORIZED_PENDING[@]} > 0 )); then
        return 1
    fi
}

main "$@"
