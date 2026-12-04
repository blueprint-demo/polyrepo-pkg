#!/usr/bin/env bash
# Build or test the units that are not pnpm packages (Python, Rust, Go), from the rows of scripts/ci/units.json that
# composing the repository wrote. The commands are the ones of the unit's stack, the same ones blueprint's demos.yml
# runs. Swift units go through the native job, pnpm units through run-affected.sh.
# A row is { "unit": name, "lang": python|rust|go, "dir": path, "deps": [path, ...], "build": command, "test": command }.
# "deps" is optional: the directories (from the repository root) the unit reads besides its own, for example the built
# facts its tests compare the code with.
#
# Like run-affected.sh, a pull request runs only the units whose directory or one of whose deps changed since
# AFFECTED_SINCE (the base branch), and without AFFECTED_SINCE (a push to main or a train) every unit runs.
#
# usage: AFFECTED_SINCE=origin/main scripts/ci/run-units.sh build|test
#        scripts/ci/run-units.sh langs        # the languages of the units, comma-separated, for the toolchain steps
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
units="scripts/ci/units.json"
mode="${1:?usage: run-units.sh build|test|langs}"
[[ -f "$units" ]] || { [[ "$mode" == langs ]] || printf '%s\n' "[units] 沒有 ${units}，沒有其他語言的單元"; exit 0; }
case "$mode" in
  langs) jq -r '[.[].lang] | unique | join(",")' "$units"; exit 0 ;;
  build|test) ;;
  *) printf '%s\n' >&2 "usage: run-units.sh build|test|langs"; exit 2 ;;
esac
since=""
[[ -z "${AFFECTED_SINCE:-}" ]] || since="$(git merge-base "$AFFECTED_SINCE" HEAD)"
ran=0
while IFS=$'\t' read -r name dir deps cmd; do
  # deps is a comma-separated list, "-" when the row has none (tab is whitespace to read, so an empty field would be
  # swallowed); the unit's own directory comes first
  paths=("$dir")
  if [[ "$deps" != "-" ]]; then IFS=, read -ra extra <<<"$deps"; paths+=("${extra[@]}"); fi
  if [[ -n "$since" ]] && git diff --quiet "$since" HEAD -- "${paths[@]}"; then
    printf '%s\n' "[units] ${name}：${paths[*]} 自 ${AFFECTED_SINCE} 沒有變更，略過 ${mode}"
    continue
  fi
  printf '%s\n' "[units] ${name}：${mode}"
  bash -c "$cmd"
  ran=$((ran + 1))
done < <(jq -r --arg mode "$mode" '.[] | [.unit, .dir, (((.deps // []) | join(",")) | if . == "" then "-" else . end), .[$mode]] | @tsv' "$units")
printf '%s\n' "[units] ${ran} 個單元執行了 ${mode}"
