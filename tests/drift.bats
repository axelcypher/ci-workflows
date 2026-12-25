#!/usr/bin/env bats
# drift.sh vergleicht alle Repos mit dem Standard ihrer Gruppe; drift.yml macht daraus ein Issue.
# Schlimm sind beide Irrtümer: „Keine Abweichungen“, obwohl nichts geprüft wurde, und Fehlalarme.
load helpers

drift() { bash "$ROOT/drift/drift.sh" alice; }

# good_repo <name> <gruppe> [public|private]: Repo, an dem nichts auszusetzen ist
good_repo() {
  local name="$1" group="$2" workflow item
  github_repo "$name" "${3:-private}" "typ-$group,thema-webapp,python"
  for item in $(G="$group" yq '.groups[strenv(G)].branches // .defaults.branches | .[]' "$ROOT/bootstrap/profiles.yaml"); do
    github_ref "$name" "heads/$item" 1111
  done
  for item in $(G="$group" yq '.groups[strenv(G)].secrets | keys | .[]' "$ROOT/bootstrap/profiles.yaml"); do
    secret_name "$name" "$item"
  done
  workflow="$(G="$group" yq '.groups[strenv(G)].workflow' "$ROOT/bootstrap/profiles.yaml")"
  [ -z "$workflow" ] || ci_yml "$name" "$workflow@v1"
}
secret_name() { # <repo> <NAME>
  mkdir -p "$HUB/repos/alice/$1/actions/secrets"
  echo x > "$HUB/repos/alice/$1/actions/secrets/$2"
}
ci_yml() { # <repo> <workflow@ref>, wie im Template
  local dir="$HUB/repos/alice/$1/contents/.github/workflows"
  mkdir -p "$dir"
  cat > "$dir/ci.yml" << YAML
name: CI
on: [push, pull_request]
concurrency:
  group: ci-\${{ github.ref }}
jobs:
  ci:
    # Eigene Runner (self-hosted) nur für private Repos.
    uses: axelcypher/ci-workflows/.github/workflows/$2
    with:
      runs-on: \${{ github.event.repository.private && vars.RUNNER_PROFIL == 'homelab' && '["self-hosted","homelab"]' || '"ubuntu-latest"' }}
YAML
}
edit_ci_yml() { sed -i "$2" "$HUB/repos/alice/$1/contents/.github/workflows/ci.yml"; } # <repo> <sed-Ausdruck>

# Genau diese Befunde, in dieser Reihenfolge, und die Zahl am Ende stimmt.
expect_findings() {
  run drift
  [ "$status" -eq 0 ] || return 1
  equal "$(grep '^- ' <<< "$output" | cut -c3-)" "$(printf '%s\n' "$@")" || return 1
  equal "$(tail -n 1 <<< "$output")" "drift $#"
}

@test "Repos nach Standard: keine Abweichung, in keiner Gruppe" {
  local group
  for group in $(yq '.groups | keys | .[]' "$ROOT/bootstrap/profiles.yaml"); do good_repo "$group" "$group"; done
  good_repo offen container public
  run drift
  [ "$status" -eq 0 ]
  contains "$output" "Keine Abweichungen."
  equal "$(tail -n 1 <<< "$output")" "drift 0"
}

@test "nach bootstrap.sh hat der Wächter nichts zu beanstanden" {
  github_repo app
  github_ref app heads/main 1111
  ci_yml app container.yml@v1
  mkdir -p "$VAULT_DIR/apps/extern/github/deploy-app"
  tee "$VAULT_DIR/apps/extern/github/deploy-app/APP_ID" "$VAULT_DIR/apps/extern/github/deploy-app/PRIVATE_KEY" <<< x
  expect_findings "typ-Topic fehlt" "thema-Topic: fehlt (genau eins erwartet)"
  bash "$ROOT/bootstrap/bootstrap.sh" alice/app --group container --thema thema-webapp
  run drift
  equal "$(tail -n 1 <<< "$output")" "drift 0"
}

@test "Topics: unbekanntes typ-, fehlendes und doppeltes thema-" {
  good_repo app container
  jq '.names = ["typ-containr", "thema-webapp"]' <<< '{}' > "$HUB/repos/alice/app/topics.json"
  expect_findings "typ-Topic typ-containr unbekannt"
  jq '.names = ["typ-container"]' <<< '{}' > "$HUB/repos/alice/app/topics.json"
  expect_findings "thema-Topic: fehlt (genau eins erwartet)"
  jq '.names = ["typ-container", "thema-webapp", "thema-veil"]' <<< '{}' > "$HUB/repos/alice/app/topics.json"
  expect_findings "thema-Topic: thema-webapp,thema-veil (genau eins erwartet)"
}

@test "Branch dev fehlt: Befund, außer die Gruppe hat keinen" {
  good_repo app container
  good_repo infra gitops
  rm "$HUB/repos/alice/app/git/ref/heads/dev.json"
  expect_findings "Branch dev fehlt"
}

@test "Workflow fehlt oder gehört zu einer anderen Gruppe" {
  good_repo app container
  ci_yml app tauri.yml@v1
  expect_findings "kein Workflow ruft ci-workflows/container.yml auf"
  rm -r "$HUB/repos/alice/app/contents"
  expect_findings "kein Workflow ruft ci-workflows/container.yml auf"
}

@test "Workflow ohne concurrency" {
  good_repo app container
  edit_ci_yml app '/^concurrency:/,+1d'
  expect_findings "ohne concurrency: .github/workflows/ci.yml "
}

@test "Workflow auskommentiert oder nicht auf v1: der Standard ist nicht erfüllt" {
  bug "CW-7: ein auskommentierter Aufruf oder ein anderer Stand als @v1 gilt als Aufruf des Gruppen-Workflows"
  good_repo app container
  edit_ci_yml app 's/^    uses:/    # uses:/'
  expect_findings "kein Workflow ruft ci-workflows/container.yml auf"
  ci_yml app container.yml@probe
  run drift
  equal "$(tail -n 1 <<< "$output")" "drift 1"
}

@test "Secrets: fehlende und alte Namen, nur ganze Namen zählen" {
  good_repo app container
  rm "$HUB/repos/alice/app/actions/secrets/DEPLOY_APP_ID"
  secret_name app HOMELAB_DEPLOY_KEY
  secret_name app MY_DEPLOY_TOKEN_2
  expect_findings "Secret DEPLOY_APP_ID fehlt" "alter Secret-Name HOMELAB_DEPLOY_KEY"
}

@test "Secrets einer Gruppe ohne eigenen Workflow werden auch geprüft" {
  bug "CW-4: fehlende Secrets der Gruppe windows-app meldet der Wächter nie"
  good_repo fenster windows-app
  rm "$HUB/repos/alice/fenster/actions/secrets/LATINUM_SIGN_PASSWORD"
  expect_findings "Secret LATINUM_SIGN_PASSWORD fehlt"
}

@test "Secrets nicht lesbar: kein Fehlalarm" {
  bug "CW-3: dürfen die Secret-Namen nicht gelesen werden, meldet der Wächter alle als fehlend"
  good_repo app container
  fails 403 "GET repos/alice/app/actions/secrets*"
  run drift
  lacks "$output" "Secret DEPLOY_APP_ID fehlt"
}

@test "eigene Runner sind nur in öffentlichen Repos ein Befund" {
  good_repo offen container public
  good_repo privat container private
  mkdir -p "$HUB/repos/alice/offen/actions/variables"
  echo '{}' > "$HUB/repos/alice/offen/actions/variables/RUNNER_PROFIL.json"
  for repo in offen privat; do
    printf 'jobs:\n  a:\n    runs-on: [self-hosted, homelab]\n' > "$HUB/repos/alice/$repo/contents/.github/workflows/extra.yml"
  done
  expect_findings "öffentlich, aber RUNNER_PROFIL gesetzt" "öffentlich, aber Workflow verweist auf eigene Runner"
}

@test "zwei typ-Topics: gegen beide Gruppen geprüft, ein fehlender Branch nur einmal gemeldet" {
  good_repo app container
  jq '.names = ["typ-container", "typ-android", "thema-webapp"]' <<< '{}' > "$HUB/repos/alice/app/topics.json"
  rm "$HUB/repos/alice/app/git/ref/heads/dev.json"
  run drift
  equal "$(grep -c 'Branch dev fehlt' <<< "$output")" 1
  contains "$output" "### app (container,android, private)"
  contains "$output" "- kein Workflow ruft ci-workflows/android.yml auf"
  lacks "$output" "ci-workflows/container.yml auf"
}

@test "nicht geprüft: archivierte, Templates, fremde Repos und die CI selbst" {
  local name
  touch "$HUB/app-token"
  for name in ci-workflows ci-drift waybound; do github_repo "$name"; done
  github_repo alt private "" '{"archived": true}'
  github_repo template-container public "typ-container" '{"is_template": true}'
  github_repo fremd private "" '{"owner": {"login": "bob"}}'
  run drift
  equal "$(tail -n 1 <<< "$output")" "drift 0"
}

@test "private Repos werden mit App-Token und mit PAT geprüft, auch jenseits der ersten Seite" {
  github_repo a-offen public
  github_repo b-privat private
  export PAGE_SIZE=1
  run drift
  contains "$output" "### b-privat"
  touch "$HUB/app-token"
  run drift
  contains "$output" "### a-offen"
  contains "$output" "### b-privat"
}

@test "Repo-Liste nicht lesbar: der Lauf scheitert, statt „Keine Abweichungen“ zu melden" {
  bug "CW-1: kann die Repo-Liste nicht gelesen werden, meldet der Wächter 'Keine Abweichungen' und das Issue wird geschlossen"
  github_repo app
  GH_TOKEN="" run drift
  [ "$status" -ne 0 ]
  lacks "$output" "Keine Abweichungen"
  fails netz "GET users/*"
  run drift
  [ "$status" -ne 0 ]
  lacks "$output" "Keine Abweichungen"
}

# drift.yml: aus dem Bericht wird ein Issue

report() { printf '## Drift-Bericht 2026-01-05\n\n%s\n\ndrift %s\n' "$2" "$1" > report.md; } # <zahl> <text>
issue() { jq -r "$1" "$HUB/repos/alice/app/issue.json"; }

@test "Bericht und Issue hintereinander wie im Lauf" {
  ln -s "$ROOT" ci-workflows
  good_repo app container
  rm "$HUB/repos/alice/app/git/ref/heads/dev.json"
  OWNER=alice step drift drift Bericht
  step drift drift Issue
  contains "$(issue .body)" $'### app (container, private)\n- Branch dev fehlt'
  contains "$(cat "$GITHUB_STEP_SUMMARY")" "- Branch dev fehlt"
  github_ref app heads/dev 1111
  OWNER=alice step drift drift Bericht
  step drift drift Issue
  equal "$(issue .state)" CLOSED
}

@test "Issue: erster Befund legt es an, der nächste Lauf aktualisiert es" {
  report 1 "- Branch dev fehlt"
  step drift drift Issue
  equal "$(issue '"\(.title) \(.state)"')" "Drift-Bericht OPEN"
  contains "$(issue .body)" "- Branch dev fehlt"
  lacks "$(issue .body)" "drift 1"
  report 2 "- anderer Befund"
  step drift drift Issue
  contains "$(issue .body)" "- anderer Befund"
  equal "$(grep -c '^issue create' "$HUB/calls")" 1
}

@test "Issue: ohne Befunde geschlossen, beim nächsten Befund wieder offen" {
  report 1 "- Branch dev fehlt"
  step drift drift Issue
  report 0 "Keine Abweichungen."
  step drift drift Issue
  equal "$(issue .state)" CLOSED
  report 1 "- Branch dev fehlt"
  step drift drift Issue
  equal "$(issue .state)" OPEN
}

@test "Issue: ohne Befunde und ohne Issue passiert nichts" {
  report 0 "Keine Abweichungen."
  run step drift drift Issue
  [ "$status" -eq 0 ]
  equal "$(writes)" ""
}

@test "Issue: lässt sich der Bericht nicht speichern, ist der Lauf rot" {
  report 1 "- Branch dev fehlt"
  fails 403 "issue create*"
  run step drift drift Issue
  [ "$status" -ne 0 ]
}
