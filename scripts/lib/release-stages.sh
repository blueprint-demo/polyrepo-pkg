#!/usr/bin/env bash
# Release stages of a train, which stage each unit is in, and the steps that move a train between
# stages. Sourced by common.sh; do not execute.
#
# A train walks alpha → beta → rc → ga, forward only. What a stage means comes from the policy file
# release-policy.json (docs/release-policy.md), never from this script:
#   - units.<unit>.stages              the stages a unit walks when it releases on its own, ending at ga
#   - targets, units.<unit>.targets    where each stage ships: an environment, or a store channel for
#                                      mobile and desktop units. The unit's own entry wins.
#   - units.<unit>.dependsOn           same-repository dependencies the package manifests cannot express
#
# The train as a whole stands at one stage, the line stage. It starts at the earliest stage any boarded
# unit has and moves through the union of the boarded units' stages. Every unit takes its own stage from
# the line stage (train_assign_stages). The line stage is recorded in a Release-Train-Stage trailer on the
# commit that opens the train and on every commit that moves it, because it cannot be recovered from the
# units' stages: a unit that is held back or that follows a dependant can sit at a stage earlier than the
# line. It is not a config key, because release-please's config schema accepts no keys it does not know.
#
#   RELEASE_POLICY  path of the policy file (default $REPO_ROOT/release-policy.json)

RELEASE_STAGES=(alpha beta rc ga)

policy_file() { printf '%s\n' "${RELEASE_POLICY:-$REPO_ROOT/release-policy.json}"; }

policy_require() {
  [[ -f "$(policy_file)" ]] || die "找不到政策檔 $(policy_file)（格式見 docs/release-policy.md）"
}

# policy_require_product <script> → stops with a message that names the organization layer when the policy is the one of a
# repository of that layer. Such a repository belongs to no product, so a script that reads product.members has nothing to read.
policy_require_product() {
  policy_require
  if jq -e '.layer == "organization"' "$(policy_file)" >/dev/null 2>&1; then
    die "$1 只用在產品的 hub：$(policy_file) 是組織層的倉（layer: organization），不屬於任何產品，沒有 product.members"
  fi
}

policy_unit_exists() { policy_require; jq -e --arg u "$1" '(.units // {}) | has($u)' "$(policy_file)" >/dev/null; }

# policy_unit_stages <unit> → the stages the unit walks on its own, one per line. Stops when the policy
# does not list the unit, because a unit without a recorded cadence must not be given a guessed one.
policy_unit_stages() {
  policy_unit_exists "$1" || die "政策檔 $(policy_file) 沒有單元 $1，先為它決定階段（docs/release-policy.md）"
  jq -r --arg u "$1" '.units[$u].stages[]' "$(policy_file)"
}

# stages_override_check <json> → stops with the reason when <json> is not a valid stage override of this release. The format is a
# JSON object { "<unit>": ["rc", "ga"], ... }: every key a unit the policy lists, every value a non-empty list of stages
# (RELEASE_STAGES) that ends at ga. A workflow input is a string, so the override travels as this JSON text.
stages_override_check() {
  local json="$1" bad
  jq -e . <<<"$json" >/dev/null 2>&1 || die "stages_override 不是 JSON：${json}（格式 {\"<單元>\":[\"rc\",\"ga\"]}）"
  jq -e 'type == "object" and length > 0' <<<"$json" >/dev/null || die "stages_override 需為非空的 JSON 物件 {\"<單元>\":[\"rc\",\"ga\"]}：${json}"
  bad="$(jq -r '. as $o | keys[] | select(($o[.] | type == "array" and length > 0 and all(.[]; IN("alpha","beta","rc","ga")) and .[-1] == "ga") | not)' <<<"$json" | paste -sd' ' -)"
  [[ -z "$bad" ]] || die "stages_override 的 ${bad} 需為 alpha、beta、rc、ga 組成、以 ga 結尾的非空陣列"
  bad="$(jq -r --slurpfile p "$(policy_file)" 'keys[] as $k | select(($p[0].units // {}) | has($k) | not) | $k' <<<"$json" | paste -sd' ' -)"
  [[ -z "$bad" ]] || die "stages_override 指到政策檔沒有的單元：${bad}"
}

# stages_override_policy <json> → prints the policy file with the stages of the units in <json> replaced
stages_override_policy() {
  jq --argjson o "$1" 'reduce ($o | to_entries[]) as $e (.; .units[$e.key].stages = $e.value)' "$(policy_file)"
}

policy_unit_kind() { policy_require; jq -r --arg u "$1" '.units[$u].kind // empty' "$(policy_file)"; }

# policy_unit_publish_to <unit> → binary | image | none, the publish.to the policy gives the unit; prints nothing when the unit
# has none, when the policy does not list it, and when there is no policy file at all (a repository that only publishes
# has the policy of its release role, but a script that only reads where to publish must not stop on a missing file).
# A unit without it follows the files of its directory (publish-units.sh, blueprint-shared.publishing.target-selection).
policy_unit_publish_to() {
  [[ -f "$(policy_file)" ]] || return 0
  jq -r --arg u "$1" '.units[$u].publish.to // empty' "$(policy_file)"
}

# policy_unit_publish_field <unit> <command|description|platforms> → that field of publish in the policy, an array one element per line;
# prints nothing when the unit has no such field.
policy_unit_publish_field() {
  [[ -f "$(policy_file)" ]] || return 0
  jq -r --arg u "$1" --arg f "$2" '.units[$u].publish[$f] // empty | if type == "array" then .[] else . end' "$(policy_file)"
}

# policy_unit_independent <unit> → succeeds when the policy marks the unit "independent": true, which means the
# unit releases on its own and does not follow the product line's cadence. A unit the policy does not list, or
# one without the field, is not independent.
policy_unit_independent() { policy_require; jq -e --arg u "$1" '(.units[$u].independent // false) == true' "$(policy_file)" >/dev/null 2>&1; }

# stage_target <unit> <stage> → where the unit ships <stage>. A service, backend or web unit uses its own
# target, else the shared one. A mobile or desktop unit uses its own channel only: the shared targets name
# environments, which are not store channels. Fails when there is none.
stage_target() {
  local t
  policy_require
  t="$(jq -r --arg u "$1" --arg s "$2" '
    .units[$u] as $v
    | if ($v.kind | IN("mobile", "desktop")) then $v.targets[$s] else ($v.targets[$s] // .targets[$s]) end // empty' "$(policy_file)")"
  [[ -n "$t" ]] || return 1
  printf '%s\n' "$t"
}

# stage_shared_target <stage> → the repository-wide target of <stage>; fails when there is none
stage_shared_target() {
  local t
  policy_require
  t="$(jq -r --arg s "$1" '.targets[$s] // empty' "$(policy_file)")"
  [[ -n "$t" ]] || return 1
  printf '%s\n' "$t"
}

stage_index() { # stage_index <stage> → 0-based position in RELEASE_STAGES
  local i
  for i in "${!RELEASE_STAGES[@]}"; do
    [[ "${RELEASE_STAGES[$i]}" == "$1" ]] && { printf '%s\n' "$i"; return 0; }
  done
  return 1
}

is_stage() { stage_index "$1" >/dev/null; }

# unit_registry <dir> → npm | pypi | crates, from the file the unit directory carries; fails when none.
# publish-units.sh picks the registry with this same function.
unit_registry() {
  if [[ -f "$1/package.json" ]]; then printf '%s\n' npm
  elif [[ -f "$1/pyproject.toml" ]]; then printf '%s\n' pypi
  elif [[ -f "$1/Cargo.toml" ]]; then printf '%s\n' crates
  else return 1; fi
}

# is_aggregate_path <config path> → succeeds when the path is a facts or docs package of the aggregate kind:
# the aggregate package of the repository (a one-segment path whose component is named <RepoName>-facts or
# <RepoName>-docs, or plain facts or docs, blueprint-shared.naming.unit-name) or a shared package published on its own from inside that
# directory (facts/<RepoName>-shared-facts, docs/<RepoName>-shared-docs, blueprint-shared.repo-layout.unit-dirs). The
# directory is found from the name of the package, so nothing here spells out "facts" or "docs".
is_aggregate_path() {
  local p="${1%/}" c
  c="$(unit_component "$p")"
  case "$c" in facts|docs|*-facts|*-docs) ;; *) return 1 ;; esac
  [[ "$p" != */* ]] && return 0
  [[ -f "$p/package.json" ]] && is_aggregate_path "${p%/*}"
}

# aggregate_unit → the components of the aggregate packages of the repository, one per line: the facts
# aggregate and the document package, the config entries at a one-segment path named <RepoName>-facts or
# <RepoName>-docs; nothing when the config has neither. They board a train that has at least one unit that is
# not independent (policy_unit_independent), because a change to a facts component package or a document lands
# in their path and release-please decides from the commits whether they release. A train whose units are all
# independent does not carry them (cut-release.sh). A shared package inside their directory is released on its
# own and does not board by itself.
aggregate_unit() {
  jq -r '.packages // {} | to_entries[] | select((.key | contains("/") | not) and ((.value.component // .key) | test("(^|-)(facts|docs)$"))) | .value.component // .key' "$CONFIG"
}

# release_start_point <base> <unit>... → sets RELEASE_START to the commit on main a train over these units counts
# its commits from, and RELEASE_SKIPPED to the cuts it passed over. Set as globals, not printed, because
# unit_released stops the script on a failed lookup and must run in the shell itself, not in $(...).
# release-please reads one last-release-sha for every unit of the line, so the start point has to suit all of them:
# a cut too new hides commits a unit still has to release, a cut too old counts again commits the newer releases
# already shipped. The result is the newest cut that hides nothing:
#   - The candidates are the cuts on main, newest first. The merge-back commit of each release carries
#     Release-Train-Base (the cut of that release) and Release-Train-Units (the units of that train). A cut that is
#     not an ancestor of <base> (a patch train rebuilt from a tag) is skipped and listed in RELEASE_SKIPPED; its
#     merge-back commit, which is on main, stands for it as a candidate, so the start point can move past the commits
#     the patch release shipped. That candidate is no unit's cut: the units of the patch train keep counting from the
#     cut of an earlier release on main, so a commit of main the patch train did not carry still holds the start point
#     back. A merge-back with no Release-Train-Units covers every unit and ends the candidates.
#   - A released unit (unit_released) counts from the newest cut that lists it (its cut). A candidate newer than
#     that cut suits the unit when the unit has no commit release-please would release (releasable_commits_in on its
#     path) between its cut and the candidate, because then nothing of it is hidden. A commit that already shipped does
#     not count as one to release: it is an ancestor of the newest tag of the unit (<component>/v*, the highest semver,
#     a prerelease before its release, read with release_unit_tag), or a commit of that tag's history says
#     "(cherry picked from commit <sha>)" with its full sha, which is how a patch train rebuilt from a tag carries a
#     fix of main. A unit without a readable tag counts every releasable commit. A unit no cut lists counts from the
#     oldest candidate.
#   - A unit that has never been released does not hold the start point back. Its first version is its
#     initial-version, not a count of its commits, and an older cut would make release-please count again the
#     commits the released units already shipped and give them the wrong versions. The path of such a unit can be as
#     old as the repository (a placeholder README in the skeleton), so it would push the start point back to the
#     oldest cut. When the start point hides every commit release-please would release for it, the caller pins its
#     first version with Release-As instead (first_release_hidden).
# When no candidate suits every unit it is the oldest candidate; with no cut at all it is empty (no previous
# release). The walk has no depth limit: the cut is a fact of an earlier release, however far back.
release_start_point() {
  local base="$1" u c b mb us row i k n p
  local -a released=() cuts=() listed=() skipped_at=() skipped=()
  local -A covered_at=() latest_tag=() picked=()
  shift
  RELEASE_START=""; RELEASE_SKIPPED=()
  for u in "$@"; do
    unit_released "$u" || continue
    released+=("$u")
    latest_tag[$u]="$(release_unit_tag "$u")"
    [[ -z "${latest_tag[$u]}" ]] || picked[$u]="$(git log "refs/tags/${latest_tag[$u]}" --format=%B 2>/dev/null | sed -nE 's/.*\(cherry picked from commit ([0-9a-f]{40})\).*/\1/p')"
  done
  while IFS= read -r row; do
    mb="${row%%$'\x1f'*}"; row="${row#*$'\x1f'}"
    b="${row%%$'\x1f'*}"; us="${row#*$'\x1f'}"
    [[ "$b" =~ ^[0-9a-f]{7,40}$ ]] || continue
    c="$b"
    if ! git merge-base --is-ancestor "$c" "$base" 2>/dev/null; then
      skipped+=("$c"); skipped_at+=("${#cuts[@]}")
      # a patch train's cut is off main; its merge-back commit is on main and stands for it. It is only a candidate: its units
      # keep counting from the cut of an earlier release on main, so a commit of main the patch train did not carry still counts
      git merge-base --is-ancestor "$mb" "$base" 2>/dev/null || continue
      cuts+=("$mb")
      continue
    fi
    cuts+=("$c")
    if [[ -z "$us" ]]; then
      for u in "${released[@]+"${released[@]}"}"; do [[ -n "${covered_at[$u]:-}" ]] || covered_at[$u]=$(( ${#cuts[@]} - 1 )); done
      break
    fi
    read -r -a listed <<<"$us"
    for u in "${listed[@]}"; do [[ -n "${covered_at[$u]:-}" ]] || covered_at[$u]=$(( ${#cuts[@]} - 1 )); done
  done < <(git log origin/main --format='%H%x1f%(trailers:key=Release-Train-Base,valueonly,unfold,separator=%x20)%x1f%(trailers:key=Release-Train-Units,valueonly,unfold,separator=%x20)' 2>/dev/null || true)
  n=${#cuts[@]}
  (( n )) || return 0
  k=$(( n - 1 ))
  for (( i = 0; i < n; i++ )); do
    c="${cuts[$i]}"
    for u in "${released[@]+"${released[@]}"}"; do
      p="${covered_at[$u]:-$(( n - 1 ))}"
      (( i < p )) || continue
      release_unshipped_in "${cuts[$p]}..$c" "$(unit_path "$u")" "${latest_tag[$u]:-}" "${picked[$u]:-}" && continue 2
    done
    k=$i; break
  done
  # shellcheck disable=SC2034 # read by cut-release.sh, which sources this file
  RELEASE_START="${cuts[$k]}"
  for (( i = 0; i < ${#skipped[@]}; i++ )); do
    # shellcheck disable=SC2034 # read by cut-release.sh, which sources this file
    (( skipped_at[i] <= k )) && RELEASE_SKIPPED+=("${skipped[$i]}")
  done
  return 0
}

# first_release_hidden <path> <start> <ref> → succeeds when the start point <start> hides every commit release-please would
# release on <path> (releasable_commits_in) for a unit that has never shipped: the history of <ref> has such a commit and
# none of them comes after <start>. release-please then finds nothing to release the unit from and leaves it out of the
# Release PR, so the caller pins its first version with a Release-As commit (release_as_commit). <ref> is where the
# release branch takes the unit's commits from: the base of the train, or main for a unit whose commits are cherry-picked
# onto a train rebuilt from a tag. An empty <start> (no previous release) hides nothing. A unit with no releasable commit
# at all is not hidden: it has nothing to release, with or without a start point.
first_release_hidden() {
  [[ -n "$2" ]] || return 1
  releasable_commits_in "$3" "$1" && ! releasable_commits_in "$2..$3" "$1"
}

# release_unit_tag <unit> → the newest tag of the unit (<unit>/v*), nothing when it has none. The highest semver wins, a
# prerelease below its release (versionsort.suffix). The tags are asked from origin first (the unit_released answer is the
# remote's), and a failed fetch leaves the tags already here.
release_unit_tag() {
  read_retry git fetch --quiet origin "refs/tags/$1/v*:refs/tags/$1/v*" >/dev/null 2>&1 || true
  git -c versionsort.suffix=- tag -l "$1/v*" --sort=-v:refname 2>/dev/null | sed -n 1p
}

# release_unshipped_in <range> <path> <tag> <picked shas> → succeeds when <range> has a commit release-please would release
# on <path> that <tag> did not ship yet. A commit shipped when it is an ancestor of <tag> or when <picked shas> (the
# cherry-picked-from shas in the history of <tag>, one per line) has it. With no <tag> it is releasable_commits_in.
release_unshipped_in() {
  local range="$1" path="$2" tag="$3" picks="$4" x
  [[ -n "$tag" ]] || { releasable_commits_in "$range" "$path"; return; }
  while IFS= read -r x; do
    [[ -n "$x" ]] || continue
    git merge-base --is-ancestor "$x" "refs/tags/$tag" 2>/dev/null && continue
    grep -qxF "$x" <<<"$picks" && continue
    return 0
  done < <(git log --format=%H -E --grep='^(feat|fix|perf|deps|revert)(\([^)]*\))?!?:' --grep='^BREAKING[ -]CHANGE:' "$range" -- "$path")
  return 1
}

# train_units_of <ref> → the units the train was opened with, space separated, from the newest
# Release-Train-Units trailer reachable from <ref>; nothing when there is none
train_units_of() {
  git log -1 -E --grep='^Release-Train-Units: ' --format=%B "$1" 2>/dev/null | sed -nE 's/^Release-Train-Units: (.*)$/\1/p' | tail -1
}

# unit_base_version <path> <line> [<config file>] → the version a unit that has never shipped counts from:
# the initial-version its config entry already carries, else the product line <X.Y>.0
unit_base_version() {
  local b
  b="$(jq -r --arg p "$1" '.packages[$p]["initial-version"] // empty' "${3:-$CONFIG}")"
  printf '%s\n' "${b:-$2.0}"
}

# stage_initial_version <base version> <stage> → the initial-version for a unit entering <stage>:
# the base itself at ga, <base>-<stage>.1 otherwise
stage_initial_version() { if [[ "$2" == ga ]]; then printf '%s\n' "$1"; else printf '%s\n' "$1-$2.1"; fi; }

# unit_release_type <path> [<config file>] → the release-type of a config entry (node when it sets none)
unit_release_type() { jq -r --arg p "$1" '.packages[$p]["release-type"] // "node"' "${2:-$CONFIG}"; }

# first_release_needs_release_as <unit> <release-type> <stage> → succeeds when the unit's first release must be
# pinned with a Release-As commit. release-please's python and rust strategies return 0.1.0 for a unit with no
# previous release and never read initial-version (src/strategies/python.ts:200-202, rust.ts:133-134), so the
# prerelease suffix of the first version only comes from Release-As (src/strategies/base.ts:543-573). "No previous
# release" is read from the tags (unit_released), not from the manifest, which keeps its version after a tag is
# deleted. A unit whose first stage is ga ships 0.1.0 as it is and needs none.
first_release_needs_release_as() {
  case "$2" in python|rust) ;; *) return 1 ;; esac
  [[ "$3" != ga ]] && ! unit_released "$1"
}

# unit_first_version <release-type> <base> <stage> <line> <manifest version> → the version a unit with no
# <component>/v* tag releases first when it is in <stage>. Advancing, GA and the check before the merge of a
# Release PR (merge-release-pr.sh) all ask this one function, so they cannot disagree.
#   - a prerelease stage: <base>-<stage>.1 (stage_initial_version), e.g. 0.1.0-beta.1
#   - ga, the manifest holds a prerelease: its stable version (1.2.0-rc.2 → 1.2.0), what the GA Release-As says
#   - ga, python or rust, no manifest entry: 0.1.0, which release-please picks by itself
#   - ga, python or rust, the manifest holds a stable version: <X.Y>.0, written as Release-As because
#     release-please would count on from the manifest (0.1.0 + feat → 0.2.0)
#   - ga, any other release-type: the base
# <base> is the initial-version of main's config, else <line>.0 (unit_main_base_version).
unit_first_version() {
  local type="$1" base="$2" stage="$3" line="$4" cur="$5"
  if [[ "$stage" != ga ]]; then stage_initial_version "$base" "$stage"; return; fi
  if [[ "$cur" == *-* ]]; then stable_version "$cur"; return; fi
  case "$type" in
    python|rust) if [[ -z "$cur" ]]; then printf '%s\n' "0.1.0"; else printf '%s\n' "$line.0"; fi ;;
    *) printf '%s\n' "$base" ;;
  esac
}

# unit_main_base_version <path> <line> → the base of a unit's first version: the initial-version its entry has in
# main's config, else <line>.0. The branch config is not read: it already carries <base>-<stage>.1 for a unit that
# was boarded, and stage_initial_version on top of that would give 0.1.0-alpha.1-beta.1.
unit_main_base_version() {
  local b
  b="$(git show "origin/main:$CONFIG" 2>/dev/null | jq -r --arg p "$1" '.packages[$p]["initial-version"] // empty')"
  printf '%s\n' "${b:-$2.0}"
}

# version_above_base <manifest version> <base> → succeeds when the manifest version, prerelease suffix removed, is
# higher than the base (also without its suffix). A first release with Release-As would then move the version back.
version_above_base() {
  local bin="$REPO_ROOT/node_modules/.bin/semver" cur base
  cur="$(stable_version "$1")" base="$(stable_version "$2")"
  [[ -x "$bin" ]] || die "找不到 ${bin}，先在 $REPO_ROOT 執行 pnpm install"
  [[ -n "$("$bin" "$cur" -r ">$base")" ]]
}

# stages_union <unit>... → the stages any of the units walks, in stage order, one per line
# The aggregate packages (aggregate_unit) follow the line and do not set it, so they are left out; a train
# of nothing but aggregates counts its own stages.
stages_union() {
  local u s
  local -A seen=()
  local -a counted=() aggs=()
  mapfile -t aggs < <(aggregate_unit)
  for u in "$@"; do in_array "$u" ${aggs[@]+"${aggs[@]}"} || counted+=("$u"); done
  (( ${#counted[@]} )) || counted=("$@")
  for u in "${counted[@]}"; do
    while IFS= read -r s; do seen[$s]=1; done < <(policy_unit_stages "$u")
  done
  for s in "${RELEASE_STAGES[@]}"; do [[ -n "${seen[$s]:-}" ]] && printf '%s\n' "$s"; done
  return 0
}

# stage_at_or_after <stage> <union stage>... → the first union stage not before <stage>; fails when there
# is none. A stage that no boarded unit walks is skipped forward this way.
stage_at_or_after() {
  local want="$1" s; shift
  for s in "$@"; do
    (( $(stage_index "$s") >= $(stage_index "$want") )) && { printf '%s\n' "$s"; return 0; }
  done
  return 1
}

# unit_stage_at <unit> <line stage> → the stage a unit is in while the line is at <line stage>: the last
# stage of its own that is not after the line. A unit that only has ga ships its final version right away.
# Any other unit the line has not reached yet gets an empty stage: it is deferred and does not release until
# the line gets to its first stage. A unit with alpha and ga stays at alpha until the line reaches ga.
unit_stage_at() {
  local line="$2" s pick="" first=""
  while IFS= read -r s; do
    [[ -n "$first" ]] || first="$s"
    (( $(stage_index "$s") <= $(stage_index "$line") )) && pick="$s"
  done < <(policy_unit_stages "$1")
  if [[ -z "$pick" && "$first" == ga ]]; then pick=ga; fi
  printf '%s\n' "$pick"
}

# stage_rank <stage> → stage_index, or one past ga for the empty stage of a deferred unit
stage_rank() { if [[ -z "$1" ]]; then printf '%s\n' "${#RELEASE_STAGES[@]}"; else stage_index "$1"; fi; }

# dependency_edges → "<unit> <dependency>" per line for every unit of the config: workspace dependencies
# from the package manifests (dependencies and peerDependencies) plus the policy's dependsOn
dependency_edges() {
  local row key comp name dep
  local -A by_name=()
  local -a rows=()
  while IFS=$'\t' read -r key comp; do
    [[ -f "$key/package.json" ]] || continue
    name="$(jq -r '.name // empty' "$key/package.json")"
    [[ -z "$name" ]] || by_name[$name]="$comp"
    rows+=("$key"$'\t'"$comp")
  done < <(jq -r '.packages | to_entries[] | "\(.key)\t\(.value.component // (.key | split("/")[1]))"' "$CONFIG")
  for row in "${rows[@]:-}"; do
    [[ -n "$row" ]] || continue
    key="${row%%$'\t'*}"; comp="${row#*$'\t'}"
    while IFS= read -r dep; do
      [[ -n "${by_name[$dep]:-}" && "${by_name[$dep]}" != "$comp" ]] && printf '%s\n' "$comp ${by_name[$dep]}"
    done < <(jq -r '((.dependencies // {}) + (.peerDependencies // {})) | keys[]' "$key/package.json")
  done
  if [[ -f "$(policy_file)" ]]; then
    jq -r '(.units // {}) | to_entries[] | .key as $u | (.value.dependsOn // [])[] | "\($u) \(.)"' "$(policy_file)"
  fi
  return 0
}

# train_assign_stages <line stage> <unit>... → "<unit> <stage>" per line, the stage each boarded unit is in
# while the line is at <line stage>. Two rules, the first one stronger:
#   - a unit another boarded unit depends on follows the earliest stage among its dependants, all the way
#     to ga. What a prerelease validates is the set shipping together, so a library must not reach a final
#     version while something built on it is still in a prerelease.
#   - every other unit takes unit_stage_at, which is empty for a unit the line has not reached.
# A linked-versions group shares one version, so its members share the earliest stage among them.
train_assign_stages() {
  local line="$1" u e from to g m agg min="" changed=1
  shift
  local -A stage_of=()
  local -a edges=() groups=() members=() aggs=()
  mapfile -t aggs < <(aggregate_unit)
  for u in "$@"; do stage_of[$u]="$(unit_stage_at "$u" "$line")"; done
  # an aggregate package is always in the line's stage, whatever stages its policy entry lists
  for agg in ${aggs[@]+"${aggs[@]}"}; do [[ ! -v "stage_of[$agg]" ]] || stage_of[$agg]="$line"; done
  while IFS= read -r e; do [[ -n "$e" ]] && edges+=("$e"); done < <(dependency_edges)
  while IFS= read -r g; do [[ -n "$g" ]] && groups+=("$g"); done < <(
    jq -c '(.plugins // [])[] | select(.type == "linked-versions") | .components' "$CONFIG")
  while (( changed )); do
    changed=0
    for e in "${edges[@]:-}"; do
      [[ -n "$e" ]] || continue
      read -r from to <<<"$e"
      [[ -v "stage_of[$from]" && -v "stage_of[$to]" ]] || continue
      [[ -n "${stage_of[$from]}" && "${stage_of[$from]}" != ga ]] || continue
      if (( $(stage_rank "${stage_of[$from]}") < $(stage_rank "${stage_of[$to]}") )); then
        stage_of[$to]="${stage_of[$from]}"; changed=1
      fi
    done
    for g in "${groups[@]:-}"; do
      [[ -n "$g" ]] || continue
      members=(); min=""
      while IFS= read -r m; do
        [[ -v "stage_of[$m]" ]] || continue
        members+=("$m")
        if (( $(stage_rank "${stage_of[$m]}") < $(stage_rank "${min:-}") )); then min="${stage_of[$m]}"; fi
      done < <(jq -r '.[]' <<<"$g")
      for m in "${members[@]:-}"; do
        [[ -n "$m" && "${stage_of[$m]}" != "$min" ]] && { stage_of[$m]="$min"; changed=1; }
      done
    done
  done
  for u in "$@"; do printf '%s %s\n' "$u" "${stage_of[$u]}"; done
}

# releasable_commits_in <range> [<path>...] → success when <range> has a commit release-please would release: a feat, fix,
# perf, deps or revert commit or a breaking change that touches one of the paths (any path when none is given). The one rule
# behind unit_changed and the pin base check (release_pin_open_pr).
releasable_commits_in() {
  local range="$1"; shift
  [[ -z "$(git log -1 --format=%H -E \
    --grep='^(feat|fix|perf|deps|revert)(\([^)]*\))?!?:' --grep='^BREAKING[ -]CHANGE:' "$range" -- "$@")" ]] && return 1
  return 0
}

# unit_changed <unit> <anchor> <ref> → whether <ref> has, since <anchor> (empty: the whole history), a
# commit release-please would release for the unit (releasable_commits_in on the unit's path)
unit_changed() {
  local p range="$3"
  p="$(unit_path "$1")" || return 1
  [[ -z "$2" ]] || range="$2..$3"
  releasable_commits_in "$range" "$p"
}

# stage_version <version> <stage> → the version a unit enters <stage> with, computed by the semver
# package (a devDependency): inc(<version>, 'prerelease', <stage>, '1'), so 1.2.0-alpha.3 → 1.2.0-beta.1.
# The strict pattern runs first because semver also accepts a leading "v".
stage_version() {
  local v="$1" id="$2" bin="$REPO_ROOT/node_modules/.bin/semver"
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || return 1
  [[ -x "$bin" ]] || { echo "找不到 ${bin}，先在 $REPO_ROOT 執行 pnpm install" >&2; return 1; }
  "$bin" -i prerelease --preid "$id" -n 1 "$v"
}

# version_stage <version> → the stage a released unit version belongs to: ga for X.Y.Z, <stage> for
# X.Y.Z-<stage>.N with <stage> one of alpha, beta, rc. Any other shape fails, because publishing and
# store uploads derive their dist-tag and build number from the stage and must not guess one.
version_stage() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-(alpha|beta|rc)\.[0-9]+)?$ ]] || return 1
  printf '%s\n' "${BASH_REMATCH[2]:-ga}"
}

# train_stage [<ref>] → the line stage the newest Release-Train-Stage trailer on <ref> (default HEAD)
# records, ga when there is none. A shallow clone that shows no trailer fails instead, because the
# trailer may sit in history the clone does not have and ga would then be a guess.
train_stage() {
  local ref="${1:-HEAD}" stage
  stage="$(git log -1 -E --grep='^Release-Train-Stage: [^ ]+$' --format=%B "$ref" 2>/dev/null \
    | sed -nE 's/^Release-Train-Stage: ([^ ]+)$/\1/p' | tail -1)"
  if [[ -z "$stage" ]]; then
    [[ "$(git rev-parse --is-shallow-repository)" != true ]] \
      || die "淺 clone 在 ${ref} 的可見歷史裡找不到 Release-Train-Stage，無法判斷發布分支所在階段，需要完整歷史（例如 checkout 設 fetch-depth: 0）"
    stage=ga
  fi
  is_stage "$stage" || die "${ref} 上的 Release-Train-Stage 是「${stage}」，不是 ${RELEASE_STAGES[*]} 之一，無法判斷發布分支所在階段"
  printf '%s\n' "$stage"
}

# train_final_tags_missing → one line per unit the train shipped (train_units_by_manifest: the manifest entries that differ from
# origin/main's) whose final tag is not there yet, nothing when all are. A unit still on a prerelease version has not been through
# the GA Release PR; a unit on a stable version needs its <component>/v<version> tag, which release-please makes when that PR is
# merged. Reads the local tags: fetch them first. A train whose manifest has no difference has nothing missing here.
train_final_tags_missing() {
  local u p v
  git rev-parse -q --verify origin/main >/dev/null || { printf '%s\n' "找不到 origin/main，無法判斷單元升版了沒"; return 0; }
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    p="$(unit_path "$u")" || { printf '%s\n' "$u 在設定裡找不到目錄"; continue; }
    v="$(manifest_version "$p")"
    if [[ "$v" == *-* ]]; then printf '%s\n' "$u 仍是 prerelease $v"; continue; fi
    git rev-parse -q --verify "refs/tags/$u/v$v" >/dev/null || printf '%s\n' "$u/v$v"
  done < <(train_units_by_manifest)
  return 0
}

# train_merge_back_ready → 0 when the merge-back of the line can be opened, judged on what release-please has already produced and not
# by recounting its commits: (1) the line stage on HEAD is ga, (2) the line has no open Release PR, (3) the manifest differs from
# origin/main for at least one unit (an empty difference is a line just opened, before any Release PR) and every such unit is on a
# stable version with its <component>/v<version> tag. Otherwise 1, with TRAIN_MERGE_BACK_WAITING set to what is still missing. The
# release-please job asks it after every run, so it only looks and never waits. The open Release PR is asked here with its own exit
# code, not through release_pr_open_number, because that function stops with die inside a command substitution and the caller would
# read the empty output as "no PR". A failed query counts as not ready.
TRAIN_MERGE_BACK_WAITING=""
# shellcheck disable=SC2034 # TRAIN_MERGE_BACK_WAITING is read by merge-back-ready.sh, which sources this file
train_merge_back_ready() {
  local stage branch open missing units
  TRAIN_MERGE_BACK_WAITING=""
  stage="$(train_stage HEAD)"
  if [[ "$stage" != ga ]]; then
    TRAIN_MERGE_BACK_WAITING="發布線的階段是 ${stage}，不是 ga"
    return 1
  fi
  branch="$(current_branch)"
  if ! open="$(read_retry gh pr list --base "$branch" --head "release-please--branches--$branch" --state open --json number --jq '.[0].number // empty')"; then
    TRAIN_MERGE_BACK_WAITING="查不到 ${branch} 的 Release PR（gh pr list 失敗），不當成沒有"
    return 1
  fi
  if [[ -n "$open" ]]; then
    TRAIN_MERGE_BACK_WAITING="${branch} 還有開著的 Release PR #${open}，GA 尚未完成"
    return 1
  fi
  git rev-parse -q --verify origin/main >/dev/null || { TRAIN_MERGE_BACK_WAITING="找不到 origin/main，無法判斷單元升版了沒"; return 1; }
  units="$(train_units_by_manifest)"
  if [[ -z "$units" ]]; then
    TRAIN_MERGE_BACK_WAITING="manifest 和 origin/main 沒有差異，沒有單元升版"
    return 1
  fi
  missing="$(train_final_tags_missing)"
  if [[ -n "$missing" ]]; then
    TRAIN_MERGE_BACK_WAITING="GA 尚未完成，缺：$(tr '\n' ' ' <<<"$missing")"
    return 1
  fi
  return 0
}

# train_boarded_units → every unit the train was opened with, deferred ones included, from the newest
# Release-Train-Units trailer; the units of the config when there is none
train_boarded_units() {
  local list
  list="$(git log -1 -E --grep='^Release-Train-Units: ' --format=%B HEAD 2>/dev/null | sed -nE 's/^Release-Train-Units: (.*)$/\1/p' | tail -1)"
  if [[ -n "$list" ]]; then tr ' ' '\n' <<<"$list" | sed '/^$/d'; else config_units; fi
}

# config_unit_stage <path> [<config file>] → the stage the config puts the unit at: the stage of its
# prerelease-type while it versions as a prerelease, ga otherwise, empty when the config does not list it
config_unit_stage() {
  local type
  jq -e --arg p "$1" '.packages | has($p)' "${2:-$CONFIG}" >/dev/null || { printf '%s\n' ""; return 0; }
  type="$(jq -r --arg p "$1" '.packages[$p] | if .versioning == "prerelease" then (."prerelease-type" // "") else "ga" end' "${2:-$CONFIG}")"
  type="${type%%.*}"
  is_stage "$type" || die "${2:-$CONFIG} 的 $1 的 prerelease-type 不是 ${RELEASE_STAGES[*]:0:3} 之一，無法判斷它所在階段"
  printf '%s\n' "$type"
}

# config_with_stages <config file> <stage map> → the config with each mapped unit set to its stage, on
# stdout. The map is JSON from package path to stage. A unit at ga versions normally. Any other
# stage puts it in prerelease mode, and release-please then appends prerelease-type to its first bump
# (1.3.1 + feat → 1.4.0-alpha.1), so "<stage>.1" makes the stage start at .1 without pinning a version.
config_with_stages() {
  jq --argjson st "$2" '
    .packages |= with_entries(
      (.key as $k | $st[$k]) as $s
      | if $s == null then .
        elif $s == "ga" then .value.versioning = "default" | del(.value."prerelease-type", .value.prerelease)
        else .value.versioning = "prerelease" | .value."prerelease-type" = ($s + ".1") | .value.prerelease = true end)' "$1"
}

# Paths the release flow takes from main. Two lists, because the config and the policy file differ by design.
# Rebuild (cut-release.sh --from <tag>): everything the train runs or is scoped by; the config is then
# trimmed to the train's units and the manifest merged. Drift (train_gates): only what must equal main
# at all times; the config and policy file are left out because they legitimately differ on a train.
# .github/actions is included because every workflow uses setup-workspace; CODEOWNERS, PR templates and
# dependabot.yml only take effect on the default branch, so the rest of .github is not synced.
# shellcheck disable=SC2034 # read by cut-release.sh, which sources this file
RELEASE_REBUILD_PATHS=(scripts "$CONFIG" release-policy.json .github/workflows .github/actions)
RELEASE_DRIFT_PATHS=(scripts .github/workflows .github/actions)

# main_existing_paths <path>... → the paths that exist on origin/main, one per line
main_existing_paths() {
  local p
  for p in "$@"; do git cat-file -e "origin/main:$p" 2>/dev/null && printf '%s\n' "$p"; done
  return 0
}

# main_file_versions <path> → the blob hashes <path> has had on origin/main, one per line; "-" stands for
# "absent": main deleted the file, or main added it, so before that commit main did not have it. A release
# branch that keeps a tool main added later, out of the line (it deletes the file again), holds a state main
# has had. Only the commits of main that changed the file are read (one git log), never the whole history.
main_file_versions() {
  local _m _m2 old new _st
  git log --format= --raw --no-abbrev --no-renames origin/main -- "$1" 2>/dev/null | while IFS=' ' read -r _m _m2 old new _st; do
    [[ "$old" =~ ^0+$ ]] && printf -- '-\n'
    [[ "$new" =~ ^0+$ ]] && printf -- '-\n' || printf '%s\n' "$new"
  done
  return 0
}

# commit_matches_main <sha> [-- <pathspec>...] → success when every file the commit changed (inside the
# pathspec, if one is given) holds, after the commit, the content some version of that file has had on
# origin/main. A deleted file matches when main has been without it at some point: main deleted it, or main added it. A commit that changes no file
# does not match. Per-file histories of main are kept in the caller's MAIN_VERSIONS array.
commit_matches_main() {
  local sha="$1" f have versions
  shift
  [[ "${1:-}" == -- ]] && shift
  local -a files=()
  mapfile -t files < <(git diff-tree --no-commit-id --name-only -r --no-renames "$sha" -- "$@")
  (( ${#files[@]} )) || return 1
  for f in "${files[@]}"; do
    have="$(git rev-parse -q --verify "$sha:$f" 2>/dev/null || printf -- '-')"
    if [[ -z "${MAIN_VERSIONS[$f]+x}" ]]; then MAIN_VERSIONS[$f]="$(main_file_versions "$f")"; fi
    versions="${MAIN_VERSIONS[$f]}"
    grep -qxF -- "$have" <<< "$versions" || return 1
  done
  return 0
}

# train_commits_not_on_main <rev> [-- <pathspec>...] → "<short sha> <subject>" for each commit the train
# made after it was opened (the newest commit carrying a Release-Train-Base trailer) that origin/main
# does not have yet. A commit counts as on main in three cases: main has a patch-equivalent commit; it was
# cherry-picked ("cherry picked from commit X") from a commit already on main; or every file it changed
# (inside the pathspec, if given) ends up with content main has had at some point, which is what a sync of
# the release tooling from main looks like (see commit_matches_main). The last case is judged by content,
# not by subject, so a renamed sync commit still counts. Merge-back is a squash, so ancestry alone cannot
# answer this: every train commit is off main's history.
train_commits_not_on_main() {
  local rev="$1"; shift
  [[ "${1:-}" == -- ]] && shift
  local open mark sha src
  local -A MAIN_VERSIONS=()
  # No pipe into an early-exiting reader here: under pipefail the writer's SIGPIPE fails the function.
  open="$(git log -1 --format=%H -E --grep='^Release-Train-Base: [0-9a-f]{7,40}$' "$rev")"
  [[ -n "$open" ]] || return 0
  while read -r mark sha; do
    [[ "$mark" == + ]] || continue
    (( $# == 0 )) || [[ -n "$(git diff-tree --no-commit-id --name-only -r "$sha" -- "$@")" ]] || continue
    src="$(git log -1 --format=%B "$sha" | sed -nE 's/^\(cherry picked from commit ([0-9a-f]{7,40})\)$/\1/p' | tail -1)"
    if [[ -n "$src" ]] && git merge-base --is-ancestor "$src" origin/main 2>/dev/null; then continue; fi
    if commit_matches_main "$sha" -- "$@"; then continue; fi
    git log -1 --format='%h %s' "$sha"
  done < <(git cherry origin/main "$rev" "$open")
}

# train_commits_after_merge_back <rev> <product> → "<short sha> <subject>" for each commit on <rev> that came after the
# merge-back product commit (chore(<branch>): product v<product>, the newest one) and that origin/main does not have,
# judged the way train_commits_not_on_main judges: by patch and by content, never by ancestry. Close runs this before it
# tags: a commit pushed to the release branch after merge-back (a late hotfix) is in the tree the product tag would name,
# and main never got it. Prints nothing when <rev> has no product commit, then the version check of close decides.
train_commits_after_merge_back() {
  local rev="$1" product="$2" anchor mark sha
  local -A MAIN_VERSIONS=()
  # No pipe into an early-exiting reader here: under pipefail the writer's SIGPIPE fails the function.
  anchor="$(git log -1 --format=%H -E --grep="^chore\(.+\): product v${product//./\.}\$" "$rev")"
  [[ -n "$anchor" ]] || return 0
  while read -r mark sha; do
    [[ "$mark" == + ]] || continue
    if commit_matches_main "$sha"; then continue; fi
    git log -1 --format='%h %s' "$sha"
  done < <(git cherry origin/main "$rev" "$anchor")
}

# main_has_train_base <base> → success when a commit of origin/main carries "Release-Train-Base: <base>" as a trailer.
# There is no count limit: main moves on while the merge-back PR waits for its checks, so the commit can be many
# commits back. --grep narrows the walk to the commits that mention the base, so the cost does not grow with main.
# The text is read into a variable first: under pipefail, grep -q exiting early would fail the git log feeding it.
main_has_train_base() {
  local base="$1" trailers
  trailers="$(git log origin/main --grep="Release-Train-Base: ${base}" --format='%(trailers:key=Release-Train-Base,valueonly)')"
  grep -qx "$base" <<<"$trailers"
}

# Bring the local train up to its remote. Fetch even under --dry-run; fetching only updates local refs.
train_sync() { # train_sync <branch>
  local branch="$1"
  read_retry git fetch --quiet --tags origin || die "無法從 origin 抓取 tag 與 main，起點閘需要遠端最新的產品 tag"
  # 明確用遠端追蹤 ref：release-please 的工作分支名尾端同樣是 "$branch"，
  # 以短 refname pull 會同時命中兩條而報 "Cannot fast-forward to multiple branches"
  run git merge --ff-only "origin/$branch"
}

# Helpers of the deploy gate in train_gates. They read and set the locals of train_gates (bash scopes locals dynamically).
# dg_need_slug <why>: sets dg_slug, the name of this repository, once; dies with <why> when it cannot be found.
dg_need_slug() {
  [[ -z "$dg_slug" ]] || return 0
  dg_slug="${GITHUB_REPOSITORY:-}"
  [[ -n "$dg_slug" ]] || dg_slug="$(read_retry gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null)" \
    || die "部署閘無法得知倉名，${1}（設 GITHUB_REPOSITORY，或在有 origin 的倉內執行；本機演練可用 DEPLOY_GATE=0 略過）"
}
# dg_ops_gh <gh args>...: gh for the calls that go to the ops repository. With DEPLOY_GATE_OPS_TOKEN set (advance-release.yml gets it from a
# second GitHub App token limited to the ops repository, read-only: the token of the release branch covers this repository alone, so
# a private ops repository answers 404 to it) the call uses that token; without it the environment's own GH_TOKEN, as before.
dg_ops_gh() {
  if [[ -n "${DEPLOY_GATE_OPS_TOKEN:-}" ]]; then GH_TOKEN="$DEPLOY_GATE_OPS_TOKEN" read_retry gh "$@"; else read_retry gh "$@"; fi
}
# dg_run_covers <env> <run status> <run conclusion> <jobs>: whether an ops-deploy run puts <env> online. <jobs> is one "status|conclusion|name" line
# per job of the run. The matrix jobs of ops-deploy.yml are named `iac (<env>)` and `workloads (<env>)`; an older run has the env followed by
# more values (`iac (stg, unikeel-stg, projects/...`), and the name may be cut. The env is the text after `(` up to the first `,` or `)`. A matrix
# job that completed as skipped does not count, since it deployed nothing. Returns 0 (covers) or 1.
#   - the run completed as skipped (the job condition vars.DEPLOY_ENABLED is not true): 0, the caller lets it through as ops-deploy not enabled
#   - a matrix job of <env> that did not skip: 0. Matrix jobs but none for <env>: 1
#   - no matrix job, but a `targets` job (the new format whose matrix is not expanded yet): 0 while the run is not completed, because the
#     caller then waits for it; 1 when it completed, since the matrix stayed empty and nothing was deployed
#   - neither a matrix job nor `targets` (the format before the matrix, or no job listed yet): 0, as every push run aligned every environment
dg_run_covers() {
  local e="$1" st="$2" cc="$3" jobs="$4" jst jcc jname jenv has_matrix=0 has_targets=0 hit=0
  if [[ "$st" == completed && "$cc" == skipped ]]; then return 0; fi
  while IFS='|' read -r jst jcc jname; do
    [[ -n "$jname" ]] || continue
    case "$jname" in
      targets) has_targets=1 ;;
      "iac ("*|"workloads ("*)
        has_matrix=1
        if [[ "$jst" == completed && "$jcc" == skipped ]]; then continue; fi
        jenv="${jname#*\(}"; jenv="${jenv%%[,)]*}"; jenv="${jenv#"${jenv%%[![:space:]]*}"}"; jenv="${jenv%"${jenv##*[![:space:]]}"}"
        [[ "$jenv" == "$e" ]] && hit=1 ;;
    esac
  done <<<"$jobs"
  if (( has_matrix )); then (( hit )); return; fi
  if (( has_targets )); then [[ "$st" != completed ]]; return; fi
  return 0
}
# dg_variable <slug> <name>: the Actions variable <name> as a repository sees it, the repository's own first and the organization's only
# when the repository has none. Sets dg_val to "set:<value>" (empty when neither level has it) and dg_where to 倉層 or 組織層.
# Each list is read at most once per train_gates call, so DEPLOY_ENABLED and OPS_REPO share the queries. A list that cannot be read dies,
# because it must not be taken for "not set".
dg_variable() {
  local slug="$1" name="$2" err text
  if (( dg_repo_read == 0 )); then
    err="$(mktemp)"
    if ! dg_repo_vars="$(read_retry gh api --paginate "repos/${slug}/actions/variables" --jq '.variables[] | "\(.name)=\(.value)"' 2>"$err")"; then
      text="$(cat "$err")"; rm -f "$err"
      die "部署閘無法讀 ${slug} 的倉層變數 ${name}：${text:-gh api 失敗}（查 GitHub App 的 Variables 讀取權限；本機演練可用 DEPLOY_GATE=0 略過）"
    fi
    rm -f "$err"; dg_repo_read=1
  fi
  dg_where=倉層
  dg_val="$(grep -m1 -E "^${name}=" <<<"$dg_repo_vars" | sed "s/^${name}=/set:/" || true)"
  [[ -z "$dg_val" ]] || return 0
  if (( dg_org_read == 0 )); then
    err="$(mktemp)"
    if ! dg_org_vars="$(read_retry gh api --paginate "repos/${slug}/actions/organization-variables" --jq '.variables[] | "\(.name)=\(.value)"' 2>"$err")"; then
      text="$(cat "$err")"; rm -f "$err"
      die "部署閘無法讀 ${slug} 可用的組織層變數 ${name}：${text:-gh api 失敗}（查 GitHub App 的 Variables 讀取權限；本機演練可用 DEPLOY_GATE=0 略過）"
    fi
    rm -f "$err"; dg_org_read=1
  fi
  dg_where=組織層
  dg_val="$(grep -m1 -E "^${name}=" <<<"$dg_org_vars" | sed "s/^${name}=/set:/" || true)"
}

# branch_ci_run <branch> <sha> → the ci run of <sha> on <branch> as "<status>/<conclusion>/<run id>", one gh query; "null//null" or
# nothing when the commit has no run yet. Fails with gh's error on stderr when the query fails. The ci gate of train_gates and
# release_ci_gate both read the run with it, so they agree on which run is the branch's.
branch_ci_run() {
  read_retry gh run list --workflow ci.yml --branch "$1" --commit "$2" --limit 1 --json status,conclusion,databaseId \
    --jq '.[0] | "\(.status)/\(.conclusion // "")/\(.databaseId)"'
}

# release_ci_gate <branch> → the ci run of the newest push to <branch> (the tip of origin/<branch>) must have concluded success
# before a Release PR of the line is merged. A Release PR's own checks are skipped (ci runs on pushes to the release branch, not
# on the release-please branch), so this run is the only proof that what the merge releases builds and passes its tests. It asks
# once and does not wait, like the rest of merge-release-pr.sh: a run that concluded otherwise, a run still queued or in
# progress, no run and a failed query each stop the script with the reason, and nothing is merged. CI_GATE=0 skips it, as it
# skips the ci gate of train_gates (a drill on a machine).
release_ci_gate() {
  local branch="$1" tip st err
  [[ "${CI_GATE:-1}" == 1 ]] || { info "⊘ CI_GATE=0：不看 ${branch} 最新推送的 ci"; return 0; }
  read_retry git fetch -q origin "$branch" || die "推送 ci 閘：git fetch origin ${branch} 沒成功，沒有合併"
  tip="$(git rev-parse "origin/$branch")"
  err="$(mktemp)"
  if ! st="$(branch_ci_run "$branch" "$tip" 2>"$err")"; then
    st="$(cat "$err")"; rm -f "$err"
    die "推送 ci 閘：查不到 ${branch} 最新推送 ${tip:0:7} 的 ci（${st:-gh run list 失敗}），沒有合併。查 gh 權限與 token 後重跑"
  fi
  rm -f "$err"
  case "$st" in
    completed/success/*) info "✓ ${branch} 最新推送 ${tip:0:7} 的 ci run ${st##*/} 通過" ;;
    ""|null//null) die "推送 ci 閘：${branch} 最新推送 ${tip:0:7} 還沒有 ci 執行紀錄，沒有合併。等它的 ci 跑完且通過再觸發一次" ;;
    completed/*) st="${st#completed/}"
      die "推送 ci 閘：${branch} 最新推送 ${tip:0:7} 的 ci run ${st##*/} 結論是 ${st%%/*}，沒有合併。查 gh run view ${st##*/}，修好推上 ${branch} 且 ci 通過後再觸發一次" ;;
    *) die "推送 ci 閘：${branch} 最新推送 ${tip:0:7} 的 ci run ${st##*/} 還在 ${st%%/*}，沒有合併。等它跑完且通過再觸發一次" ;;
  esac
}

# Gates a train passes before it moves to <stage>, run after train_sync. The ci gate is called the
# GA gate when the train goes to ga, which is how the docs know it.
train_gates() { # train_gates <branch> <line> <stage>
  local branch="$1" line="$2" stage="$3" shipped next st rest tip i gate act
  if [[ "$stage" == ga ]]; then gate="GA 閘" act="跑 GA"; else gate="ci 閘" act="推進到 $stage"; fi
  # Tooling gate: the train must run main's release tooling, scripts/ and the workflows and actions that
  # call it. cut-release.sh syncs them from main when it rebuilds a train from a product tag, so only a
  # hand-made or long-lived train trips this. Main changing a workflow while the train is open (an action
  # SHA bump, say) trips it too, and that is the normal case: sync first, then move on.
  # The difference can also run the other way: a hotfix to one of these paths committed on the train only.
  # Syncing from main would wipe that hotfix, so name those commits and send them to main first.
  local -a drift_paths=() ahead_paths=() behind_paths=()
  local p ahead_msg="" c
  mapfile -t drift_paths < <(main_existing_paths "${RELEASE_DRIFT_PATHS[@]}")
  for p in ${drift_paths[@]+"${drift_paths[@]}"}; do
    git diff --quiet origin/main -- "$p" && continue
    c="$(train_commits_not_on_main HEAD -- "$p")"
    if [[ -n "$c" ]]; then ahead_paths+=("$p"); ahead_msg+="${p}:"$'\n'"${c}"$'\n'; else behind_paths+=("$p"); fi
  done
  if (( ${#ahead_paths[@]} || ${#behind_paths[@]} )); then
    local msg=""
    if (( ${#ahead_paths[@]} )); then
      msg+="發布分支有 main 還沒有的修正（${ahead_paths[*]}），先把它們帶回 main 再${act}：把下列 commit cherry-pick 到 main 並合進去，再用 git restore --source=origin/main --staged --worktree -- ${ahead_paths[*]} 同步 ${branch}。直接同步會蓋掉這些修正："$'\n'"${ahead_msg}"
    fi
    if (( ${#behind_paths[@]} )); then
      msg+="發布工具落後 main（${behind_paths[*]}）：${branch} 與 origin/main 不同。發布期間 main 改了 workflow 或腳本是常態，先同步再${act}：git restore --source=origin/main --staged --worktree -- ${behind_paths[*]}，commit 後推上 ${branch}"
    fi
    die "$msg"
  fi
  # Base gate: a line that already shipped takes patches only, and a patch must continue from the
  # line's latest product tag. cut-release.sh refuses any other base. Here it catches a train opened
  # by hand from main (merge-back is a squash, so the tag is never main's ancestor) or from an older
  # tag. It cannot reach a train that runs a finalize-release.sh from before this gate existed.
  shipped="$(git tag --list "v${line}.*" | grep -E "^v${line//./\\.}\.[0-9]+$" | sort -t. -k3,3n | tail -1 || true)"
  if [[ -n "$shipped" ]]; then
    next="v${line}.$(( ${shipped##*.} + 1 ))"
    git merge-base --is-ancestor "${shipped}^{commit}" HEAD \
      || die "起點閘未通過：${branch} 不含產品線 v${line} 最後一個產品 tag ${shipped}。修補發布要從它重建：刪掉這條分支，用 cut-release.sh --plan ${next} --units <這次的單元> --from ${shipped} 重切，修正再 cherry-pick 進去。releases/ 還沒有 ${next} 的 plan 時，先用 plan.sh maintenance 寫出"
    info "✓ 起點含 ${shipped}"
  fi
  # ci gate: the ci run of the train's tip (build, unit tests and the assembled-system e2e) must be
  # green. Every push gets a ci run (ci.yml has no path filters; its scope job skips the jobs when the
  # source is unchanged since the last green run, and that run still concludes success), so the gate
  # waits for the run of this exact commit. The last push is usually a Release PR merge, so that run
  # is often still queued or in progress when the stage moves.
  if (( DRY_RUN == 0 )) && [[ "${CI_GATE:-1}" == 1 ]]; then
    tip="$(git rev-parse "origin/$branch")"
    log "${gate}：等待 $branch 最新 commit ${tip:0:7} 的 ci 執行完成"
    # Queue time and run time are counted apart, one counter each over the whole run. A round counts as
    # running only when some job is in_progress; every other round (no run yet, no jobs yet, the gap between
    # two jobs, all jobs done but the run not, waiting for approval) counts as queued, so a status GitHub adds
    # later is queued too. Each round adds to exactly one counter and fails the moment it passes its limit.
    local queue_n=0 run_n=0 queue_max="${CI_GATE_QUEUE_TRIES:-240}" run_max="${CI_GATE_TRIES:-40}" gate_sleep="${CI_GATE_SLEEP:-15}"
    local run_id="" run_status="" nrun
    while :; do
      # One gh query per round. Until a run id is known, `run list` finds the run of this commit; a run found
      # that way is judged from its list status alone (list has no jobs, so a round that is really running
      # counts as queued, at most one round). After that `run view` returns the run status and the number of
      # in_progress jobs. A failed query will not fix itself by waiting, so it stops the gate with gh's own
      # error. Only a successful query that finds no run keeps waiting.
      gh_err="$(mktemp)"
      if [[ -z "$run_id" ]]; then
        if ! st="$(branch_ci_run "$branch" "$tip" 2>"$gh_err")"; then
          err_text="$(cat "$gh_err")"; rm -f "$gh_err"
          die "${gate}無法查詢 ci 執行紀錄：${err_text:-gh run list 失敗}（查 gh 權限與 token；本機演練可用 CI_GATE=0 略過）"
        fi
        nrun=0
      else
        if ! st="$(read_retry gh run view "$run_id" --json status,conclusion,jobs \
              --jq '"\(.status)/\(.conclusion // "")/\([.jobs[] | select(.status == "in_progress")] | length)"' 2>"$gh_err")"; then
          err_text="$(cat "$gh_err")"; rm -f "$gh_err"
          die "${gate}無法查詢 ci run ${run_id}：${err_text:-gh run view 失敗}（查 gh 權限與 token；本機演練可用 CI_GATE=0 略過）"
        fi
        nrun="${st##*/}"
      fi
      rm -f "$gh_err"
      if [[ -z "$st" || "$st" == "null//null" ]]; then
        run_status="尚無 ci 執行紀錄"
      else
        run_status="${st%%/*}"
        if [[ "$st" == completed/success/* ]]; then info "✓ ci run ${run_id:-${st##*/}} 通過"; break; fi
        if [[ "$run_status" == completed ]]; then
          rest="${st#completed/}"
          [[ -n "$run_id" ]] || run_id="${st##*/}"
          die "${gate}未通過：ci run ${run_id} 結論為 ${rest%%/*}（查 gh run view ${run_id}）；修正後重跑，或以 CI_GATE=0 略過"
        fi
        [[ -n "$run_id" ]] || run_id="${st##*/}"
        run_status="run ${run_id} 狀態 ${run_status}"
      fi
      if (( nrun > 0 )); then
        run_n=$((run_n + 1))
        (( run_n > run_max )) && die "${gate}執行逾時：$branch 最新 commit ${tip:0:7} 的 ci 執行超過 ${run_max} 輪（每輪 ${gate_sleep} 秒）仍未完成（run ${run_id}）"
      else
        queue_n=$((queue_n + 1))
        warn "${tip:0:7} 的 ci 排隊中（第 ${queue_n} 輪，${run_status}）"
        (( queue_n > queue_max )) && die "${gate}排隊逾時：$branch 最新 commit ${tip:0:7} 的 ci 排隊超過 ${queue_max} 輪（每輪 ${gate_sleep} 秒）仍沒有 job 在執行，${run_status}"
      fi
      sleep "$gate_sleep"
    done
  fi

  # deploy gate: the deploy of the stage the train leaves must have succeeded before the train moves on (decision
  # deploy-gate-before-advance). A deploy is two runs: deploy-prerelease writes the declaration into ops, and an ops-deploy run that covers the
  # declaration puts it online, so both must have succeeded. The units are those ensure-stage-deploys.sh looks at: every app and service unit of
  # the manifest with a prerelease version, whose tag is the stage before this one. A tag with nothing to deploy
  # (scripts/deploy/route-tag.sh) is left out. Per tag one query for the newest deploy-prerelease run, which passes only
  # when it is completed and successful: a run that is still going, no run, a tag that is not created and a failed query
  # all stop the gate. A repository with no such unit passes without a query. It queries once and never waits; whoever calls it waits for the deploy and runs it again.
  # Whether the repository deploys is decided by its deploy-prerelease.yml. When that file reads
  # vars.DEPLOY_ENABLED outside a comment (the condition the templates keep for the demo repositories), a repository whose variable DEPLOY_ENABLED is not
  # true (the demonstration repository's own value first, the organization's only when the repository has none)
  # deploys nothing, so there is no run to look for and its units pass with the reason printed. A variable list that cannot be read stops
  # the gate, because it must not be taken for "not enabled". When the file has no such line, or does not exist, the repository removed the
  # condition and deploys whenever the workflow runs: the variable is not read and the gate checks the run as usual.
  if (( DRY_RUN == 0 )) && [[ "${DEPLOY_GATE:-1}" == 1 ]]; then
    local dg_slug="" dg_repo_vars="" dg_org_vars="" dg_repo_read=0 dg_org_read=0 dg_where dg_unit dg_ver dg_tag dg_route dg_st dg_err dg_text dg_id dg_rest dg_concl dg_units dg_enabled="" dg_val dg_why dg_ops="" dg_sha dg_env dg_list dg_status dg_event dg_title dg_hit dg_vers
    local -A dg_declared=() dg_jobs=()
    dg_units="$(jq -r --slurpfile cfg "$REPO_ROOT/release-please-config.json" '
      ($cfg[0].packages) as $pkgs
      | to_entries[]
      | select(.key | startswith("apps/") or startswith("services/"))
      | select(.value | test("-"))
      | "\($pkgs[.key].component // (.key | split("/")[1])) \(.value)"
    ' "$REPO_ROOT/.release-please-manifest.json")"
    [[ -n "$dg_units" ]] && log "部署閘：核對上一階段的 deploy-prerelease"
    while read -r dg_unit dg_ver; do
      [[ -n "$dg_unit" ]] || continue
      dg_tag="$dg_unit/v$dg_ver"
      dg_route="$(cd "$REPO_ROOT" && bash scripts/deploy/route-tag.sh "$dg_tag")"
      if [[ "$(sed -n 's/^skip=//p' <<<"$dg_route")" == true ]]; then info "⊘ ${dg_tag} 無需部署，略過"; continue; fi
      if [[ -z "$dg_enabled" ]]; then
        if ! grep -Eq '^[^#]*vars\.DEPLOY_ENABLED' "$REPO_ROOT/.github/workflows/deploy-prerelease.yml" 2>/dev/null; then
          dg_enabled=1
        fi
      fi
      if [[ -z "$dg_enabled" ]]; then
        dg_need_slug "讀不到 DEPLOY_ENABLED"
        dg_variable "$dg_slug" DEPLOY_ENABLED
        dg_why="${dg_where}設為「${dg_val#set:}」"
        [[ -n "$dg_val" ]] || dg_why="倉層與組織層都沒設"
        dg_val="${dg_val#set:}"
        if [[ "$(printf '%s' "$dg_val" | tr 'A-Z' 'a-z')" == true ]]; then dg_enabled=1; else dg_enabled=0; fi
      fi
      if [[ "$dg_enabled" == 0 ]]; then
        info "⊘ ${dg_tag} 部署沒啟用：${dg_slug} 的變數 DEPLOY_ENABLED ${dg_why}，值不是 true，沒有部署可核對，放行"
        continue
      fi
      read_retry git ls-remote --exit-code --tags origin "refs/tags/$dg_tag" >/dev/null 2>&1 \
        || die "部署閘未通過：${dg_tag} 的 tag 尚未建立，無法核對部署（本機演練可用 DEPLOY_GATE=0 略過）"
      dg_err="$(mktemp)"
      if ! dg_st="$(read_retry gh run list --workflow deploy-prerelease.yml --branch "$dg_tag" --limit 1 --json status,conclusion,databaseId \
            --jq '.[0] | "\(.status)/\(.conclusion // "")/\(.databaseId)"' 2>"$dg_err")"; then
        dg_text="$(cat "$dg_err")"; rm -f "$dg_err"
        die "部署閘無法查詢 ${dg_tag} 的 deploy-prerelease 執行紀錄：${dg_text:-gh run list 失敗}（查 gh 權限與 token；本機演練可用 DEPLOY_GATE=0 略過）"
      fi
      rm -f "$dg_err"
      if [[ -z "$dg_st" || "$dg_st" == "null//null" ]]; then
        die "部署閘未通過：${dg_tag} 尚未派送部署，沒有 deploy-prerelease run。補派送後重跑（scripts/release/ensure-stage-deploys.sh），或以 DEPLOY_GATE=0 略過"
      fi
      dg_id="${dg_st##*/}"; dg_rest="${dg_st#*/}"; dg_concl="${dg_rest%%/*}"
      if [[ "${dg_st%%/*}" != completed ]]; then
        die "部署閘未通過：${dg_tag} 部署還在跑（run ${dg_id} 狀態 ${dg_st%%/*}）。等部署跑完再重跑，或以 DEPLOY_GATE=0 略過"
      fi
      [[ "$dg_concl" == success ]] \
        || die "部署閘未通過：${dg_tag} 最新一筆 deploy-prerelease run ${dg_id} 結論為 ${dg_concl}（查 gh run view ${dg_id}）。修好部署後重跑，或以 DEPLOY_GATE=0 略過"
      info "✓ ${dg_tag} 部署 run ${dg_id} 通過"
      # deploy-prerelease only writes the declaration into ops; the unit goes online in an ops-deploy run, so one must have succeeded too.
      # The repository that holds ops is found in this order: the environment variable OPS_REPO; the repository variable OPS_REPO, then the
      # organization variable OPS_REPO (a poly repository sets it there for deploy-prerelease.yml, and a local run has no environment
      # variable); this repository when none is set (a monorepo). The variable lists are the ones DEPLOY_ENABLED was read from, read once.
      # The run that decides is the newest one that COVERS the unit, not the run of the declaration commit, for three reasons.
      #   - ops-deploy.yml has a concurrency group per phase and environment (job level) that cancels the older pending run, and every run
      #     aligns every unit the environment declares (ops-run.sh), so a cancelled run is normal and the next run puts its units online.
      #     A cancelled run is passed over.
      #   - A skipped run is not passed over. Its jobs carry the condition vars.DEPLOY_ENABLED == 'true' (templates/ops ops-deploy.yml), so a
      #     skipped newest run means ops-deploy is not enabled in that repository: nothing is deployed, nothing can be checked, and the gate
      #     lets the unit go with a line saying so, as it does for a deploy-prerelease that is not enabled. Skipping it to look at an older
      #     success would let a repository that switched ops-deploy off be judged by a run from before.
      #   - A monorepo dispatches ops-deploy at the head of main (run-prerelease.sh), so the headSha of the run is not the declaration commit.
      #   - When the declaration already exists writeback-ops.sh makes no commit, so there is no commit to look for by its message.
      # A run covers the unit when the ops/versions.json at its headSha declares <unit> at <purpose>/<env> with the version of the tag,
      # and the run deploys that environment. A workflow_dispatch run deploys only the one in its input env, which ops-deploy.yml writes into
      # the run name ("ops-deploy <env>"), the only place a run list shows it. A push run deploys only the environments the push touched
      # (the targets job of ops-deploy.yml), so the jobs of the run say which: a job named `iac (<env>)` or `workloads (<env>)` that did not
      # skip. A run with no such job is of the format before the matrix, where a push run aligned every environment (dg_run_covers).
      if [[ -z "$dg_ops" ]]; then
        dg_ops="${OPS_REPO:-}"
        if [[ -z "$dg_ops" ]]; then
          dg_need_slug "讀不到 OPS_REPO；設環境變數 OPS_REPO 也可以"
          dg_variable "$dg_slug" OPS_REPO
          dg_ops="${dg_val#set:}"
          [[ -n "$dg_ops" ]] || dg_ops="$dg_slug"
        fi
      fi
      dg_env="$(sed -n 's/^env=//p' <<<"$dg_route")"
      dg_err="$(mktemp)"
      if ! dg_list="$(dg_ops_gh run list --repo "$dg_ops" --workflow ops-deploy.yml --branch "${DEFAULT_BRANCH:-main}" --limit 20 \
            --json status,conclusion,databaseId,headSha,event,displayTitle \
            --jq '.[] | "\(.status)|\(.conclusion // "")|\(.databaseId)|\(.headSha)|\(.event)|\(.displayTitle)"' 2>"$dg_err")"; then
        dg_text="$(cat "$dg_err")"; rm -f "$dg_err"
        die "部署閘無法查詢 ${dg_ops} 的 ops-deploy 執行紀錄：${dg_text:-gh run list 失敗}（查 gh 權限與 token；本機演練可用 DEPLOY_GATE=0 略過）"
      fi
      dg_hit=""
      while IFS='|' read -r dg_status dg_concl dg_id dg_sha dg_event dg_title; do
        [[ -n "$dg_id" ]] || continue
        if [[ "$dg_event" == push ]]; then :
        elif [[ "$dg_event" == workflow_dispatch && "$dg_title" == "ops-deploy ${dg_env}" ]]; then :
        else continue; fi
        if [[ -z "${dg_declared[$dg_sha]+x}" ]]; then
          if ! dg_declared[$dg_sha]="$(dg_ops_gh api "repos/${dg_ops}/contents/ops/versions.json?ref=${dg_sha}" -H "Accept: application/vnd.github.raw+json" 2>"$dg_err")"; then
            dg_text="$(cat "$dg_err")"; rm -f "$dg_err"
            die "部署閘無法讀 ${dg_ops} 在 ${dg_sha:0:7} 的 ops/versions.json：${dg_text:-gh api 失敗}（查 gh 權限與 token；本機演練可用 DEPLOY_GATE=0 略過）"
          fi
        fi
        dg_vers="$(jq -r --arg e "$dg_env" --arg u "$dg_unit" '
          to_entries[] | select((.key | startswith("hosts/") | not) and (.key | endswith("/" + $e)))
          | (.value // {})[$u] | select(. != null) | if type == "object" then .version else . end' <<<"${dg_declared[$dg_sha]}" 2>/dev/null || true)"
        grep -Fxq -- "$dg_ver" <<<"$dg_vers" || continue
        if [[ "$dg_status" == completed && "$dg_concl" == cancelled ]]; then continue; fi
        if [[ -z "${dg_jobs[$dg_id]+x}" ]]; then
          if ! dg_jobs[$dg_id]="$(dg_ops_gh api "repos/${dg_ops}/actions/runs/${dg_id}/jobs?per_page=100" --jq '.jobs[] | "\(.status)|\(.conclusion // "")|\(.name)"' 2>"$dg_err")"; then
            dg_text="$(cat "$dg_err")"; rm -f "$dg_err"
            die "部署閘無法讀 ${dg_ops} 的 ops-deploy run ${dg_id} 的 jobs：${dg_text:-gh api 失敗}（查 gh 權限與 token；本機演練可用 DEPLOY_GATE=0 略過）"
          fi
        fi
        dg_run_covers "$dg_env" "$dg_status" "$dg_concl" "${dg_jobs[$dg_id]}" || continue
        dg_hit=1; break
      done <<<"$dg_list"
      rm -f "$dg_err"
      if [[ -z "$dg_hit" ]]; then
        die "部署閘未通過：${dg_ops} 最近 20 筆 ops-deploy run 沒有一筆成功套用 ${dg_unit} ${dg_ver} 到 ${dg_env}（被取消的不算）。派送 gh workflow run ops-deploy.yml --repo ${dg_ops} -f env=${dg_env}，等它跑完再重跑，或以 DEPLOY_GATE=0 略過"
      fi
      if [[ "$dg_status" != completed ]]; then
        die "部署閘未通過：${dg_tag} 的 ops-deploy run ${dg_id} 還在跑（狀態 ${dg_status}）。等它跑完再重跑，或以 DEPLOY_GATE=0 略過"
      fi
      if [[ "$dg_concl" == skipped ]]; then
        info "⊘ ${dg_tag} ops-deploy 沒啟用：${dg_ops} 的 ops-deploy run ${dg_id} 結論為 skipped（job 條件 vars.DEPLOY_ENABLED 不成立），沒有上線可核對，放行"
        continue
      fi
      [[ "$dg_concl" == success ]] \
        || die "部署閘未通過：${dg_tag} 最新一筆套用它的 ops-deploy run ${dg_id} 結論為 ${dg_concl}（查 gh run view ${dg_id} --repo ${dg_ops}）。修好後重跑，或以 DEPLOY_GATE=0 略過"
      info "✓ ${dg_tag} 的 ops-deploy run ${dg_id} 通過"
    done <<<"$dg_units"
  fi
}

# GA: one commit per unit of the train carrying "Release-As: <its stable version>", for every unit that
# shipped a prerelease (1.2.0-rc.2 → 1.2.0). A unit still on a stable version has not released in this
# train and is left alone, with one exception: a python or rust unit that has a stable manifest version but no
# <component>/v* tag on the remote (unit_released) never shipped. release-please would count on from that
# manifest version (0.1.0 + feat → 0.2.0), so it gets "Release-As: <X.Y>.0" (unit_first_version), which is the
# manifest value when the line is the one the manifest came from. A manifest version above the base stops the
# script. Under DRY_RUN it only lists the moves.
train_release_ga() { # train_release_ga <branch>
  local branch="$1" u p cur next type base line="${1#release/v}"
  local -a units=()
  while IFS= read -r u; do [[ -n "$u" ]] && units+=("$u"); done < <(config_units)
  for u in "${units[@]}"; do
    p="$(unit_path "$u")"
    cur="$(manifest_version "$p")"
    if [[ "$cur" != *-* ]]; then
      type="$(unit_release_type "$p")"
      case "$type" in
        python|rust)
          if [[ -n "$cur" ]] && ! unit_released "$u"; then
            base="$(unit_main_base_version "$p" "$line")"
            [[ -n "$cur" ]] && version_above_base "$cur" "$base" \
              && die "${u} 的 manifest 版號 ${cur} 高於基底 ${base}，沒有 tag 的單元不能用 Release-As 退回基底。先確認它有沒有發過版"
            next="$(unit_first_version "$type" "$base" ga "$line" "$cur")"
            info "${u}：${cur} 沒有 tag，第一次發版寫 Release-As ${next}（release-please 會從 manifest 的 ${cur} 往上算）"
            (( DRY_RUN )) || release_as_commit "$branch" "$u" "$p" "$next"
            continue
          fi ;;
      esac
      info "⊘ ${u}（${cur}）本次發布未發過 prerelease，略過"; continue
    fi
    next="$(stable_version "$cur")"
    info "${u}：$cur → $next"
    (( DRY_RUN )) && continue
    release_as_commit "$branch" "$u" "$p" "$next"
  done
}

# train_unit_config_path <unit> → the config path of a unit: the branch config's, else main's (a deferred unit is
# only in main's). Empty when neither lists it.
train_unit_config_path() {
  local q='.packages | to_entries[] | select((.value.component // (.key | split("/")[1])) == $u) | .key' p
  p="$(jq -r --arg u "$1" "$q" "$CONFIG" | head -1)"
  [[ -n "$p" ]] || p="$(git show "origin/main:$CONFIG" | jq -r --arg u "$1" "$q" | head -1)"
  printf '%s\n' "$p"
}

# train_board_unit <branch> <unit> <path> <stage> → brings a unit that was deferred when the train opened to the
# first stage <stage> it is in. Its entry is main's config entry; a unit that has never shipped starts at the stage's
# initial version (the GA version at ga, <base>-<stage>.1 otherwise). The entry is left in TRAIN_BOARD_ROW as
# "<path><TAB><entry json>" for config_with_entering, not written here, so the caller writes the config once. A python
# or rust unit whose first release needs Release-As (first_release_needs_release_as) gets that commit now, unless
# DRY_RUN. At ga that function says no, because the unit ships its first version as it is, and train_release_ga
# then gives a python or rust unit without a tag its Release-As like any unit that was in the config from the start.
# A unit that has never shipped whose releasable commits all sit before the line's last-release-sha (first_release_hidden)
# gets a Release-As commit with its first version (unit_first_version) too, because release-please would leave it out.
# Used by train_enter_stage (an ordinary stage change) and train_board_deferred (GA), so both board a unit the same way.
TRAIN_BOARD_ROW=""
train_board_unit() {
  local branch="$1" u="$2" p="$3" new="$4" entry first="" base line="${1#release/v}" type shipped=1 pin
  entry="$(git show "origin/main:$CONFIG" | jq -c --arg p "$p" '.packages[$p]')"
  type="$(jq -r '."release-type" // "node"' <<<"$entry")"
  unit_released "$u" || shipped=0
  if (( ! shipped )); then
    base="$(jq -r '."initial-version" // empty' <<<"$entry")"
    first="$(stage_initial_version "${base:-${line}.0}" "$new")"
    entry="$(jq -c --arg i "$first" '."initial-version" = $i' <<<"$entry")"
  fi
  TRAIN_BOARD_ROW="$p"$'\t'"$entry"
  if first_release_needs_release_as "$u" "$type" "$new"; then
    info "${u}：發布線到了它的第一個階段，入版為 ${first}（release-please 的 ${type} 策略不讀 initial-version，另提交 Release-As）"
    (( DRY_RUN )) || release_as_commit "$branch" "$u" "$p" "$first"
  elif (( ! shipped )) && first_release_hidden "$p" "$(jq -r '."last-release-sha" // empty' "$CONFIG")" HEAD; then
    pin="$(unit_first_version "$type" "${base:-${line}.0}" "$new" "$line" "$(manifest_version "$p")")"
    info "${u}：發布線到了它的第一個階段，入版為 ${pin}（它可發版的 commit 都在 last-release-sha 之前，release-please 會漏掉它，另提交 Release-As）"
    (( DRY_RUN )) || release_as_commit "$branch" "$u" "$p" "$pin"
  else
    info "${u}：發布線到了它的第一個階段，入版為 ${first:-$new}（${new} 階段，不寫 Release-As）"
  fi
}

# config_with_entering <config file> [<row>...] → the config with each row ("<path><TAB><entry json>", from
# train_board_unit) added as a package entry, then with the linked-versions entries of main's config added back
# whose members are all in the config now. cut-release.sh drops an entry while a member is deferred, because it would
# name a component the config lacks. Once the last member boards the group has to return, or the members stop
# sharing one version. An entry the config already has, and one that still lacks a member, are left as they are.
config_with_entering() {
  local f="$1" row out groups
  shift
  out="$(cat "$f")"
  for row in "$@"; do
    [[ -n "$row" ]] || continue
    out="$(jq --arg p "${row%%$'\t'*}" --argjson e "${row#*$'\t'}" '.packages[$p] = $e' <<<"$out")"
  done
  groups="$(git show "origin/main:$CONFIG" | jq -c '[(.plugins // [])[] | select(.type == "linked-versions")]')"
  jq --argjson mg "$groups" '
    [.packages | to_entries[] | (.value.component // (.key | split("/")[1]))] as $have
    | (.plugins // []) as $cur
    | .plugins = ($cur + [$mg[] | . as $g
        | select(($cur | any(.type == "linked-versions" and ((.components // []) | sort) == (($g.components // []) | sort))) | not)
        | select((($g.components // []) - $have) | length == 0)])' <<<"$out"
}

# train_board_deferred <branch> <target> → before GA, brings every unit still deferred into the config at the stage the
# line puts it in at <target>. A unit the line never reached before ga (its stages start at beta, the train went from
# alpha to ga) would otherwise never enter the config: train_release_ga only reads the config's units, and the
# train's Release PR would leave it and its linked-versions group at the old version. It runs in finalize-release.sh
# --phase ga after the gates, which end before anything is committed, and before train_release_ga, which then treats
# the unit like any other. One commit changes the config. Units already in the config are left alone. Under
# DRY_RUN it only lists the moves.
train_board_deferred() { # train_board_deferred <branch> <target>
  local branch="$1" target="$2" u p new row map='{}' tmp
  local -a units=() entering=()
  while IFS= read -r u; do [[ -n "$u" ]] && units+=("$u"); done < <(train_boarded_units)
  while read -r u new; do
    [[ -n "$new" ]] || continue
    jq -e --arg u "$u" '.packages | to_entries | any((.value.component // (.key | split("/")[1])) == $u)' "$CONFIG" >/dev/null && continue
    p="$(train_unit_config_path "$u")"
    [[ -n "$p" ]] || die "找不到 ${u} 在 ${CONFIG} 的路徑"
    map="$(jq -c --arg p "$p" --arg s "$new" '. + {($p): $s}' <<<"$map")"
    train_board_unit "$branch" "$u" "$p" "$new"
    entering+=("$TRAIN_BOARD_ROW")
  done < <(train_assign_stages "$target" "${units[@]}")
  (( ${#entering[@]} )) || return 0
  if (( DRY_RUN )); then info "[dry-run] ${CONFIG}：待命單元入版，補回共享版號群組"; return 0; fi
  tmp="$(mktemp)"
  config_with_entering "$CONFIG" "${entering[@]}" > "$tmp"
  config_with_stages "$tmp" "$map" > "$tmp.2" && mv "$tmp.2" "$CONFIG"; rm -f "$tmp"
  git add "$CONFIG"
  git commit -q -m "chore($branch): board deferred units for $target" -m "還在待命的單元在 $target 前入版，共享版號群組成員到齊時補回 linked-versions 條目。"
}

# Move the train to the line stage <target>: every unit whose stage changes under it enters the new
# stage. A unit that already shipped a prerelease in this train gets one commit carrying
# "Release-As: <version>" (1.2.0-alpha.3 → 1.2.0-beta.1), because release-please only bumps the trailing
# number of a version that is already a prerelease and never reads prerelease-type. A unit that has not
# shipped yet only has its config changed, and its first version lands in the new stage, with one exception:
# a python or rust unit with no <component>/v* tag on the remote (unit_released). release-please ignores
# initial-version for them and counts on from the manifest, so it gets "Release-As: <first version>"
# (unit_first_version) whether it is new to the branch config or already in it with a stable manifest version
# or no manifest entry (0.1.0 + feat → 0.2.0-alpha.1 otherwise). A manifest version above the base stops the
# script. The branch config then carries the new first version as its initial-version. A unit that has a tag
# only has its config changed. Units whose stage stays put are left alone. The config change is one more
# commit. Under DRY_RUN it only lists the moves.
train_enter_stage() { # train_enter_stage <branch> <target>
  local branch="$1" target="$2" u p cur old new next id map='{}' entry line base first type
  local -a retitled=()
  local -a units=() entering=()
  while IFS= read -r u; do [[ -n "$u" ]] && units+=("$u"); done < <(train_boarded_units)
  line="${branch#release/v}"
  while read -r u new; do
    # a deferred unit is not in this branch's config, so its path and settings come from main's
    p="$(train_unit_config_path "$u")"
    [[ -n "$p" ]] || die "找不到 ${u} 在 ${CONFIG} 的路徑"
    old="$(config_unit_stage "$p")"
    if [[ -z "$new" ]]; then info "= ${u} 還沒到它的第一個階段，繼續待命"; continue; fi
    map="$(jq -c --arg p "$p" --arg s "$new" '. + {($p): $s}' <<<"$map")"
    if [[ -z "$old" ]]; then
      train_board_unit "$branch" "$u" "$p" "$new"
      entering+=("$TRAIN_BOARD_ROW")
      continue
    fi
    [[ "$new" != "$old" ]] || { info "= ${u} 留在 ${old}"; continue; }
    cur="$(manifest_version "$p")"
    if [[ "$cur" != *-* ]]; then
      type="$(unit_release_type "$p")"
      if first_release_needs_release_as "$u" "$type" "$new"; then
        base="$(unit_main_base_version "$p" "$line")"
        [[ -n "$cur" ]] && version_above_base "$cur" "$base" \
          && die "${u} 的 manifest 版號 ${cur:-（無）} 高於基底 ${base}，沒有 tag 的單元不能用 Release-As 退回基底。先確認它有沒有發過版"
        first="$(unit_first_version "$type" "$base" "$new" "$line" "$cur")"
        info "${u}：$old → ${new}，沒有 tag，第一次發版寫 Release-As ${first}（${type} 策略不讀 initial-version，會從 manifest 的 ${cur:-（無條目）} 往上算）"
        if (( ! DRY_RUN )); then
          release_as_commit "$branch" "$u" "$p" "$first"
          retitled+=("$p"$'\t'"$first")
        fi
      else
        info "${u}：$old → ${new}（本次發布還沒發過 prerelease，只改設定）"
      fi
      continue
    fi
    id="${cur#*-}"; id="${id%%.*}"
    if is_stage "$id" && (( $(stage_index "$id") >= $(stage_index "$new") )); then
      die "${u} 的版號 ${cur} 已在 ${id}，不能再進入 ${new}"
    fi
    next="$(stage_version "$cur" "$new")"
    info "${u}：$cur → $next"
    (( DRY_RUN )) && continue
    release_as_commit "$branch" "$u" "$p" "$next"
  done < <(train_assign_stages "$target" "${units[@]}")
  if (( DRY_RUN )); then info "[dry-run] ${CONFIG}：階段改變的單元改到新的 prerelease-type，發布線階段 → ${target}"; return 0; fi
  local tmp; tmp="$(mktemp)"
  local row
  config_with_entering "$CONFIG" "${entering[@]:-}" > "$tmp"
  config_with_stages "$tmp" "$map" > "$tmp.2" && mv "$tmp.2" "$CONFIG"; rm -f "$tmp"
  for row in "${retitled[@]:-}"; do
    [[ -n "$row" ]] || continue
    jq --arg p "${row%%$'\t'*}" --arg i "${row#*$'\t'}" '.packages[$p]["initial-version"] = $i' "$CONFIG" > "$CONFIG.2" && mv "$CONFIG.2" "$CONFIG"
  done
  git add "$CONFIG"
  git commit -q -m "chore($branch): enter $target" -m "各單元的 prerelease-type 依政策檔改到新階段，之後才第一次發版的單元也直接落在新階段。

Release-Train-Stage: $target"
}

# release-please 依「commit 觸及哪些路徑」歸屬 Release-As，所以這個 commit 必須觸及本單元路徑；又不能
# 是空的，因為空 commit 會被歸屬到所有路徑（src/manifest.ts 的 CommitSplit includeEmpty: true），一個
# 單元的 Release-As 就會污染其他單元。標記檔為此存在，時間戳讓重跑時仍產生真實 diff。它只活在發布
# 分支上，merge-back 會先刪掉再算差異，不進 main。
# 發布套件時標記檔還在單元目錄裡，所以每個套件單元的打包設定都要讓它不進套件：
#   - npm：package.json 的 files 白名單不列它。
#   - crates.io：Cargo.toml 寫 exclude。有 include 時 cargo 忽略 exclude，改成不把它列進 include。
#   - PyPI：uv_build 只打包模組目錄，不會收進它。換成會收整個目錄的後端（例如 hatchling）時，
#     sdist 要排除它。
# 核對方式：cargo package --list、npm pack --dry-run、解開 uv build 的產物，都不該出現 .release-marker。
# train_bring_commit <branch> <sha>: cherry-pick <sha> from main onto the release branch that is checked out, for a unit whose
# directory the base of the train does not have (cut-release.sh). The files the train manages stay as the branch has them
# (RELEASE_REBUILD_PATHS and the manifest: the opening commit wrote the scoped config, the merged manifest and main's
# tooling, and a cherry-pick must not undo that), whether the pick conflicts there or merges cleanly. Any other conflict
# stops the script with the files listed; the branch is not pushed yet, so the person resolves it or starts over. The
# commit keeps the author and message of <sha>, with git's "(cherry picked from commit ...)" line.
train_bring_commit() {
  local branch="$1" c="$2" pre f out
  local -a managed=() left=()
  pre="$(git rev-parse HEAD)"
  out="$(git cherry-pick --no-commit "$c" 2>&1)" || true
  mapfile -t managed < <(git diff --name-only "$pre" -- "${RELEASE_REBUILD_PATHS[@]}" "$MANIFEST"; git diff --name-only --diff-filter=U -- "${RELEASE_REBUILD_PATHS[@]}" "$MANIFEST")
  for f in "${managed[@]+"${managed[@]}"}"; do
    [[ -n "$f" ]] || continue
    if git cat-file -e "$pre:$f" 2>/dev/null; then git checkout -q "$pre" -- "$f"; else git rm -q -f --ignore-unmatch -- "$f"; fi
  done
  mapfile -t left < <(git diff --name-only --diff-filter=U)
  if (( ${#left[@]} )); then
    printf '%s\n' "$out" >&2
    die "cherry-pick ${c:0:7} 到 ${branch} 時，這些檔衝突：${left[*]}。${branch} 還沒推送：解完衝突後 git add 並 git commit -C ${c:0:7}，再推送 ${branch}；或 git cherry-pick --abort、切回原本的分支、刪掉本機的 ${branch} 後重開"
  fi
  git commit -q --allow-empty --author="$(git log -1 --format='%an <%ae>' "$c")" --date="$(git log -1 --format=%aI "$c")" \
    --cleanup=whitespace -F - <<<"$(git log -1 --format=%B "$c")

(cherry picked from commit $c)"
  git cherry-pick --quit 2>/dev/null || true
}

release_as_commit() { # release_as_commit <branch> <unit> <path> <version>
  local branch="$1" u="$2" p="$3" v="$4"
  # a unit that boarded a train rebuilt from a tag older than the unit has no directory on the branch yet
  mkdir -p "$p"
  {
    printf '%s\n' "$v"
    printf '%s\n' "#"
    printf '%s\n' "# 由發布腳本在推進階段或 GA 時寫入，用途只有一個：讓帶 Release-As footer 的"
    printf '%s\n' "# commit 觸及本單元路徑且非空。發布結束前會被刪除，不會進入預設分支。"
    printf '%s\n' "# 理由見 docs/decisions/adr/004-release-engine.md 第 6、33 項。"
    printf '%s\n' "# released from $branch at $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  } > "$p/.release-marker"
  git add "$p/.release-marker"
  git commit -q -m "chore($branch): $u $v" -m "Release-As: $v"
}
