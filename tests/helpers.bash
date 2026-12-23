# shellcheck shell=bash
# Gemeinsames der Testdateien: frischer Temp-Ordner je Test, Fakes im PATH, Schritte aus den Workflow-Dateien ausführen.
# Nichts hier spricht mit GitHub oder Vault; git läuft echt, aber nur gegen Ordner im Temp-Ordner.
bats_require_minimum_version 1.5.0
ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"

setup() {
  local tmp="$BATS_TEST_TMPDIR"
  mkdir -p "$tmp/hub/repos" "$tmp/bin" "$tmp/home" "$tmp/runner" "$tmp/work"
  cp "$ROOT"/tests/fakes/* "$tmp/bin/"
  # Auch aus einem Git-Hook oder mit eigener Konfiguration darf nichts außerhalb des Temp-Ordners landen.
  # shellcheck disable=SC2046 # eine Liste von Namen
  unset $(git rev-parse --local-env-vars)
  export GIT_CONFIG_GLOBAL="$tmp/home/.gitconfig" GIT_CONFIG_NOSYSTEM=1 GRADLE_USER_HOME="$tmp/home/.gradle"
  export PATH="$tmp/bin:$PATH" HOME="$tmp/home" LC_ALL=C.UTF-8
  export HUB="$tmp/hub" VAULT_DIR="$tmp/vault"
  touch "$HUB/calls"
  git config --global user.name alice
  git config --global user.email alice@example.test
  git config --global init.defaultBranch main
  # Was der Runner setzt. Läuft die Suite selbst in GitHub Actions, dürfen dessen Werte nicht durchschlagen.
  unset GITHUB_BASE_REF GITHUB_HEAD_REF GITHUB_TOKEN
  export GITHUB_REPOSITORY=alice/app GITHUB_SERVER_URL=https://github.example.test GITHUB_RUN_ID=77 GITHUB_RUN_NUMBER=41
  export GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/main GITHUB_REF_NAME=main GITHUB_SHA=0000000000000000000000000000000000000000
  export GITHUB_OUTPUT="$tmp/output" GITHUB_ENV="$tmp/env" GITHUB_STEP_SUMMARY="$tmp/summary" RUNNER_TEMP="$tmp/runner"
  export GH_TOKEN=fake-token
  touch "$GITHUB_OUTPUT" "$GITHUB_ENV" "$GITHUB_STEP_SUMMARY"
  cd "$tmp/work" || return
}

# Erwarteter Fehlschlag: überspringt den Test, solange der Fehler besteht. RUN_BUGS=1 führt ihn trotzdem aus.
bug() { [ -n "${RUN_BUGS:-}" ] || skip "BUG $1"; }

# step <workflow> <job> <Name des Schritts>: führt den Schritt so aus wie der Runner (ohne „shell: bash“ kein pipefail)
step() {
  local file="$ROOT/.github/workflows/$1.yml" script="$BATS_TEST_TMPDIR/step.sh" options=(-e)
  local query=".jobs.\"$2\".steps[] | select(.name == strenv(NAME))"
  NAME="$3" yq "$query | .run" "$file" | sed 's/\${{ github.event.repository.default_branch }}/main/g' > "$script"
  [ -s "$script" ] || { echo "$1.yml hat im Job $2 keinen Schritt '$3'"; return 99; }
  ! grep -F '${{' "$script" || { echo "Ausdruck im Schritt '$3' ist hier nicht ersetzt"; return 99; }
  [ "$(NAME="$3" yq "$query | .shell" "$file")" != bash ] || options=(--noprofile --norc -eo pipefail)
  bash "${options[@]}" "$script"
}
step_output() { sed -n "s/^$1=//p" "$GITHUB_OUTPUT" | tail -n 1; }

# fails <HTTP-Status|netz> <Muster>: passende gh-Aufrufe scheitern; fails_once: nur der erste
fails() { echo "$*" >> "$HUB/fail"; }
fails_once() { echo "$*" >> "$HUB/fail-once"; }
# writes: alle gh-Aufrufe, die etwas ändern
writes() { grep -vE '^(GET|release view|issue list|vault) ' "$HUB/calls" || true; }

equal() { [ "$1" = "$2" ] || { printf 'erwartet:\n%s\nerhalten:\n%s\n' "$2" "$1"; return 1; }; }
contains() { [[ "$1" == *"$2"* ]] || { printf 'fehlt: %s\nin:\n%s\n' "$2" "$1"; return 1; }; }
lacks() { [[ "$1" != *"$2"* ]] || { printf 'unerwartet: %s\nin:\n%s\n' "$2" "$1"; return 1; }; }

# github_repo <name> [public|private] [topics, durch Komma] [weitere Felder als JSON]: Repo auf dem gespielten GitHub
github_repo() {
  local dir="$HUB/repos/alice/$1" extra="${4:-}"
  mkdir -p "$dir"
  jq -n --arg n "$1" --arg v "${2:-private}" --argjson x "${extra:-"{}"}" '
    {name: $n, visibility: $v, default_branch: "main", archived: false, is_template: false, owner: {login: "alice"}} * $x' > "$dir.json"
  jq -n --arg t "${3:-}" '{names: ($t | split(",") | map(select(. != "")))}' > "$dir/topics.json"
}
# github_ref <repo> <heads/x|tags/x> <commit>
github_ref() {
  local file="$HUB/repos/alice/$1/git/ref/$2.json"
  mkdir -p "$(dirname "$file")"
  echo "{\"object\": {\"sha\": \"$3\"}}" > "$file"
}
