#!/usr/bin/env bats
# bootstrap.sh richtet Repos ein: Topics, dev, Branch-Schutz, Runner-Profil und Secrets aus dem Vault.
load helpers

bootstrap() { bash "$ROOT/bootstrap/bootstrap.sh" "$@"; }

# Neues privates Repo mit main; im Vault liegen die Werte der Deploy-App.
new_repo() {
  github_repo "$1" "${2:-private}" "${3:-}"
  github_ref "$1" heads/main 1111
}
secret_in_vault() { # <pfad> <schlüssel> <wert>
  mkdir -p "$VAULT_DIR/apps/$1"
  printf '%s\n' "$3" > "$VAULT_DIR/apps/$1/$2"
}
deploy_app_in_vault() {
  secret_in_vault extern/github/deploy-app APP_ID 4711
  secret_in_vault extern/github/deploy-app PRIVATE_KEY $'-----BEGIN KEY-----\nzeile $1 "zwei"\n-----END KEY-----'
}
topics() { jq -r '.names | sort | join(",")' "$HUB/repos/alice/$1/topics.json"; }
secret() { cat "$HUB/repos/alice/$1/actions/secrets/$2"; }
runner_profile() { jq -r .value "$HUB/repos/alice/$1/actions/variables/RUNNER_PROFIL.json"; }

@test "falsche Aufrufe enden vor dem ersten Zugriff auf GitHub" {
  local -a wrong=(
    ""
    "app --group container"
    "alice/app"
    "alice/app --group gibtsnicht"
    "alice/app --group container --thema thema-gibtsnicht"
    "alice/app --group container --unbekannt"
  )
  for args in "${wrong[@]}"; do
    # shellcheck disable=SC2086 # Argumente mit Absicht getrennt
    run bootstrap $args
    [ "$status" -eq 2 ] || { echo "Aufruf '$args' endet mit $status"; return 1; }
  done
  equal "$(cat "$HUB/calls")" ""
}

@test "nicht lesbares Repo: Abbruch, ohne etwas zu ändern" {
  run bootstrap alice/app --group container --thema thema-webapp
  [ "$status" -ne 0 ]
  equal "$(writes)" ""

  new_repo app
  GH_TOKEN="" run bootstrap alice/app --group container --thema thema-webapp
  [ "$status" -ne 0 ]
  equal "$(topics app)" ""
}

@test "neues Repo wird vollständig eingerichtet" {
  new_repo app
  deploy_app_in_vault
  run bootstrap alice/app --group container --thema thema-webapp
  [ "$status" -eq 0 ]
  equal "$(topics app)" "thema-webapp,typ-container"
  equal "$(jq -r .object.sha "$HUB/repos/alice/app/git/ref/heads/dev.json")" 1111
  equal "$(runner_profile app)" switch
  contains "$(writes)" "PATCH repos/alice/app allow_squash_merge=true delete_branch_on_merge=true"
  for branch in main dev; do
    rules="$(sed -n "s|^PUT repos/alice/app/branches/$branch/protection ||p" "$HUB/calls")"
    equal "$(jq -c '[.allow_force_pushes, .allow_deletions, (.required_pull_request_reviews != null)]' <<< "$rules")" '[false,false,true]'
  done
}

@test "zweiter Lauf legt nichts doppelt an und lässt dev, wo er ist" {
  new_repo app
  github_ref app heads/dev 2222
  deploy_app_in_vault
  bootstrap alice/app --group container --thema thema-webapp
  run bootstrap alice/app --group container --thema thema-webapp
  [ "$status" -eq 0 ]
  equal "$(jq -r .object.sha "$HUB/repos/alice/app/git/ref/heads/dev.json")" 2222
  equal "$(topics app)" "thema-webapp,typ-container"
}

@test "Topics: typ- und thema- werden ersetzt, alle anderen bleiben" {
  new_repo app private "typ-doku,thema-veil,python,discord-bot"
  run bootstrap alice/app --group container --thema thema-webapp --skip-secrets
  [ "$status" -eq 0 ]
  equal "$(topics app)" "discord-bot,python,thema-webapp,typ-container"
}

@test "Topics: ohne --thema bleibt das alte Thema; gibt es keins, warnt das Skript" {
  new_repo app private "typ-doku,thema-veil"
  bootstrap alice/app --group container --skip-secrets
  equal "$(topics app)" "thema-veil,typ-container"

  new_repo neu
  run bootstrap alice/neu --group container --skip-secrets
  [ "$status" -eq 0 ]
  contains "$output" "kein thema- gesetzt"
  equal "$(topics neu)" "typ-container"
}

@test "Topics: scheitert das Lesen, bleiben die vorhandenen Topics erhalten" {
  new_repo app private "typ-doku,python,discord-bot"
  fails_once netz "GET repos/alice/app/topics*"
  run bootstrap alice/app --group container --thema thema-webapp --skip-secrets
  contains "$(topics app)" "discord-bot,python"
}

@test "Gruppen ohne dev bekommen keinen: gitops schützt nur main, fork gar nichts" {
  new_repo infra
  new_repo spiegel
  bootstrap alice/infra --group gitops --thema thema-homelab
  bootstrap alice/spiegel --group fork --thema thema-spiegel
  equal "$(find "$HUB/repos" -path '*heads*' -name dev.json)" ""
  equal "$(grep -c /protection "$HUB/calls")" 1
  contains "$(writes)" "PUT repos/alice/infra/branches/main/protection"
}

@test "Branch-Schutz abgelehnt (Tarif): Warnung, der Rest läuft weiter" {
  new_repo app
  deploy_app_in_vault
  fails 403 "PUT repos/alice/app/branches/*/protection*"
  run bootstrap alice/app --group container --thema thema-webapp
  [ "$status" -eq 0 ]
  contains "$output" "Branch-Schutz für main nicht gesetzt"
  lacks "$output" "main geschützt"
  equal "$(secret app DEPLOY_APP_ID)" 4711
}

@test "öffentliche Repos kommen nie auf eigene Runner" {
  new_repo app public
  run bootstrap alice/app --group container --thema thema-webapp --profil homelab --skip-secrets
  [ "$status" -eq 2 ]
  lacks "$(writes)" RUNNER_PROFIL

  # Ein früher privates Repo verliert die Variable.
  mkdir -p "$HUB/repos/alice/app/actions/variables"
  echo '{"name": "RUNNER_PROFIL", "value": "homelab"}' > "$HUB/repos/alice/app/actions/variables/RUNNER_PROFIL.json"
  bootstrap alice/app --group container --thema thema-webapp --skip-secrets
  [ ! -e "$HUB/repos/alice/app/actions/variables/RUNNER_PROFIL.json" ]
}

@test "private Repos: Profil homelab wird übernommen, ein Tippfehler nicht" {
  new_repo app
  bootstrap alice/app --group container --thema thema-webapp --profil homelab --skip-secrets
  equal "$(runner_profile app)" homelab

  run bootstrap alice/app --group container --thema thema-webapp --profil homlab --skip-secrets
  [ "$status" -eq 2 ]
  equal "$(runner_profile app)" homelab
}

@test "Secrets kommen vollständig an, ihre Werte stehen aber in keiner Ausgabe und keinem Aufruf" {
  new_repo app
  deploy_app_in_vault
  run bootstrap alice/app --group container --thema thema-webapp
  [ "$status" -eq 0 ]
  equal "$(secret app DEPLOY_APP_ID)" 4711
  equal "$(secret app DEPLOY_APP_PRIVATE_KEY)" "$(cat "$VAULT_DIR/apps/extern/github/deploy-app/PRIVATE_KEY")"
  lacks "$output$(cat "$HUB/calls")" 4711
  lacks "$output$(cat "$HUB/calls")" "BEGIN KEY"
}

@test "Pfade mit {app}: Name des Repos oder --app" {
  new_repo karten
  secret_in_vault server/karten/android ANDROID_KEY_ALIAS falsch
  secret_in_vault server/deck/android ANDROID_KEY_ALIAS richtig
  bootstrap alice/karten --group android --thema thema-android
  equal "$(secret karten ANDROID_KEY_ALIAS)" falsch
  bootstrap alice/karten --group android --thema thema-android --app deck
  equal "$(secret karten ANDROID_KEY_ALIAS)" richtig
}

@test "fehlt ein Wert im Vault, wird nur dieser übersprungen und genannt" {
  new_repo app
  secret_in_vault extern/github/deploy-app APP_ID 4711
  run bootstrap alice/app --group container --thema thema-webapp
  [ "$status" -eq 0 ]
  contains "$output" "WARNUNG: DEPLOY_APP_PRIVATE_KEY: nichts unter apps/extern/github/deploy-app#PRIVATE_KEY"
  equal "$(ls "$HUB/repos/alice/app/actions/secrets")" DEPLOY_APP_ID
}

@test "ein leerer Wert im Vault überschreibt kein Secret" {
  new_repo app
  deploy_app_in_vault
  bootstrap alice/app --group container --thema thema-webapp
  : > "$VAULT_DIR/apps/extern/github/deploy-app/APP_ID"
  run bootstrap alice/app --group container --thema thema-webapp
  contains "$output" "WARNUNG: DEPLOY_APP_ID: nichts unter"
  equal "$(secret app DEPLOY_APP_ID)" 4711
}

@test "bricht Vault mittendrin ab, bleibt ein vorhandenes Secret heil" {
  new_repo app
  deploy_app_in_vault
  bootstrap alice/app --group container --thema thema-webapp
  # Der erste Zugriff geht noch, danach ist die Anmeldung abgelaufen.
  mv "$BATS_TEST_TMPDIR/bin/vault" "$BATS_TEST_TMPDIR/bin/vault-ok"
  # shellcheck disable=SC2016 # gehört in das Skript
  printf '#!/bin/sh\n[ ! -e "$HUB/expired" ] || exit 2\ntouch "$HUB/expired"\nexec vault-ok "$@"\n' > "$BATS_TEST_TMPDIR/bin/vault"
  chmod +x "$BATS_TEST_TMPDIR/bin/vault"
  run bootstrap alice/app --group container --thema thema-webapp
  equal "$(secret app DEPLOY_APP_ID)" 4711
}

@test "Variablen aus dem Vault: vorhandene werden gesetzt, fehlende nur gemeldet" {
  new_repo app
  run bootstrap alice/app --group tauri --thema thema-tauri
  [ "$status" -eq 0 ]
  contains "$output" "WARNUNG: TAURI_UPDATER_PUBKEY: nichts unter apps/windows/app/tauri"
  [ ! -e "$HUB/repos/alice/app/actions/variables/TAURI_UPDATER_PUBKEY.json" ]

  secret_in_vault windows/app/tauri TAURI_UPDATER_PUBKEY oeffentlich
  bootstrap alice/app --group tauri --thema thema-tauri
  equal "$(jq -r .value "$HUB/repos/alice/app/actions/variables/TAURI_UPDATER_PUBKEY.json")" oeffentlich
}

@test "ohne vault oder mit --skip-secrets wird alles andere eingerichtet" {
  new_repo app
  deploy_app_in_vault
  run bootstrap alice/app --group container --thema thema-webapp --skip-secrets
  [ "$status" -eq 0 ]
  lacks "$(cat "$HUB/calls")" "vault "
  rm "$BATS_TEST_TMPDIR/bin/vault"
  run bootstrap alice/app --group container --thema thema-webapp
  [ "$status" -eq 0 ]
  contains "$output" "vault fehlt"
  lacks "$(writes)" "secret set"
}

@test "--dry-run ändert nichts, in keiner Gruppe" {
  local group
  mkdir -p "$HUB/repos/alice/offen/actions/variables"
  echo '{}' > "$HUB/repos/alice/offen/actions/variables/RUNNER_PROFIL.json"
  new_repo offen public
  new_repo app private "typ-doku,python"
  deploy_app_in_vault
  secret_in_vault windows/app/tauri TAURI_UPDATER_PUBKEY oeffentlich
  bootstrap alice/offen --group container --thema thema-webapp --dry-run
  for group in $(yq '.groups | keys | .[]' "$ROOT/bootstrap/profiles.yaml"); do
    bootstrap alice/app --group "$group" --dry-run
  done
  equal "$(writes)" ""
}

@test "profiles.yaml: jede Gruppe ist vollständig und passt zu ihrem Workflow" {
  local group workflow name
  for group in $(yq '.groups | keys | .[]' "$ROOT/bootstrap/profiles.yaml"); do
    equal "$(G="$group" yq '.groups[strenv(G)].typ' "$ROOT/bootstrap/profiles.yaml")" "typ-$group"
    workflow="$(G="$group" yq '.groups[strenv(G)].workflow' "$ROOT/bootstrap/profiles.yaml")"
    [ -n "$workflow" ] || continue
    # Ein Secret, das der Workflow nicht kennt (Tippfehler), würde nie benutzt.
    for name in $(G="$group" yq '.groups[strenv(G)].secrets | keys | .[]' "$ROOT/bootstrap/profiles.yaml"); do
      NAME="$name" yq -e '.on.workflow_call.secrets | has(strenv(NAME))' "$ROOT/.github/workflows/$workflow" > /dev/null || { echo "$workflow kennt $name nicht"; return 1; }
    done
  done
  # Jeder Ort im Vault hat die Form pfad#schlüssel.
  equal "$(yq '.groups[].secrets[]' "$ROOT/bootstrap/profiles.yaml" | grep -vE '^[^#]+#[A-Z0-9_]+$')" ""
}
