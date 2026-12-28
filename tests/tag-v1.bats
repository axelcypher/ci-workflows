#!/usr/bin/env bats
# tag-v1.yml bewegt den Tag, den alle Repos einbinden. Fehlt v1 oder steht er falsch, trifft das jede CI.
load helpers

OLD=1111111111111111111111111111111111111111
NEW=2222222222222222222222222222222222222222

github() { # Stand auf GitHub: main auf NEW, v1 noch auf OLD
  github_ref app heads/main "$NEW"
  github_ref app tags/v1 "$OLD"
}
move() { INPUT_COMMIT="${1:-$NEW}" MAIN=main step tag-v1 move "v1 verschieben"; }
tag() { jq -r .object.sha "$HUB/repos/alice/app/git/ref/tags/$1.json"; }
tags() { ls "$HUB/repos/alice/app/git/ref/tags"; }

@test "v1 wird auf den freigegebenen Stand von main verschoben" {
  github
  # Großbuchstaben und Leerzeichen aus der Zwischenablage stören nicht.
  run move " ${NEW^^} "
  [ "$status" -eq 0 ]
  equal "$(tag v1)" "$NEW"
  equal "$(cat "$GITHUB_STEP_SUMMARY")" "v1: $OLD -> $NEW (verschoben)"
}

@test "nur auf main, nur mit vollem Hash, nur mit dem aktuellen Stand von main" {
  github
  GITHUB_REF=refs/heads/probe run move
  [ "$status" -ne 0 ]
  for commit in "" main 2222222 "$OLD" "${NEW}2"; do
    INPUT_COMMIT="$commit" MAIN=main run step tag-v1 move "v1 verschieben"
    [ "$status" -ne 0 ] || { echo "'$commit' geht durch"; return 1; }
  done
  equal "$(writes)" ""
}

@test "steht v1 schon richtig, passiert nichts" {
  github
  github_ref app tags/v1 "$NEW"
  run move
  [ "$status" -eq 0 ]
  equal "$(writes)" ""
}

@test "GitHub verbietet das Verschieben (Workflow-Dateien): Probe, dann v1 neu anlegen" {
  github
  fails 403 "PATCH *"
  run move
  [ "$status" -eq 0 ]
  equal "$(tag v1)" "$NEW"
  equal "$(tags)" "v1.json"
  # Die Probe kommt vor dem Löschen.
  equal "$(writes | cut -d ' ' -f 1,2 | sed 's|repos/alice/app/git/||')" \
    $'PATCH refs/tags/v1\nPOST refs\nDELETE refs/tags/v1-probe-77\nDELETE refs/tags/v1\nPOST refs'
}

@test "darf auch kein neuer Tag entstehen, bleibt v1, wo er ist" {
  github
  fails 403 "PATCH *"
  fails 403 "POST *"
  run move
  [ "$status" -ne 0 ]
  equal "$(tag v1)" "$OLD"
}

@test "andere Fehler beim Verschieben rühren v1 nicht an" {
  for failure in 500 422 netz; do
    github
    fails_once "$failure" "PATCH *"
    run move
    [ "$status" -ne 0 ] || { echo "$failure geht durch"; return 1; }
    equal "$(tag v1)" "$OLD"
  done
}

@test "Anlegen klemmt kurz: v1 kommt beim dritten Versuch" {
  github
  fails 403 "PATCH *"
  fails_once 500 "POST * ref=refs/tags/v1 *"
  fails_once 500 "POST * ref=refs/tags/v1 *"
  run move
  [ "$status" -eq 0 ]
  equal "$(tag v1)" "$NEW"
}

@test "v1 fehlt nach einem Fehlschlag: ein neuer Lauf legt ihn wieder an" {
  github
  fails 403 "PATCH *"
  fails 500 "POST * ref=refs/tags/v1 *"
  run move
  contains "$output" "v1 ist gelöscht und ließ sich nicht neu anlegen"
  rm "$HUB/fail"
  run move
  [ "$status" -eq 0 ]
  equal "$(tag v1)" "$NEW"
}

@test "v1 nicht lesbar ist nicht dasselbe wie v1 fehlt" {
  github
  for failure in 500 403 netz; do
    fails_once "$failure" "GET *git/ref/tags/v1*"
    run move
    [ "$status" -ne 0 ] || { echo "$failure geht durch"; return 1; }
    equal "$(writes)" ""
  done
}
