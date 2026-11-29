#!/usr/bin/env bash

set -o pipefail
export LC_ALL=C

top=$(realpath -e "$1") || exit 1
bundle_url=https://github.com/aosp-for-giulia/patches.git
branch=lunaris
cache="$top/.repo/lunaris-patches"
bundle="$cache/$branch"

refresh_bundle() {
    if [[ ! -d "$bundle/.git" ]]; then
        git init --quiet "$bundle" || return 1
    elif [[ -n "$(git -C "$bundle" status --porcelain)" ]]; then
        echo "Cannot refresh patches while $bundle has local changes." >&2
        return 1
    fi

    if git -C "$bundle" fetch --quiet --no-tags --depth=1 "$bundle_url" "refs/heads/$branch"; then
        git -C "$bundle" cat-file -e FETCH_HEAD:projects || return 1
        git -C "$bundle" checkout --quiet --detach FETCH_HEAD || return 1
    elif [[ -f "$bundle/projects" ]]; then
        echo "Cannot refresh $branch patches. Using the cached bundle." >&2
    else
        echo "Cannot fetch $branch patches and no cached bundle is available." >&2
        return 1
    fi
    [[ -f "$bundle/projects" && ! -L "$bundle/projects" ]]
}

patch_is_applied() {
    local checkout=$1 patch=$2
    local original headers subject message_id cherry_pick patch_id candidate recorded candidate_id
    local -a paths

    read -r _ original _ < "$patch"
    if git -C "$checkout" merge-base --is-ancestor "$original" HEAD 2>/dev/null; then
        return 0
    fi
    # Use the committed index for the reverse check so staged edits cannot count.
    if git -C "$checkout" diff-index --cached --quiet HEAD &&
        git -C "$checkout" apply --reverse --check --cached "$patch" 2>/dev/null; then
        return 0
    fi

    mapfile -d '' -t paths < <(git -C "$checkout" apply --numstat -z "$patch" | cut -z -f3-)
    ((${#paths[@]} > 0)) || return 1
    headers=$(git mailinfo -k --no-scissors /dev/null /dev/null < "$patch") || return 1
    subject=$(sed -n 's/^Subject: //p' <<< "$headers")
    message_id="Message-ID: <$original@lunaris.aosp-for-giulia>"
    cherry_pick="(cherry picked from commit $original)"
    patch_id=$(git patch-id --stable < "$patch") || return 1

    # Search all touched files to find upstream adaptations that omit some files.
    while IFS= read -r candidate; do
        recorded=$(git -C "$checkout" show -s --format='Author: %an%nEmail: %ae%nSubject: %s%nDate: %aD%n%n%b' "$candidate") ||
            return 1
        # A cherry-pick retains the author, date and subject even if its diff changes.
        if [[ "$recorded"$'\n' == "$headers"$'\n'* ||
            "$recorded" == *"$message_id"* || "$recorded" == *"$cherry_pick"* ]]; then
            return 0
        fi
        candidate_id=$(git -C "$checkout" show --format= --no-ext-diff --no-renames --binary --full-index "$candidate" |
            git patch-id --stable) || return 1
        if [[ -n "$patch_id" && "${candidate_id%% *}" == "${patch_id%% *}" ]]; then
            return 0
        fi
    done < <(git --literal-pathspecs -C "$checkout" log --no-merges --format=%H --fixed-strings \
        --grep="$subject" --grep="$message_id" --grep="$cherry_pick" HEAD -- "${paths[@]}")
    return 1
}

apply_project() {
    local project=$1 checkout="$top/$1" source_dir="${2:-$bundle}"
    local git_dir state patch changes
    local -a pending=()

    if [[ "$project" == /* || "/$project/" == */../* ||
        "$(realpath -e "$checkout")" != "$top/"* ||
        "$(realpath -e "$source_dir/$project")" != "$source_dir/"* ]]; then
        echo "Invalid patch project: $project" >&2
        return 1
    fi
    if ! git_dir=$(git -C "$checkout" rev-parse --absolute-git-dir) ||
        [[ -n "$(git -C "$checkout" rev-parse --show-prefix)" ]]; then
        echo "Cannot find a Git checkout for $project." >&2
        return 1
    fi
    for patch in "$source_dir/$project/"*.patch; do
        [[ -f "$patch" && ! -L "$patch" ]] || continue
        if ! patch_is_applied "$checkout" "$patch"; then
            pending+=("$patch")
        fi
    done
    if ((${#pending[@]} == 0)); then
        return 0
    fi

    changes=$(git -C "$checkout" status --porcelain --untracked-files=no) || return 1
    if [[ -n "$changes" ]]; then
        echo "Cannot apply Lunaris patches to $project while it has local changes." >&2
        return 1
    fi
    for state in rebase-apply rebase-merge sequencer CHERRY_PICK_HEAD REVERT_HEAD MERGE_HEAD BISECT_LOG; do
        if [[ -e "$git_dir/$state" ]]; then
            echo "Cannot apply Lunaris patches to $project while a Git operation is in progress." >&2
            return 1
        fi
    done

    printf 'Applying %d Lunaris patch(es) to %s\n' "${#pending[@]}" "$project"
    if git -C "$checkout" am --quiet --3way --keep --no-message-id --no-scissors --whitespace=nowarn "${pending[@]}"; then
        return 0
    fi
    if [[ -d "$git_dir/rebase-apply" ]]; then
        git -C "$checkout" am --abort
    fi
    echo "Failed to apply Lunaris patches to $project." >&2
    return 1
}

mkdir -p "$cache" || exit 1
exec 9>"$cache/apply.lock" || exit 1
flock -x 9 || exit 1
refresh_bundle || exit 1

# Honor explicit ordering, then include new patch directories missing from projects.
projects=$(git -C "$bundle" ls-files -- '*.patch' |
    awk 'FILENAME == "-" { sub("/[^/]+$", "") } NF && !seen[$0]++' "$bundle/projects" -) || exit 1
status=0
while IFS= read -r project; do
    [[ -n "$project" ]] || continue
    apply_project "$project" || status=1
done <<< "$projects"
exit "$status"
