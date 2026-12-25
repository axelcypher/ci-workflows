#!/usr/bin/env bats
# container.yml: Wann ist ein Lauf ein Release, und was landet im Deploy-PR? Ein falsches Tag dort kommt in den Betrieb.
load helpers

# Repo im Arbeitsordner mit einem Release v1.2.2
app_repo() {
  git init -q .
  git commit -q --allow-empty -m "Version 1.2.2"
  git tag v1.2.2
}
release_step() { # [ON_MAIN] [version-command]
  : > "$GITHUB_OUTPUT"
  ON_MAIN="${1:-true}" VERSION_CMD="${2:-}" step container checks "Release?"
}
decision() { echo "$(step_output release) $(step_output tag) $(step_output version)"; }

@test "Image und Dockerfile: Vorgaben, Kleinschreibung, eigener Pfad" {
  mkdir -p web && touch Dockerfile web/Dockerfile web/prod.Dockerfile
  GITHUB_REPOSITORY=Alice/App CONTEXT=. IMAGE_IN="" DOCKERFILE_IN="" step container checks "Image und Dockerfile"
  equal "$(step_output image) $(step_output dockerfile)" "ghcr.io/alice/app ./Dockerfile"
  CONTEXT=web/ IMAGE_IN=ghcr.io/Alice/Web DOCKERFILE_IN="" step container checks "Image und Dockerfile"
  equal "$(step_output image) $(step_output dockerfile)" "ghcr.io/alice/web web/Dockerfile"
  CONTEXT=. IMAGE_IN="" DOCKERFILE_IN=web/prod.Dockerfile step container checks "Image und Dockerfile"
  equal "$(step_output dockerfile)" web/prod.Dockerfile
  CONTEXT=api IMAGE_IN="" DOCKERFILE_IN="" run step container checks "Image und Dockerfile"
  [ "$status" -ne 0 ]
}

@test "Release?: Tag-Lauf ja, normaler Push nein" {
  app_repo
  echo 1.3.0 > VERSION
  GITHUB_REF=refs/tags/v1.2.3 GITHUB_REF_NAME=v1.2.3 release_step false
  equal "$(decision)" "true v1.2.3 1.2.3"
  GITHUB_REF=refs/heads/dev release_step false
  equal "$(decision)" "false  "
}

@test "Release?: neue Version auf main, Quelle in dieser Reihenfolge" {
  app_repo
  printf 'v1.3.0\r\n' > VERSION
  release_step
  equal "$(decision)" "true v1.3.0 1.3.0"
  # package.json ohne Version zählt nicht, mit Version geht sie vor
  echo '{"name": "app"}' > package.json
  release_step
  equal "$(step_output tag)" v1.3.0
  echo '{"version": "1.4.0-rc.1"}' > package.json
  release_step
  equal "$(step_output tag)" v1.4.0-rc.1
  release_step true 'echo 2.0.0'
  equal "$(step_output tag)" v2.0.0
}

@test "Release?: vorhandener Tag ist kein neues Release" {
  app_repo
  echo 1.2.2 > VERSION
  release_step
  equal "$(decision)" "false  "
}

@test "Release?: unbrauchbare Version bricht ab, statt etwas zu veröffentlichen" {
  app_repo
  run release_step
  [ "$status" -ne 0 ]
  for version in "" latest 1.2 1.2.3+build "1.2.3 beta" '1.2.3;x'; do
    echo "$version" > VERSION
    run release_step
    # Leerzeichen entfernt der Schritt: „1.2.3 beta“ wird zu 1.2.3beta
    [ "$status" -ne 0 ] || { echo "'$version' geht durch"; return 1; }
    equal "$(step_output release)" ""
  done
  run release_step true 'echo 3.0.0; false'
  [ "$status" -ne 0 ]
  equal "$(step_output release)" ""
}

@test "Tag liegt auf main: in allen Workflows dieselbe Prüfung" {
  local workflow
  git init -q --bare "$BATS_TEST_TMPDIR/origin.git"
  app_repo
  git remote add origin "$BATS_TEST_TMPDIR/origin.git"
  git push -q origin main
  main="$(git rev-parse HEAD)"
  git switch -qc seitenast && git commit -q --allow-empty -m "nicht auf main"
  for workflow in container ha-addon tauri android obsidian-plugin wow-addon; do
    GITHUB_SHA="$main" step "$workflow" checks "Tag liegt auf main"
    GITHUB_SHA="$(git rev-parse HEAD)" run step "$workflow" checks "Tag liegt auf main"
    [ "$status" -eq 1 ] || { echo "$workflow lässt einen Tag neben main durch"; return 1; }
    contains "$output" "liegt nicht auf main"
  done
}

@test "Werkzeug-Versionen: Zahl oder Datei" {
  NODE_IN=file:.nvmrc GO_IN=1.25 step container checks "Werkzeug-Versionen"
  equal "$(step_output node_file)|$(step_output node_version)|$(step_output go_version)" ".nvmrc||1.25"
}

# Deploy-PR

inputs() { # [deploy-file] [deploy-key] [deploy-targets] [Secrets der App vorhanden]
  : > "$GITHUB_ENV"
  HAS_APP="${4:-true}" HAS_TOKEN=false DEPLOY_REPO=alice/gitops DEPLOY_FILE="${1:-}" DEPLOY_KIND=yaml DEPLOY_KEY="${2:-}" DEPLOY_TARGETS="${3:-}" \
    step container deploy "Eingaben prüfen"
}

@test "Eingaben: beide Schreibweisen, Kommentare und Leerzeilen" {
  inputs apps/app/values.yaml .image.tag $'# Docker\n\nhosts/a/prod.env env APP_VERSION # Kommentar\n'
  equal "$(cat "$RUNNER_TEMP/targets" | sed 's/ *$//')" $'apps/app/values.yaml yaml .image.tag\nhosts/a/prod.env env APP_VERSION'
  equal "$(cat "$GITHUB_ENV")" $'DEPLOY_OWNER=alice\nDEPLOY_NAME=gitops\nNEED_YQ=true'
  inputs "" "" "hosts/a/prod.env env APP_VERSION"
  lacks "$(cat "$GITHUB_ENV")" NEED_YQ
}

@test "Eingaben: ohne Zugang, ohne Ziel oder mit unvollständigem Ziel bricht der Lauf ab" {
  run inputs a.yaml .image.tag "" false
  [ "$status" -ne 0 ]
  for targets in "" "# nur Kommentar" "a.yaml yaml" "a.yaml .image.tag" "a.yaml json .tag" "a.yaml yaml .tag zuviel"; do
    run inputs "" "" "$targets"
    [ "$status" -ne 0 ] || { echo "'$targets' geht durch"; return 1; }
  done
  run inputs a.yaml ""
  [ "$status" -ne 0 ]
}

@test "Token: das der App geht vor und wird verdeckt" {
  APP_TOKEN=app-geheim FALLBACK=alt run step container deploy "Token wählen"
  equal "$output" "::add-mask::app-geheim"
  APP_TOKEN="" FALLBACK=alt step container deploy "Token wählen"
  equal "$(cat "$GITHUB_ENV")" $'TOKEN=app-geheim\nTOKEN=alt'
}

# GitOps-Repo mit Werten zweier Dienste, ausgecheckt nach gitops/
gitops_repo() {
  git init -q --bare "$BATS_TEST_TMPDIR/gitops.git"
  git clone -q "$BATS_TEST_TMPDIR/gitops.git" gitops 2> /dev/null
  cd gitops || return
  cat > values.yaml << 'YAML'
# Werte der App

controllers:
  main:
    containers:
      main:
        image:
          repository: ghcr.io/alice/app
          tag: "v1.2.2" # setzt die CI

      sidecar:
        image: { repository: ghcr.io/alice/sidecar, tag: v0.9.0 }

service:
  tag: 'v0.8.0'
YAML
  printf '# Versionen\nAPP_VERSION=v1.2.2\nAPP_VERSION_OLD=v1.2.1\nMY_APP_VERSION=v1.2.2\n' > prod.env
  git add . && git commit -qm "Stand" && git push -q origin main
}
MAIN_TAG=.controllers.main.containers.main.image.tag
deploy() { # <ziele> [tag]
  printf '%s\n' "$1" > "$RUNNER_TEMP/targets"
  DEPLOY_REPO=alice/gitops TAG="${2:-v1.2.3}" TOKEN=fake-deploy step container deploy "Image-Tag setzen und PR öffnen"
}
pushed() { git ls-remote --heads origin 'deploy/*' | cut -f 2; }
# Was der Deploy-Branch gegenüber main ändert, nur die Zeilen
change() { git diff -U0 origin/main "${1:-deploy/app-v1.2.3}" | grep -E '^[-+][^-+]'; }

@test "Deploy-PR: ändert genau eine Zeile, Kommentare und Leerzeilen bleiben" {
  gitops_repo
  deploy "values.yaml yaml $MAIN_TAG"
  equal "$(pushed)" refs/heads/deploy/app-v1.2.3
  equal "$(change origin/deploy/app-v1.2.3)" $'-          tag: "v1.2.2" # setzt die CI\n+          tag: v1.2.3 # setzt die CI'
  equal "$(git rev-list --count origin/main..origin/deploy/app-v1.2.3)" 1
  equal "$(jq -r '"\(.url) \(.title) | \(.head) -> \(.base) | \(.auth)"' "$HUB/pull.json")" \
    "https://api.github.com/repos/alice/gitops/pulls deploy(app): v1.2.3 | deploy/app-v1.2.3 -> main | Authorization: Bearer fake-deploy"
  contains "$(jq -r .body "$HUB/pull.json")" "https://github.example.test/alice/app/releases/tag/v1.2.3"
}

@test "Deploy-PR: mehrere Ziele in einem PR, Variable in env-Datei nur bei genauem Namen" {
  gitops_repo
  deploy $'values.yaml yaml .service.tag\nprod.env env APP_VERSION'
  equal "$(change)" $'-APP_VERSION=v1.2.2\n+APP_VERSION=v1.2.3\n-  tag: \'v0.8.0\'\n+  tag: v1.2.3'
  equal "$(wc -l < "$HUB/pull.json")" 1
}

@test "Deploy-PR: fehlt Datei oder Schlüssel, wird nichts gepusht, auch nicht das erste Ziel" {
  gitops_repo
  for wrong in "fehlt.yaml yaml .image.tag" "values.yaml yaml .image.tag" "prod.env env APP_VERS"; do
    git switch -q main && git branch -qD deploy/app-v1.2.3 2> /dev/null || true
    run deploy $'prod.env env MY_APP_VERSION\n'"$wrong"
    [ "$status" -ne 0 ] || { echo "'$wrong' geht durch"; return 1; }
    git checkout -q .
  done
  equal "$(pushed)$(cat "$HUB/pull.json" 2> /dev/null)" ""
}

@test "Deploy-PR: ist die Zeile nicht eindeutig, bricht der Lauf ab, statt den falschen Dienst zu ändern" {
  gitops_repo
  # zwei Dienste mit demselben alten Tag
  sed -i "s/'v0.8.0'/v1.2.2/" values.yaml && git commit -qam "gleicher Stand"
  run deploy "values.yaml yaml $MAIN_TAG"
  [ "$status" -ne 0 ]
  contains "$output" "nicht eindeutig (2 Treffer)"
  # Zeile des Schlüssels unlesbar ({ … }), dafür passt die eines anderen Dienstes
  git switch -q main && git branch -qD deploy/app-v1.2.3 && sed -i 's/^  tag: v1.2.2/  tag: v0.9.0/' values.yaml && git commit -qam "Falle"
  run deploy "values.yaml yaml .controllers.main.containers.sidecar.image.tag"
  [ "$status" -ne 0 ]
  equal "$(pushed)" ""
}

@test "Deploy-PR: Tag steht schon überall, also kein PR" {
  gitops_repo
  run deploy $'prod.env env APP_VERSION\nprod.env env MY_APP_VERSION' v1.2.2
  [ "$status" -eq 0 ]
  equal "$(pushed)$(cat "$HUB/pull.json" 2> /dev/null)" ""
}

@test "Deploy-PR: zweiter Lauf, solange der PR offen ist, ist in Ordnung" {
  gitops_repo
  deploy "prod.env env APP_VERSION"
  git switch -q main && git branch -qD deploy/app-v1.2.3
  echo 422 > "$HUB/pull-status"
  run deploy "prod.env env APP_VERSION"
  [ "$status" -eq 0 ]
  contains "$output" "gibt es schon"
  equal "$(change origin/deploy/app-v1.2.3)" $'-APP_VERSION=v1.2.2\n+APP_VERSION=v1.2.3'
}

@test "Deploy-PR: lehnt GitHub ab oder ist es nicht erreichbar, ist der Lauf rot" {
  gitops_repo
  for status_code in 403 500 netz; do
    git switch -q main && git branch -qD deploy/app-v1.2.3 2> /dev/null || true
    echo "$status_code" > "$HUB/pull-status"
    run deploy "prod.env env APP_VERSION"
    [ "$status" -ne 0 ] || { echo "$status_code geht durch"; return 1; }
  done
}
