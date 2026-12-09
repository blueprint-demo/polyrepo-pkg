#!/usr/bin/env bash
# fact-kit steps of the release scripts: which component package describes which unit,
# pinning "next" rows, the --train check, and settling "since" conflicts. Source it through common.sh; do
# not execute. A repository without facts/fact-kit.config.json has none of this, and every function here
# is a no-op or reports "no facts" so the scripts run unchanged.

has_facts() { [[ -f "$REPO_ROOT/facts/fact-kit.config.json" ]]; }

# fact-kit comes from the facts workspace package. pnpm -C changes the working directory, so every path
# passed to it must be absolute.
fact_kit() { pnpm -C "$REPO_ROOT/facts" exec fact-kit "$@"; }

# facts_roots → the directory of each aggregate package, one per line: facts/ itself, then each facts/*/ whose
# fact-kit.config.json has an "aggregate" key. Such a directory is another aggregate package, a shared package
# published on its own (facts/<RepoName>-shared-facts), and not a component of facts/. A component package's
# own fact-kit.config.json has no "aggregate" key. Only the packages' own files are read and nothing
# outside facts/.
facts_roots() {
  has_facts || return 0
  local f
  printf '%s\n' "$REPO_ROOT/facts"
  for f in "$REPO_ROOT"/facts/*/fact-kit.config.json; do
    [[ -f "$f" ]] && jq -e 'has("aggregate")' "$f" >/dev/null 2>&1 && printf '%s\n' "$(dirname "$f")"
  done
  return 0
}

# facts_package_dir <package name> [<aggregate dir>] → the directory under the aggregate dir (facts/ when not
# given) whose package.json carries that name
facts_package_dir() {
  local f root="${2:-$REPO_ROOT/facts}"
  for f in "$root"/*/package.json; do
    [[ -f "$f" ]] || continue
    if [[ "$(jq -r '.name // empty' "$f")" == "$1" ]]; then dirname "$f"; return 0; fi
  done
  return 1
}

# facts_components → "<dir>\t<unit>" per component package that an aggregate lists, then per single-layer shared
# package. facts/'s own aggregate gives the package's directory name as the unit; another aggregate (facts_roots)
# gives its own directory name, because its components belong to the shared unit that directory is. The third
# case is a facts/*/ whose fact-kit.config.json has no "aggregate" key and whose package.json is not private: it
# has nothing to aggregate and is published on its own, so it is itself the component and its directory name is
# the unit. A private facts/*/ without an "aggregate" key is a component that an aggregate lists, never a unit.
# A fourth case is found through release-please-config.json (config_dirs_with): a package whose own directory holds a
# fact-kit.config.json without an "aggregate" key, wherever it sits (demos/_facts), is a single-layer package like the
# third case, and its unit is the component the config gives it. A directory already listed above is not listed twice.
# The unit is what a release unit is called, and the callers keep the rows of the units they were given. The built "describes" is not read here: it follows
# the version file of the unit's directory, which is still 0.0.0 until the unit's first Release PR is merged (then
# "describes" is {}), so a unit's first release would find no component package and its "next" rows would stay unpinned. The aggregate itself never appears.
# Builds each package first, so a caller can read the built indexes afterwards.
facts_components() {
  has_facts || return 0
  local root pkg dir out unit cfg p c
  local -A seen=()
  while IFS= read -r root; do
    seen[$root]=1
    unit=""; [[ "$root" == "$REPO_ROOT/facts" ]] || unit="${root##*/}"
    while IFS= read -r pkg; do
      dir="$(facts_package_dir "$pkg" "$root")" || { warn "${root#"$REPO_ROOT"/}/fact-kit.config.json 的 aggregate 列了 ${pkg}，但 ${root#"$REPO_ROOT"/}/ 底下找不到這個套件"; continue; }
      out="$(fact_kit build --cwd "$dir" 2>&1)" || { printf '%s\n' "$out" >&2; die "建置 ${dir#"$REPO_ROOT"/} 失敗（facts 的依賴裝了嗎？先在倉庫根目錄執行 pnpm install）"; }
      seen[$dir]=1
      printf '%s\t%s\n' "$dir" "${unit:-${dir##*/}}"
    done < <(jq -r '.aggregate // {} | to_entries[] | .value' "$root/fact-kit.config.json")
  done < <(facts_roots)
  for cfg in "$REPO_ROOT"/facts/*/fact-kit.config.json; do
    [[ -f "$cfg" ]] || continue
    dir="$(dirname "$cfg")"
    jq -e 'has("aggregate")' "$cfg" >/dev/null 2>&1 && continue
    [[ -f "$dir/package.json" ]] || continue
    [[ "$(jq -r '.private // false' "$dir/package.json")" == "true" ]] && continue
    out="$(fact_kit build --cwd "$dir" 2>&1)" || { printf '%s\n' "$out" >&2; die "建置 ${dir#"$REPO_ROOT"/} 失敗（facts 的依賴裝了嗎？先在倉庫根目錄執行 pnpm install）"; }
    seen[$dir]=1
    printf '%s\t%s\n' "$dir" "${dir##*/}"
  done
  while IFS=$'\t' read -r p c; do
    dir="$REPO_ROOT/$p"
    [[ -z "${seen[$dir]:-}" ]] || continue
    jq -e 'has("aggregate")' "$dir/fact-kit.config.json" >/dev/null 2>&1 && continue
    [[ -f "$dir/package.json" ]] || continue
    out="$(fact_kit build --cwd "$dir" 2>&1)" || { printf '%s\n' "$out" >&2; die "建置 ${dir#"$REPO_ROOT"/} 失敗（facts 的依賴裝了嗎？先在倉庫根目錄執行 pnpm install）"; }
    seen[$dir]=1
    printf '%s\t%s\n' "$dir" "$c"
  done < <(config_dirs_with fact-kit.config.json)
  return 0
}

# facts_published_dirs → the directory of every facts package that is published, one per line: each aggregate package
# (facts_roots), then each component or single-layer package facts_components lists. A package whose package.json says
# "private": true is left out, because nothing of it is on a registry. Builds the component packages first (facts_components),
# so a caller can build the aggregates and read the built indexes afterwards.
facts_published_dirs() {
  has_facts || return 0
  local dir comps
  local -A seen=()
  comps="$(facts_components)"
  while IFS= read -r dir; do
    [[ -n "$dir" && -z "${seen[$dir]:-}" ]] || continue
    seen[$dir]=1
    [[ -f "$dir/package.json" ]] || continue
    [[ "$(jq -r '.private // false' "$dir/package.json")" == "true" ]] && continue
    printf '%s\n' "$dir"
  done < <(facts_roots; cut -f1 <<<"$comps")
  return 0
}

# facts_package_dirs → every component package directory, one per line: a facts/*/ or a directory under another aggregate
# (facts_roots) that has a package.json and a fact-kit.config.json or a facts/ directory, or a directory
# release-please-config.json lists with a fact-kit.config.json. A directory whose fact-kit.config.json has an "aggregate" key
# is an aggregate, not a component. Unlike facts_components it lists a package whatever its directory is called, so a
# caller can find the packages that no unit name reaches.
facts_package_dirs() {
  has_facts || return 0
  local root p c d
  local -A seen=()
  while IFS= read -r d; do
    [[ -n "$d" && -z "${seen[$d]:-}" ]] || continue
    seen[$d]=1
    [[ -f "$d/package.json" && ( -f "$d/fact-kit.config.json" || -d "$d/facts" ) ]] || continue
    jq -e 'has("aggregate")' "$d/fact-kit.config.json" >/dev/null 2>&1 && continue
    printf '%s\n' "$d"
  done < <(
    while IFS= read -r root; do
      for d in "$root"/*/; do [[ -d "$d" ]] && printf '%s\n' "${d%/}"; done
    done < <(facts_roots)
    while IFS=$'\t' read -r p c; do printf '%s\n' "$REPO_ROOT/$p"; done < <(config_dirs_with fact-kit.config.json)
  )
  return 0
}

# facts_component_of <package dir> → the component each built index of the package describes, the way fact-kit check reads it
# for --train (componentOf): the one key of "describes", else the package name without its scope, "-facts" and publish target
# suffix. This does not follow the version file: on a unit's first release "describes" is {} and the package name still
# gives the unit. An index that describes several components gives nothing. Build the package first.
facts_component_of() {
  local f
  for f in "$1"/dist/*/index.json; do
    [[ -f "$f" ]] || continue
    jq -r '(.describes // {} | keys) as $k
      | if ($k | length) == 1 then $k[0]
        elif ($k | length) > 1 or (.package | type) != "string" then empty
        else .package | sub("^@[^/]+/"; "") | sub("-facts(\\.[a-z0-9]+)?$"; "") end' "$f"
  done | sort -u
}

# facts_pin <unit> <version>: turn the "next" rows of the unit's component packages into <version>.
# Prints nothing; the caller looks at git status.
facts_pin() {
  local dir unit comps
  comps="$(facts_components)"
  while IFS=$'\t' read -r dir unit; do
    [[ "$unit" == "$1" ]] || continue
    info "pin $unit → ${2}（${dir#"$REPO_ROOT"/}）"
    fact_kit pin --version "$2" --cwd "$dir" >/dev/null || die "fact-kit pin 失敗：$dir"
  done <<<"$comps"
}

# facts_locate_problems <package dir> <check output>: fact-kit reports a row by id and JSON pointer, so find
# the line of that row in the sources and print it as <file>:<line>. The id is searched whole first, then by
# its last segment (the name a factsOf helper adds the tool and prefix to).
facts_locate_problems() {
  local dir="$1" id hit
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    hit="$(grep -rnF --include='*.ts' --exclude-dir=node_modules --exclude-dir=dist "'$id'" "$dir/facts" | head -1 || true)"
    [[ -n "$hit" ]] || hit="$(grep -rnF --include='*.ts' --exclude-dir=node_modules --exclude-dir=dist "'${id##*.}'" "$dir/facts" | head -1 || true)"
    [[ -n "$hit" ]] || continue
    hit="${hit#"$REPO_ROOT"/}"
    printf '%s\n' "  → ${id}：$(cut -d: -f1,2 <<<"$hit")" >&2
  done < <(sed -nE 's/^[a-z-]+: ([^ :]+): .*/\1/p' <<<"$2")
}

# facts_train_check <unit>=<version>... → runs `fact-kit check --train` for the component packages of those units: the ones
# facts_components gives the unit, and every other package whose facts describe it (facts_component_of). The second kind was
# not pinned, because the pin only reaches the first kind, so a "next" row left in it fails the check with its <file>:<line>
# instead of shipping; the script prints which package that is. Prints the problems (each with its <file>:<line>) and returns 1
# on any. A repository without facts, or no package that describes the units, passes.
facts_train_check() {
  has_facts || { info "⊘ 沒有 facts/，略過 fact-kit check"; return 0; }
  local pair unit dir u failed=0 out
  local -a train=() dirs=() others=()
  local -A seen=() in_train=()
  local comps; comps="$(facts_components)"
  for pair in "$@"; do
    unit="${pair%%=*}"
    in_train[$unit]=1
    train+=(--train "$pair")
    while IFS=$'\t' read -r dir u; do
      [[ "$u" == "$unit" ]] || continue
      [[ -n "${seen[$dir]:-}" ]] || { seen[$dir]=1; dirs+=("$dir"); }
    done <<<"$comps"
  done
  while IFS= read -r dir; do [[ -z "${seen[$dir]:-}" ]] && others+=("$dir"); done < <(facts_package_dirs)
  for dir in "${others[@]+"${others[@]}"}"; do
    out="$(fact_kit build --cwd "$dir" 2>&1)" || { printf '%s\n' "$out" >&2; die "建置 ${dir#"$REPO_ROOT"/} 失敗（facts 的依賴裝了嗎？先在倉庫根目錄執行 pnpm install）"; }
    while IFS= read -r u; do
      [[ -n "$u" && -n "${in_train[$u]:-}" ]] || continue
      warn "${dir#"$REPO_ROOT"/} 的 facts 描述 ${u}，但釘版對不到它（釘版只認目錄名稱或 release-please-config.json 給的單元名），它的 next 不會被釘，留著的 next 會讓下面的 check 失敗"
      [[ -n "${seen[$dir]:-}" ]] || { seen[$dir]=1; dirs+=("$dir"); }
    done < <(facts_component_of "$dir")
  done
  (( ${#dirs[@]} )) || { info "⊘ 沒有描述這次單元的 component 套件，略過 fact-kit check"; return 0; }
  for dir in "${dirs[@]}"; do
    if out="$(fact_kit check --cwd "$dir" "${train[@]}" 2>&1)"; then
      info "✓ fact-kit check ${dir#"$REPO_ROOT"/}（${train[*]}）"
    else
      printf '%s\n' "$out" >&2
      facts_locate_problems "$dir" "$out"
      failed=1
    fi
  done
  return "$failed"
}

# facts_settle_since_conflicts: after a failed `git apply --3way`, let fact-kit merge-since settle the
# conflicts that differ only in "since", then stage everything so the next patch applies on top. Runs from
# the repository root and without --cwd facts, so a conflict outside facts/ is listed too and stops it.
# Dies, with the <file>:<line> merge-since printed, when anything is left.
facts_settle_since_conflicts() { # facts_settle_since_conflicts <description of the commit>
  local out left
  has_facts || die "套用 $1 時衝突，請手動處理後再執行本階段"
  if ! out="$(fact_kit merge-since --cwd "$REPO_ROOT" 2>&1)"; then
    printf '%s\n' "$out" >&2
    die "套用 $1 時有 fact-kit merge-since 解不開的衝突（上面是 <檔案>:<行>），請手動處理後再執行本階段"
  fi
  # merge-since 不 stage 解完的檔，索引裡仍是 unmerged，所以不能只看 --diff-filter=U 是否為空；
  # 改看這些檔裡還有沒有衝突標記，有就停下並印出 <檔案>:<行>
  left="$(git diff -z --name-only --diff-filter=U | while IFS= read -r -d '' f; do grep -nE -e '^(<<<<<<<|>>>>>>>)' -- "$f" | sed "s#^#$f:#"; done || true)"
  [[ -z "$left" ]] || { printf '%s\n' "$left" >&2; die "套用 $1 時 merge-since 回報完成，但以上位置仍有衝突標記，請手動處理後再執行本階段"; }
  info "✓ fact-kit merge-since 解掉 since 衝突：$1"
  git add -A
}
