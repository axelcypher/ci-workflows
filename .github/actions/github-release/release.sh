#!/usr/bin/env bash
# GitHub release from the matching CHANGELOG.md section. Used by action.yml; the notes command also works
# locally and in PR checks:
#   release.sh notes <X.Y.Z> [CHANGELOG.md]   prints the section "## [X.Y.Z]", fails if it is missing or empty
#   release.sh publish                         environment: TAG, FILES, CHANGELOG, TITLE, APPEND, TARGET, GH_TOKEN
set -euo pipefail

notes() {
  local version="$1" changelog="${2:-CHANGELOG.md}" text
  [ -f "$changelog" ] || { echo "::error::$changelog is missing" >&2; return 1; }
  # From "## [X.Y.Z]" (with or without date) up to the next "## " heading or the link definitions at the end.
  text="$(awk -v v="$version" '
    index($0, "## [" v "]") == 1 { on = 1; next }
    on && (/^## / || /^\[[^]]+\]: /) { exit }
    on { print }
  ' "$changelog")"
  # Drop leading and trailing blank lines.
  text="$(printf '%s\n' "$text" | sed -e '/./,$!d' | sed -e ':a' -e '/^\n*$/{$d;N;ba' -e '}')"
  if ! grep -q '[^[:space:]]' <<< "$text"; then
    echo "::error::$changelog has no section \"## [$version]\" with content" >&2
    return 1
  fi
  printf '%s\n' "$text"
}

publish() {
  : "${TAG:?}" "${TARGET:?}"
  local changelog="${CHANGELOG:-CHANGELOG.md}" title="${TITLE:-$TAG}" out="${RUNNER_TEMP:-/tmp}/release-notes.md"
  notes "${TAG#v}" "$changelog" > "$out"
  if [ -n "${APPEND:-}" ]; then printf '\n%s\n' "$APPEND" >> "$out"; fi
  echo "notes-file=$out" >> "${GITHUB_OUTPUT:-/dev/null}"

  shopt -s nullglob
  local files=() line matched IFS
  while IFS=$' \t' read -r line; do
    line="${line%$'\r'}"
    line="${line//\\//}" # Windows paths: backslashes would be glob escapes
    [ -n "${line// }" ] || continue
    # The line is one path or glob and may contain spaces.
    IFS=''
    # shellcheck disable=SC2206 # a glob on purpose
    matched=($line)
    unset IFS
    # No such file: several paths on one line, separated by spaces, have always worked too.
    # shellcheck disable=SC2206
    [ ${#matched[@]} -gt 0 ] && [ -e "${matched[0]}" ] || matched=($line)
    [ ${#matched[@]} -gt 0 ] || { echo "::error::no file matches $line"; return 1; }
    files+=("${matched[@]}")
  done <<< "${FILES:-}"

  # Tag run: the tag exists. Otherwise gh creates the tag with the release on TARGET; a tag created with
  # GITHUB_TOKEN starts no further run.
  local verify=() where=() pre=() at state have missing=() f name stored
  if [[ "${GITHUB_REF:-}" == refs/tags/* ]]; then
    verify=(--verify-tag)
  else
    where=(--target "$TARGET")
    at="$(git ls-remote --tags origin "refs/tags/$TAG" "refs/tags/$TAG^{}" | tail -n 1 | cut -f 1)"
    if [ -n "$at" ] && [ "$at" != "$TARGET" ]; then
      echo "::warning::$TAG already points to $at, no release for $TARGET"; return 0
    fi
  fi
  if [[ "$TAG" == *-* ]]; then pre=(--prerelease); fi

  state="$(gh release view "$TAG" --json isDraft,targetCommitish --jq '"\(.isDraft) \(.targetCommitish)"' 2> /dev/null || true)"
  if [ "${state%% *}" = false ]; then
    # Published (second run, or another job of the same release): only add missing files, never replace any.
    have="$(gh release view "$TAG" --json assets --jq '.assets[].name')"
    # GitHub stores "App Setup.msi" as "App.Setup.msi": compare with that name, too.
    for f in "${files[@]}"; do
      name="$(basename "$f")"
      stored="$(LC_ALL=C sed 's/[^A-Za-z0-9_+@-]\{1,\}/./g' <<< "$name")"
      grep -qxF -e "$name" -e "$stored" <<< "$have" || missing+=("$f")
    done
    if [ ${#missing[@]} -gt 0 ]; then gh release upload "$TAG" "${missing[@]}"; else echo "::notice::$TAG has all files"; fi
    return 0
  fi
  if [ "${state%% *}" = true ] && [ ${#where[@]} -gt 0 ] && [ "${state#* }" != "$TARGET" ]; then
    # Draft of a cancelled run on another commit: discard and start again.
    gh release delete "$TAG" --yes
    state=""
  fi
  if [ "${state%% *}" = true ]; then
    # gh creates a release with files as a draft first; finish one that was left behind.
    if [ ${#files[@]} -gt 0 ]; then gh release upload "$TAG" "${files[@]}" --clobber; fi
    gh release edit "$TAG" --draft=false --title "$title" --notes-file "$out" "${where[@]}" "${pre[@]}"
  else
    gh release create "$TAG" "${files[@]}" --title "$title" --notes-file "$out" "${verify[@]}" "${where[@]}" "${pre[@]}"
  fi
}

case "${1:-}" in
  notes) shift; notes "$@" ;;
  publish) publish ;;
  *) echo "usage: release.sh notes <X.Y.Z> [CHANGELOG.md] | publish" >&2; exit 2 ;;
esac
