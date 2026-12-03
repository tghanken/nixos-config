# shellcheck shell=bash
# Write restic exclude patterns for every gitignored path in the git/jj repositories under
# the given roots, so build output and dependencies are not uploaded.
#
#   backup-gitignored-excludes <out-file> <keep-patterns-file> <root>...
#
# keep-patterns-file: one bash glob per line, matched against the full path of each ignored
# path (e.g. `*/.env*`, `*/bloomery/benchmarks/results*`). Matching paths are kept.
# .jj is always kept: it holds jj's change ids, operation log and workspaces.
# Repositories without .git (jj workspaces, non-colocated jj) are read with an empty git dir,
# which applies their .gitignore files the same way.
set -euo pipefail

out="$1"
keep_file="$2"
shift 2

[ -r "$keep_file" ] || {
  echo "keep-patterns file not readable: $keep_file" >&2
  exit 1
}
mapfile -t keep < <(grep -v '^[[:space:]]*\(#\|$\)' "$keep_file" || true)
empty_git="$(mktemp -d)"
trap 'rm -rf "$empty_git"' EXIT
git init -q --bare "$empty_git"

tmp="$(mktemp)"
for root in "$@"; do
  [ -d "$root" ] || continue
  find "$root" \( -name node_modules -o -name target -o -name .direnv \) -prune -o \
    \( -name .git -o -name .jj \) -printf '%h\0' -prune 2>/dev/null |
    sort -zu |
    while IFS= read -r -d '' repo; do
      if [ -e "$repo/.git" ]; then
        git_args=(-C "$repo")
      else
        git_args=(--git-dir="$empty_git" --work-tree="$repo" -C "$repo")
      fi
      git -c safe.directory='*' "${git_args[@]}" \
        ls-files -z --others --ignored --exclude-standard --directory 2>/dev/null |
        while IFS= read -r -d '' rel; do
          rel="${rel%/}"
          case "/$rel/" in */.jj/*) continue ;; esac
          for k in "${keep[@]}"; do
            # shellcheck disable=SC2053 # $k is a glob on purpose
            [[ "$repo/$rel" == $k ]] && continue 2
          done
          # Escape restic/filepath.Match metacharacters.
          printf '%s\n' "$repo/$rel" | sed 's/[][*?\\]/\\&/g'
        done
    done
done >"$tmp"

install -m 0644 "$tmp" "$out"
rm -f "$tmp"
echo "backup-gitignored-excludes: $(wc -l <"$out") ignored paths excluded" >&2
