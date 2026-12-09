#!/usr/bin/env bash
# Checks that the fact rows already published are not changed: for every published facts package (facts_published_dirs: the
# aggregates, and the single-layer packages published on their own) it takes the newest published version that is not above the
# version in this checkout, and runs `fact-kit diff --published <published index> <built index>` on every built entry
# (dist/<entry>/index.json). A row that a published version has must stay as it was, so a changed or removed row fails.
#
# Which version is the base: the line is the major.minor of the package.json version of the package in this checkout. The base is
# the highest published version that is not above the checkout version, with semver order (a prerelease sorts below its
# release). A version of the line above the checkout is not taken, so a branch opened before that release compares against
# the version it started from. On main and on a release line after its merge back the checkout is the latest version, so this
# is the highest version of the line, else the highest version of an earlier line.
# A package that has no such version on its registry (the registry answers 404, or the list is empty) is skipped with one line.
# A registry that answers anything else (401, 403, a network error after 3 asks) fails, because that is not "nothing published".
#
# usage: check-facts-published.sh
#   env: FACTS_REGISTRY_TOKEN  token for a registry that is not https://registry.npmjs.org (GitHub Packages asks for one even to
#                              read). It goes into a temporary npm userconfig of mode 600 that NPM_CONFIG_USERCONFIG points to,
#                              never onto a command line, and is only written for the registry of the package. Without it a
#                              package on such a registry fails.
#        RETRY_SLEEP         seconds between asks of the registry (5)
# Exit status: 0 nothing published was changed, or nothing is published yet; 1 a published row changed, or a registry,
# the pack or fact-kit failed (fact-kit older than 0.16.0 has no --published and fails too).
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
cd "$REPO_ROOT"
has_facts || { info "⊘ 沒有 facts/，略過已發布列比對"; exit 0; }

NPMJS="https://registry.npmjs.org"
SEMVER="$REPO_ROOT/node_modules/.bin/semver"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/facts-published.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# registry_url <package.json> → the registry the package is published to
registry_url() { local r; r="$(jq -r '.publishConfig.registry // empty' "$1")"; printf '%s\n' "${r:-$NPMJS}"; }

# write_userconfig <file> <name> <registry>: the npm userconfig for one package. The token is only written for a registry that
# is not npmjs, so it never goes to a host it was not meant for.
write_userconfig() {
  local file="$1" name="$2" reg="$3" host
  ( umask 077; : > "$file" )
  [[ "$reg" == "$NPMJS" || -z "${FACTS_REGISTRY_TOKEN:-}" ]] && return 0
  host="${reg#*:}"; host="${host%/}/"
  {
    [[ "$name" == @*/* ]] && printf '%s\n' "${name%%/*}:registry=$reg"
    printf '%s\n' "${host}:_authToken=${FACTS_REGISTRY_TOKEN}"
  } >> "$file"
}

# published_versions <name> <registry> <userconfig> → the versions of the package, one per line. Returns 0 with nothing printed
# when the registry has no such package, 1 on any other failure. The read goes through read_retry, which asks again after a
# transient error (a 5xx or a dropped connection) and stops at once on any other.
# Only stdout is read as the list: npm writes warnings to stderr (for example "Unknown env config" for a pnpm setting in the
# environment), and stderr is read only to tell why a call failed.
published_versions() {
  local name="$1" reg="$2" cfg="$3" out errf
  errf="$(mktemp)"
  if out="$(NPM_CONFIG_USERCONFIG="$cfg" read_retry npm view "$name" versions --json --registry "$reg" 2>"$errf")"; then
    rm -f "$errf"
    jq -r 'if type == "array" then .[] elif type == "string" then . else empty end' <<<"$out" 2>/dev/null || { warn "${name}：registry 回的版本清單讀不懂：$out"; return 1; }
    return 0
  fi
  out="${out}"$'\n'"$(<"$errf")"
  rm -f "$errf"
  if grep -qE 'E404|404 Not Found|code": ?"E404' <<<"$out"; then return 0; fi
  if grep -qE 'E401|E403|401 Unauthorized|403 Forbidden' <<<"$out"; then warn "${name}：registry $reg 拒絕讀取（401 或 403），token 沒有 packages: read 或不屬於這個套件：$out"; return 1; fi
  warn "${name}：向 $reg 取版本清單失敗：$out"
  return 1
}

# base_version <checkout version> <versions on stdin> → the highest version that is not above the checkout version, nothing when none
base_version() {
  local -a all=()
  mapfile -t all < <(grep -v '^$' || true)
  (( ${#all[@]} )) || return 0
  "$SEMVER" -p -r "<=$1" "${all[@]}" 2>/dev/null | tail -1 || true
}

[[ -x "$SEMVER" ]] || die "$SEMVER 不存在（先在倉庫根目錄執行 pnpm install）"
# need_published_flag: fact-kit before 0.16.0 has no --published; say so once, at the first package that has something to
# compare, instead of failing in the middle of it. A repository with nothing published never needs the flag.
FLAG_CHECKED=0
need_published_flag() {
  (( FLAG_CHECKED )) && return 0
  local probe
  probe="$(fact_kit diff --published /dev/null /dev/null 2>&1 || true)"
  if grep -qi "unknown option" <<<"$probe"; then
    die "這版 fact-kit 的 diff 沒有 --published（需要 0.16.0 以上），升級 facts 套件的 fact-kit 依賴再執行"
  fi
  FLAG_CHECKED=1
}

dirs="$(facts_published_dirs)"
failed=0 count=0
while IFS= read -r dir; do
  [[ -n "$dir" ]] || continue
  rel="${dir#"$REPO_ROOT"/}"
  name="$(jq -r '.name // empty' "$dir/package.json")"
  version="$(jq -r '.version // empty' "$dir/package.json")"
  [[ -n "$name" && -n "$version" ]] || die "$rel/package.json 沒有 name 或 version"
  reg="$(registry_url "$dir/package.json")"
  count=$((count + 1))
  if [[ "$reg" != "$NPMJS" && -z "${FACTS_REGISTRY_TOKEN:-}" ]]; then
    warn "$name 發布在 ${reg}，讀它要 token，但環境變數 FACTS_REGISTRY_TOKEN 沒設（CI 用 \${{ github.token }}，job 要有 packages: read）"
    failed=$((failed + 1)); continue
  fi
  cfg="$WORK/npmrc-$count"
  write_userconfig "$cfg" "$name" "$reg"
  if ! versions="$(published_versions "$name" "$reg" "$cfg")"; then failed=$((failed + 1)); continue; fi
  IFS=. read -r major minor _ <<<"$version"; line="$major.$minor"
  base="$(base_version "$version" <<<"$versions")"
  if [[ -z "$base" ]]; then
    info "⊘ ${name}：還沒有已發布版本，略過（checkout 版本 ${version}，registry ${reg}）"
    continue
  fi
  need_published_flag
  info "基準 $name@${base}（checkout $rel 是 ${version}，線 ${line}）"
  packed="$WORK/pack-$count"
  mkdir -p "$packed"
  if ! ( cd "$packed" && NPM_CONFIG_USERCONFIG="$cfg" npm pack "$name@$base" --registry "$reg" --silent >/dev/null && tar -xzf ./*.tgz ); then
    warn "$name@$base 的已發布內容取不下來"
    failed=$((failed + 1)); continue
  fi
  out="$(fact_kit build --cwd "$dir" 2>&1)" || { printf '%s\n' "$out" >&2; die "建置 $rel 失敗（facts 的依賴裝了嗎？先在倉庫根目錄執行 pnpm install）"; }
  entries=0
  for built in "$dir"/dist/*/index.json; do
    [[ -f "$built" ]] || continue
    entry="$(basename "$(dirname "$built")")"
    entries=$((entries + 1))
    old="$packed/package/dist/$entry/index.json"
    if [[ ! -f "$old" ]]; then
      info "  ⊘ ${entry}：$name@$base 沒有這個 entry，是新的，略過"
      continue
    fi
    if out="$(fact_kit diff --published "$old" "$built" 2>&1)"; then
      info "  ✓ ${entry}：沒有已發布的列被改或被刪（對 $name@${base}）"
    else
      printf '%s\n' "$out" >&2
      warn "$name@$base 已發布的列被改或被刪：$rel 的 entry $entry"
      failed=$((failed + 1))
    fi
  done
  if (( entries == 0 )); then warn "$rel 建置後沒有 dist/*/index.json"; failed=$((failed + 1)); fi
  for old in "$packed"/package/dist/*/index.json; do
    [[ -f "$old" && ! -f "$dir/dist/$(basename "$(dirname "$old")")/index.json" ]] || continue
    warn "$name@$base 有 entry $(basename "$(dirname "$old")")，這個檢出建不出它"
    failed=$((failed + 1))
  done
done <<<"$dirs"
(( failed == 0 )) || die "$failed 項已發布列的比對失敗（共 $count 個發布的 facts 套件）"
if (( count > 0 )); then info "全部 $count 個發布的 facts 套件通過"; else info "⊘ 沒有發布的 facts 套件（都是 private），略過"; fi
