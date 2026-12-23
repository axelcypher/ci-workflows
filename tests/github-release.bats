#!/usr/bin/env bats
# Baustein github-release: Text aus CHANGELOG.md, Tag und Release. Git läuft echt gegen ein Remote im Temp-Ordner.
load helpers

ACTION="$ROOT/.github/actions/github-release"

changelog() {
  cat << 'MD'
# Changelog

## [Unreleased]

- Noch nicht fertig

## [1.3.0-rc.1] - 2026-03-02

- Probe

## [1.2.30] - 2026-03-01

### Fixed

- Fehler in 1.2.30

## [1.2.3] - 2026-02-01

### Added

- Umlaute äöü, `code` und "Anführung"

### Fixed

- Absturz beim Start

## [1.2.0] - 2026-01-01

## [1.1.0]

- Erste Version

[Unreleased]: https://example.test/compare/v1.2.30...HEAD
[1.1.0]: https://example.test/releases/tag/v1.1.0
MD
}

# Arbeitsordner wie im Lauf auf main: ein Commit, Remote „origin“, zwei Dateien zum Anhängen
new_checkout() {
  git init -q --bare "$BATS_TEST_TMPDIR/origin.git"
  git init -q .
  git remote add origin "$BATS_TEST_TMPDIR/origin.git"
  changelog > CHANGELOG.md
  git add . && git commit -qm "Version 1.2.3" && git push -q origin main
  GITHUB_SHA="$(git rev-parse HEAD)"
  mkdir dist
  echo programm > dist/app.msi
  echo summen > dist/SHA256SUMS.txt
}

# publish <eingabe>=<wert> …: ruft die Action auf wie „with:“ im Workflow, übrige Eingaben mit ihrer Vorgabe
publish() {
  local name expression input value arg variables=("GITHUB_ACTION_PATH=$ACTION")
  while IFS=$'\t' read -r name expression; do
    input="$(sed 's/.*inputs\.\([a-z]*\).*/\1/' <<< "$expression")"
    value="$(INPUT="$input" yq '.inputs[strenv(INPUT)].default // ""' "$ACTION/action.yml")"
    value="${value/'${{ github.sha }}'/$GITHUB_SHA}" value="${value/'${{ github.token }}'/$GH_TOKEN}"
    for arg in "$@"; do [ "${arg%%=*}" != "$input" ] || value="${arg#*=}"; done
    variables+=("$name=$value")
  done < <(yq '.runs.steps[0].env | to_entries[] | [.key, .value] | @tsv' "$ACTION/action.yml")
  env "${variables[@]}" bash --noprofile --norc -eo pipefail -c "$(yq '.runs.steps[0].run' "$ACTION/action.yml")"
}
notes() { bash "$ACTION/release.sh" notes "$@"; }
release() { jq -r "$2" "$HUB/repos/alice/app/releases/$1.json"; } # <tag> <jq-Filter>
assets() { release "$1" '[.assets[].name] | sort | join(",")'; }
draft() { # <tag> <commit> <datei>: Entwurf eines abgebrochenen Laufs
  mkdir -p "$HUB/repos/alice/app/releases"
  jq -n --arg c "$2" --arg f "$3" '{isDraft: true, targetCommitish: $c, assets: [{name: $f, content: "halb"}]}' > "$HUB/repos/alice/app/releases/$1.json"
}

@test "notes: genau der Abschnitt der Version, ohne Überschrift und Leerzeilen am Rand" {
  changelog > CHANGELOG.md
  equal "$(notes 1.2.3)" $'### Added\n\n- Umlaute äöü, `code` und "Anführung"\n\n### Fixed\n\n- Absturz beim Start'
  equal "$(notes 1.2.30)" $'### Fixed\n\n- Fehler in 1.2.30'
  # letzter Abschnitt, ohne Datum: endet vor den Links
  equal "$(notes 1.1.0)" "- Erste Version"
}

@test "notes: Windows-Zeilenenden und anderer Pfad" {
  mkdir docs
  changelog | sed 's/$/\r/' > docs/CHANGELOG.md
  equal "$(notes 1.1.0 docs/CHANGELOG.md | tr -d '\r' | grep .)" "- Erste Version"
}

@test "notes: fehlender oder leerer Abschnitt und fehlende Datei sind Fehler" {
  run notes 1.2.3
  [ "$status" -ne 0 ]
  contains "$output" "CHANGELOG.md is missing"
  changelog > CHANGELOG.md
  for version in 9.9.9 1.2 1.2.0; do
    run notes "$version"
    [ "$status" -ne 0 ] || { echo "$version geht durch"; return 1; }
    contains "$output" "has no section \"## [$version]\" with content"
  done
}

@test "ohne Text im Changelog wird nichts veröffentlicht" {
  new_checkout
  run publish tag=v9.9.9 files='dist/*'
  [ "$status" -ne 0 ]
  equal "$(cat "$HUB/calls")" ""
}

@test "neue Version: Release mit Dateien, Text und Tag auf dem Commit des Laufs" {
  new_checkout
  publish tag=v1.2.3 files=$'dist/*.msi\n\ndist/SHA256SUMS.txt\n'
  equal "$(assets v1.2.3)" "SHA256SUMS.txt,app.msi"
  equal "$(release v1.2.3 '"\(.targetCommitish) \(.name) \(.isDraft) \(.isPrerelease)"')" "$GITHUB_SHA v1.2.3 false false"
  equal "$(release v1.2.3 .body)" "$(notes 1.2.3)"
  equal "$(cat "$(step_output notes-file)")" "$(notes 1.2.3)"
}

@test "Titel, Anhang am Text, Vorabversion" {
  new_checkout
  publish tag=v1.3.0-rc.1 title="App 1.3.0 Probe" append='Image: `example.test/app:1.3.0-rc.1`'
  equal "$(release v1.3.0-rc.1 '"\(.name) \(.isPrerelease)"')" "App 1.3.0 Probe true"
  equal "$(release v1.3.0-rc.1 .body)" $'- Probe\n\nImage: `example.test/app:1.3.0-rc.1`'
}

@test "Lauf eines Tags: Tag wird nie neu angelegt" {
  new_checkout
  GITHUB_REF=refs/tags/v1.2.3 publish tag=v1.2.3 files='dist/*'
  contains "$(writes)" "--verify-tag"
  lacks "$(writes)" "--target"
}

@test "Muster ohne Treffer: Abbruch vor dem Veröffentlichen" {
  new_checkout
  run publish tag=v1.2.3 files=$'dist/*.msi\ndist/*.exe'
  [ "$status" -ne 0 ]
  contains "$output" "no file matches dist/*.exe"
  equal "$(writes)" ""
}

@test "Pfade von Windows-Runnern: Rückstriche und Wagenrücklauf" {
  new_checkout
  publish tag=v1.2.3 files=$'dist\\*.msi\r\ndist\\SHA256SUMS.txt\r\n'
  equal "$(assets v1.2.3)" "SHA256SUMS.txt,app.msi"
}

@test "Pfad mit Leerzeichen ist ein Pfad" {
  bug "CW-8: ein Pfad mit Leerzeichen in files wird an den Leerzeichen zerlegt, das Release scheitert"
  new_checkout
  echo x > "dist/App Setup.msi"
  publish tag=v1.2.3 files="dist/App Setup.msi"
  equal "$(assets v1.2.3)" "App.Setup.msi"
}

@test "zweiter Lauf mit einer Datei, die GitHub umbenannt hat" {
  bug "CW-9: eine Datei mit Leerzeichen im Namen gilt beim zweiten Lauf als fehlend, der Lauf scheitert"
  new_checkout
  echo x > "dist/App Setup.msi"
  publish tag=v1.2.3 files='dist/*'
  equal "$(assets v1.2.3)" "App.Setup.msi,SHA256SUMS.txt,app.msi"
  run publish tag=v1.2.3 files='dist/*'
  [ "$status" -eq 0 ]
}

@test "zweiter Lauf: fehlende Dateien kommen dazu, vorhandene werden nie ersetzt" {
  new_checkout
  publish tag=v1.2.3 files='dist/*.msi'
  echo "anderer Build" > dist/app.msi
  publish tag=v1.2.3 files='dist/*'
  equal "$(assets v1.2.3)" "SHA256SUMS.txt,app.msi"
  equal "$(release v1.2.3 '.assets[] | select(.name == "app.msi").content')" "programm"
  : > "$HUB/calls"
  run publish tag=v1.2.3 files='dist/*'
  [ "$status" -eq 0 ]
  equal "$(writes)" ""
}

@test "Tag zeigt auf einen anderen Commit: kein Release, auch nicht bei annotiertem Tag" {
  new_checkout
  git tag v1.2.3
  git tag -a v1.2.30 -m "Version 1.2.30"
  git push -q origin v1.2.3 v1.2.30
  git commit -q --allow-empty -m "danach" && git push -q origin main
  GITHUB_SHA="$(git rev-parse HEAD)"
  for tag in v1.2.3 v1.2.30; do
    run publish tag="$tag" files='dist/*'
    [ "$status" -eq 0 ]
    contains "$output" "::warning::$tag already points to"
  done
  equal "$(writes)" ""
}

@test "Tag zeigt schon auf den Commit des Laufs: Release wird nachgeholt" {
  new_checkout
  git tag v1.2.3
  git tag -a v1.2.30 -m "Version 1.2.30"
  git push -q origin v1.2.3 v1.2.30
  publish tag=v1.2.3 files='dist/*'
  publish tag=v1.2.30 files='dist/*'
  equal "$(assets v1.2.3) $(assets v1.2.30)" "SHA256SUMS.txt,app.msi SHA256SUMS.txt,app.msi"
}

@test "Remote nicht erreichbar: Abbruch, denn der Tag könnte woanders stehen" {
  new_checkout
  git remote set-url origin "$BATS_TEST_TMPDIR/weg.git"
  run publish tag=v1.2.3 files='dist/*'
  [ "$status" -ne 0 ]
  equal "$(writes)" ""
}

@test "hängender Entwurf desselben Commits wird mit frischen Dateien abgeschlossen" {
  new_checkout
  draft v1.2.3 "$GITHUB_SHA" app.msi
  publish tag=v1.2.3 files='dist/*'
  equal "$(release v1.2.3 .isDraft) $(assets v1.2.3)" "false SHA256SUMS.txt,app.msi"
  equal "$(release v1.2.3 '.assets[] | select(.name == "app.msi").content')" "programm"
  equal "$(release v1.2.3 .body)" "$(notes 1.2.3)"
}

@test "Entwurf eines anderen Commits wird verworfen, seine Dateien kommen nicht ins Release" {
  new_checkout
  draft v1.2.3 2222222222222222222222222222222222222222 alt.msi
  publish tag=v1.2.3 files='dist/*'
  equal "$(assets v1.2.3)" "SHA256SUMS.txt,app.msi"
  equal "$(release v1.2.3 '"\(.targetCommitish) \(.isDraft)"')" "$GITHUB_SHA false"
}

@test "GitHub lehnt ab: der Schritt ist rot, der nächste Lauf holt es nach" {
  new_checkout
  fails_once 500 "release create*"
  run publish tag=v1.2.3 files='dist/*'
  [ "$status" -ne 0 ]
  publish tag=v1.2.3 files='dist/*'
  equal "$(assets v1.2.3)" "SHA256SUMS.txt,app.msi"
}
