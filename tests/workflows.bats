#!/usr/bin/env bats
# Die übrigen Gruppen: Versionsprüfung, Release-Entscheidung, Dateien aus Secrets, Prüfskript des Vaults.
load helpers

origin_repo() { # Commit mit allen Dateien im Ordner, gepusht nach origin/main
  git init -q --bare "$BATS_TEST_TMPDIR/origin.git"
  git init -q .
  git remote add origin "$BATS_TEST_TMPDIR/origin.git"
  git add . && git commit -q --allow-empty -m "Stand" && git push -q origin main
}

# android.yml

android_release() {
  : > "$GITHUB_OUTPUT"
  ON_MAIN=true step android checks "Release?"
}

@test "Android, Release?: neue Version ja, 0.0.0 und vorhandener Tag nein" {
  origin_repo
  git tag v1.2.2
  printf '\xEF\xBB\xBFv1.2.3-rc.1\r\n' > VERSION
  android_release
  equal "$(step_output release) $(step_output tag)" "true v1.2.3-rc.1"
  for version in 0.0.0 1.2.2; do
    echo "$version" > VERSION
    android_release
    equal "$(step_output release)|$(step_output tag)" "false|"
  done
}

@test "Android, Release?: fehlende oder unbrauchbare VERSION bricht ab" {
  origin_repo
  run android_release
  [ "$status" -ne 0 ]
  for version in "" 1.2 1.2.3.4 neu; do
    echo "$version" > VERSION
    run android_release
    [ "$status" -ne 0 ] || { echo "'$version' geht durch"; return 1; }
    equal "$(step_output release)" ""
  done
}

@test "Android und Tauri: Versionscode ist Laufnummer plus Versatz, in jedem Job gleich" {
  local where
  for where in "android checks" "android release-build" "tauri checks" "tauri build"; do
    : > "$GITHUB_ENV"
    # shellcheck disable=SC2086 # Workflow und Job getrennt
    GITHUB_RUN_NUMBER=41 OFFSET=1200 CODE_ENV=APP_VERSION_CODE step $where Versionscode
    equal "$(cat "$GITHUB_ENV")" $'CI_VERSION_CODE=1241\nAPP_VERSION_CODE=1241'
  done
}

@test "Android, Dateien aus Secrets: landen am Ziel, fehlende werden nur gemeldet" {
  local job
  for job in checks release-build; do
    FILES="$(jq -n --arg v "$(printf 'inhalt=ä\n' | base64)" '{GOOGLE_JSON: $v}')" \
      MAP=$'GOOGLE_JSON=app/src/google-services.json\nFEHLT=app/fehlt.json' run step android "$job" "Dateien aus Secrets"
    [ "$status" -eq 0 ]
    equal "$(cat app/src/google-services.json)" "inhalt=ä"
    contains "$output" "::warning::Secret FEHLT fehlt"
    lacks "$output" "inhalt"
    [ ! -e app/fehlt.json ]
    rm -r app
  done
  FILES="" MAP="GOOGLE_JSON=app/google-services.json" run step android checks "Dateien aus Secrets"
  [ "$status" -eq 0 ]
}

@test "Android, Keystore: ohne Secret kein Build, sonst nur für die Dauer des Laufs auf der Platte" {
  KEYSTORE_B64="" run step android release-build Keystore
  [ "$status" -ne 0 ]
  KEYSTORE_B64="$(printf schluessel | base64)" step android release-build Keystore
  equal "$(cat "$RUNNER_TEMP/release.keystore")" schluessel
  equal "$(cat "$GITHUB_ENV")" "ANDROID_KEYSTORE_FILE=$RUNNER_TEMP/release.keystore"
  step android release-build "Keystore und Maven-Spiegel entfernen"
  [ ! -e "$RUNNER_TEMP/release.keystore" ]
  # auch nach einem fehlgeschlagenen Build
  equal "$(yq '.jobs.release-build.steps[] | select(.name == "Keystore und Maven-Spiegel entfernen") | .if' "$ROOT/.github/workflows/android.yml")" "always()"
}

# ha-addon.yml

addon_repo() { # <version auf main> <version auf dev>
  mkdir -p addon
  printf 'name: App\nversion: "%s"\nimage: ghcr.io/alice/app # Standard\n\nschema:\n  version: str\n' "$2" > addon/config.yaml
  origin_repo
  git push -q origin main:dev
  sed -i "s/^version: .*/version: \"$1\"/" addon/config.yaml
  git commit -q --allow-empty -am "main" && git push -q origin main
}
addon_version_pr() { VERSION=1.2.3 IMAGE=ghcr.io/alice/app CONFIG=addon/config.yaml step ha-addon release "version in config.yaml per PR auf main und dev"; }

addon_changelog() { # <Überschrift>...
  mkdir -p addon
  { echo "# Changelog"; printf '\n## %s\n\n- Änderung\n' "$@"; } > addon/CHANGELOG.md
}
addon_release() { # [ON_MAIN]
  : > "$GITHUB_OUTPUT"
  ON_MAIN="${1:-true}" CHANGELOG=addon/CHANGELOG.md step ha-addon checks "Release?"
}

@test "HA-Add-on, Release?: Tag-Lauf ja, normaler Push nein, auch ohne CHANGELOG" {
  origin_repo
  GITHUB_REF=refs/tags/v1.2.3 GITHUB_REF_NAME=v1.2.3 addon_release false
  equal "$(step_output release) $(step_output tag)" "true v1.2.3"
  addon_release false
  equal "$(step_output release)|$(step_output tag)" "false|"
}

@test "HA-Add-on, Release?: oberste Version im CHANGELOG ohne Tag, config.yaml zählt nicht" {
  addon_repo 1.2.2 1.2.2
  git tag v1.2.2
  addon_changelog "[Unreleased]" "[1.2.3] - 2026-02-01" "[1.2.2]"
  addon_release
  equal "$(step_output release) $(step_output tag)" "true v1.2.3"
  addon_changelog "[Unreleased]" "[1.2.2]" "[1.2.1]"
  addon_release
  equal "$(step_output release)|$(step_output tag)" "false|"
}

@test "HA-Add-on, Release?: fehlende oder unbrauchbare Version bricht ab" {
  origin_repo
  run addon_release
  [ "$status" -ne 0 ]
  for heading in "[Unreleased]" "[1.2]" "[1.2.3 beta]" "1.2.3"; do
    addon_changelog "$heading"
    run addon_release
    [ "$status" -ne 0 ] || { echo "'$heading' geht durch"; return 1; }
    equal "$(step_output release)" ""
  done
}

@test "HA-Add-on: Version aus dem Release, sonst aus config.yaml; Image klein geschrieben" {
  addon_repo 1.2.2 1.2.2
  export GITHUB_REPOSITORY=Alice/App CONFIG=addon/config.yaml IMAGE_IN=""
  TAG=v1.2.3 step ha-addon checks "Version und Image"
  equal "$(step_output version) $(step_output image)" "1.2.3 ghcr.io/alice/app"
  TAG="" step ha-addon checks "Version und Image"
  equal "$(step_output version)" 1.2.2
}

@test "HA-Add-on: repository.json oder image eines anderen Repos fällt auf" {
  local name="repository.json und config.yaml zeigen auf dieses Repo"
  addon_repo 1.2.2 1.2.2
  export CONFIG=addon/config.yaml IMAGE=ghcr.io/alice/app
  step ha-addon checks "$name"
  echo '{"url": "https://github.com/alice/app"}' > repository.json
  step ha-addon checks "$name"
  echo '{"url": "https://github.com/alice/template-ha-addon"}' > repository.json
  run step ha-addon checks "$name"
  [ "$status" -ne 0 ]
  rm repository.json
  IMAGE=ghcr.io/alice/anderes run step ha-addon checks "$name"
  [ "$status" -ne 0 ]
}

@test "HA-Add-on: je ein PR für main und dev, der nur die Version ändert" {
  addon_repo 1.2.2 1.2.1
  addon_version_pr
  equal "$(jq -r '"\(.head) -> \(.base)"' "$HUB/pull.json")" $'release/v1.2.3-main -> main\nrelease/v1.2.3-dev -> dev'
  equal "$(git diff -U0 origin/main origin/release/v1.2.3-main | grep -E '^[-+][^-+]')" $'-version: "1.2.2"\n+version: "1.2.3"'
  equal "$(git diff -U0 origin/dev origin/release/v1.2.3-dev | grep -E '^[-+][^-+]')" $'-version: "1.2.1"\n+version: "1.2.3"'
}

@test "HA-Add-on: kein PR, wo die Version schon stimmt oder der Branch fehlt" {
  addon_repo 1.2.3 1.2.2
  addon_version_pr
  equal "$(jq -r .base "$HUB/pull.json")" dev
  git push -q origin --delete dev && rm "$HUB/pull.json"
  addon_version_pr
  [ ! -e "$HUB/pull.json" ]
}

@test "HA-Add-on: offener PR ist in Ordnung, eine Ablehnung macht den Lauf rot" {
  addon_repo 1.2.2 1.2.3
  echo 422 > "$HUB/pull-status"
  addon_version_pr
  echo 403 > "$HUB/pull-status"
  run addon_version_pr
  [ "$status" -ne 0 ]
}

@test "HA-Add-on: Release mit dem Abschnitt der Version und dem Image" {
  mkdir addon
  printf '# Changelog\n\n## [1.2.30]\n\n- später\n\n## [1.2.3] - 2026-02-01\n\n- Fehler behoben\n\n## [1.2.2]\n\n- alt\n' > addon/CHANGELOG.md
  origin_repo
  export TAG=v1.2.3 VERSION=1.2.3 IMAGE=ghcr.io/alice/app CHANGELOG=addon/CHANGELOG.md
  GITHUB_SHA="$(git rev-parse HEAD)"
  # Push auf main: Der Tag entsteht auf dem gebauten Commit, auch wenn der Schritt davor auf einem anderen Branch endete
  git checkout -q -b release/v1.2.3-dev && git rm -q addon/CHANGELOG.md && git commit -q -m "Version für dev"
  step ha-addon release "GitHub-Release"
  equal "$(jq -r .body "$HUB/repos/alice/app/releases/v1.2.3.json" | grep .)" $'- Fehler behoben\nImage: `ghcr.io/alice/app:1.2.3`'
  equal "$(jq -r .targetCommitish "$HUB/repos/alice/app/releases/v1.2.3.json")" "$GITHUB_SHA"
  rm "$HUB/repos/alice/app/releases/v1.2.3.json" notes.md
  GITHUB_REF=refs/tags/v1.2.3 GITHUB_REF_NAME=v1.2.3 step ha-addon release "GitHub-Release"
  contains "$(writes | tail -n 1)" "--verify-tag"
}

# obsidian-plugin.yml

plugin() { # <manifest> <package> <versions.json>
  echo "{\"id\": \"axlc-probe\", \"version\": \"$1\"}" > manifest.json
  echo "{\"version\": \"$2\"}" > package.json
  echo "$3" > versions.json
}
plugin_versions() { ID_PATTERN='^axlc-[a-z0-9-]+$' step obsidian-plugin checks Versionen; }

@test "Obsidian: Versionen in manifest, package, versions.json und Tag müssen übereinstimmen" {
  plugin 1.2.3 1.2.3 '{"1.2.3": "1.5.0"}'
  plugin_versions
  equal "$(step_output version)" 1.2.3
  for tag in 1.2.3 v1.2.3; do GITHUB_REF="refs/tags/$tag" GITHUB_REF_NAME="$tag" plugin_versions; done
  GITHUB_REF=refs/tags/v1.2.4 GITHUB_REF_NAME=v1.2.4 run plugin_versions
  [ "$status" -ne 0 ]
  plugin 1.2.3 1.2.2 '{"1.2.3": "1.5.0"}'
  run plugin_versions
  [ "$status" -ne 0 ]
  plugin 1.2.3 1.2.3 '{"1.2.2": "1.5.0"}'
  run plugin_versions
  [ "$status" -ne 0 ]
}

@test "Obsidian: fremde Plugin-ID fällt auf" {
  plugin 1.2.3 1.2.3 '{"1.2.3": "1.5.0"}'
  sed -i 's/axlc-probe/template-plugin/' manifest.json
  run plugin_versions
  [ "$status" -ne 0 ]
  contains "$output" "passt nicht zu"
}

@test "Obsidian: Release-Dateien aus dist oder der Wurzel, styles.css nur wenn vorhanden" {
  echo '{}' > manifest.json
  echo wurzel > main.js
  step obsidian-plugin checks Release-Dateien
  equal "$(ls release | paste -sd ' ') $(cat release/main.js)" "main.js manifest.json wurzel"
  mkdir dist && echo dist > dist/main.js && echo css > dist/styles.css
  step obsidian-plugin checks Release-Dateien
  equal "$(ls release | paste -sd ' ') $(cat release/main.js)" "main.js manifest.json styles.css dist"
  rm -r dist main.js
  run step obsidian-plugin checks Release-Dateien
  [ "$status" -ne 0 ]
}

@test "Obsidian: Push auf main veröffentlicht nur eine Version ohne Tag, egal ob mit oder ohne v" {
  origin_repo
  mkdir release && touch release/main.js
  git tag 1.2.2 && git tag v1.2.1 && git push -q origin 1.2.2 v1.2.1
  for version in 1.2.2 1.2.1; do VERSION="$version" step obsidian-plugin publish "Release bei neuer Version auf main"; done
  equal "$(writes)" ""
  VERSION=1.2.3 step obsidian-plugin publish "Release bei neuer Version auf main"
  equal "$(ls "$HUB/repos/alice/app/releases")" 1.2.3.json
}

@test "Obsidian: Pre-Release dev wird ersetzt, ein Tag-Lauf ergänzt sein Release" {
  mkdir release && echo eins > release/main.js
  VERSION=1.2.3 step obsidian-plugin publish "Pre-Release dev"
  echo zwei > release/main.js
  VERSION=1.2.3 step obsidian-plugin publish "Pre-Release dev"
  equal "$(jq -r '"\(.isPrerelease) \(.assets[0].content)"' "$HUB/repos/alice/app/releases/dev.json")" "true zwei"
  for content in eins zwei; do
    echo "$content" > release/main.js
    GITHUB_REF_NAME=1.2.3 step obsidian-plugin publish Release
  done
  equal "$(jq -r '"\(.isPrerelease) \(.assets[0].content)"' "$HUB/repos/alice/app/releases/1.2.3.json")" "false zwei"
}

# tauri.yml

@test "Tauri: package.json, tauri.conf.json, Cargo.toml und Tag müssen übereinstimmen" {
  local name="Versionen stimmen überein (package.json, tauri.conf.json, Cargo.toml)"
  mkdir src-tauri
  echo '{"version": "1.2.3"}' > package.json
  printf '[package]\nname = "app"\nversion = "1.2.3"\n\n[dependencies]\ntauri = { version = "2.0.0" }\n' > src-tauri/Cargo.toml
  for conf in '{"version": "1.2.3"}' '{"version": "../package.json"}' '{}'; do
    echo "$conf" > src-tauri/tauri.conf.json
    step tauri checks "$name"
  done
  GITHUB_REF=refs/tags/v1.2.3 GITHUB_REF_NAME=v1.2.3 step tauri checks "$name"
  GITHUB_REF=refs/tags/v1.2.4 GITHUB_REF_NAME=v1.2.4 run step tauri checks "$name"
  [ "$status" -ne 0 ]
  echo '{"version": "1.2.2"}' > src-tauri/tauri.conf.json
  run step tauri checks "$name"
  [ "$status" -ne 0 ]
  echo '{}' > src-tauri/tauri.conf.json
  sed -i 's/^version = .*/version = "1.2.2"/' src-tauri/Cargo.toml
  run step tauri checks "$name"
  [ "$status" -ne 0 ]
}

# wow-addon.yml

@test "WoW: Interface und Version sind Pflicht, die Version muss zum Tag passen" {
  mkdir -p Addon Daten Libs/Fremd
  printf '## Interface: 110200\r\n## Version: 1.2.3\r\n' > Addon/Addon.toc
  printf '## Interface: 110200\n## Version: 2026.2\n' > Daten/Daten.toc
  echo '## Title: Fremd' > Libs/Fremd/Fremd.toc
  EXEMPT="" step wow-addon checks TOC-Check
  export GITHUB_REF=refs/tags/addon-v1.2.3 GITHUB_REF_NAME=addon-v1.2.3
  EXEMPT="Daten/Daten.toc" step wow-addon checks TOC-Check
  EXEMPT="" run step wow-addon checks TOC-Check
  [ "$status" -ne 0 ]
  contains "$output" "Version 2026.2 passt nicht zum Tag"
  echo '## Version: 1.2.3' > Addon/Addon.toc
  EXEMPT="Daten/Daten.toc" run step wow-addon checks TOC-Check
  contains "$output" "## Interface fehlt"
  [ "$status" -ne 0 ]
  rm -r Addon Daten Libs
  EXEMPT="" run step wow-addon checks TOC-Check
  [ "$status" -ne 0 ]
}

@test "WoW: Generator, der Dateien ändert, fällt auf" {
  echo alt > daten.lua
  origin_repo
  GEN='echo alt > daten.lua' step wow-addon checks "Generator erzeugt keine Änderung"
  GEN='echo neu > daten.lua' run step wow-addon checks "Generator erzeugt keine Änderung"
  [ "$status" -ne 0 ]
}

@test "WoW: Generator, der eine neue Datei schreibt, fällt auf" {
  bug "CW-11: schreibt der Generator eine neue Datei, bleibt die Prüfung grün"
  echo alt > daten.lua
  origin_repo
  GEN='echo neu > daten2.lua' run step wow-addon checks "Generator erzeugt keine Änderung"
  [ "$status" -ne 0 ]
}

# doku.yml

# Vault mit zwei Notizen und einem PR, der die erste ändert; das Prüfskript gibt $REPORT aus.
vault_pr() { # <geänderte Notiz> <andere Notiz>
  mkdir -p obsidian-homelab-views/scripts "vault/$(dirname "$1")" "vault/$(dirname "$2")"
  echo 'console.log(process.env.REPORT); process.exit(1)' > obsidian-homelab-views/scripts/validate-vault.mjs
  cd vault || return
  echo eins > "$1"
  echo zwei > "$2"
  origin_repo
  BASE="$(git rev-parse HEAD)"
  echo geändert > "$1"
  git commit -qam "PR"
  export BASE GITHUB_EVENT_NAME=pull_request
}
validate() { REPORT="$1" step doku validate Prüfskript; }

@test "Doku: Befund in geänderter Notiz ist rot, nur in anderen Notizen nicht" {
  vault_pr "docs/Neue Notiz.md" docs/Alt.md
  validate "issues 0"
  run validate $'ISSUE docs/Neue Notiz.md: Verweis fehlt\nissues 1'
  [ "$status" -eq 1 ]
  contains "$output" "ISSUE docs/Neue Notiz.md"
  run validate $'ISSUE docs/Alt.md: Verweis fehlt\nissues 1'
  [ "$status" -eq 0 ]
  contains "$output" "::warning::"
  # Lauf von Hand: alles zählt
  GITHUB_EVENT_NAME=workflow_dispatch BASE="" run validate $'ISSUE docs/Alt.md: Verweis fehlt\nissues 1'
  [ "$status" -eq 1 ]
}

@test "Doku: Befund in geänderter Notiz mit Umlaut ist rot" {
  bug "CW-2: Befunde in geänderten Notizen mit Umlaut im Namen gelten als nicht geändert, der PR wird grün"
  vault_pr "docs/Geräte.md" docs/Alt.md
  run validate $'ISSUE docs/Geräte.md: Verweis fehlt\nissues 1'
  [ "$status" -eq 1 ]
}

@test "Doku: abgestürztes Prüfskript ist immer rot" {
  vault_pr docs/Neu.md docs/Alt.md
  for report in "" "Error: Cannot find module" "issues"; do
    run validate "$report"
    [ "$status" -eq 1 ]
    contains "$output" "ohne Ergebnis abgebrochen"
  done
}
