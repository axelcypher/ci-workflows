#!/usr/bin/env bash
# Drift-Wächter: prüft alle aktiven Repos eines Owners gegen den Standard ihrer Funktionsgruppe
# (homelab-docs: GitHub-Repos nach Gruppen) und schreibt einen Markdown-Bericht auf stdout.
#
#   drift.sh <owner> [profiles.yaml]
#
# Geprüft wird nur, was sich über die API lesen lässt; Secret-Werte werden nie gelesen, nur ihre Namen.
#   - genau ein typ- und ein thema-Topic, typ bekannt
#   - Branch dev vorhanden (wo die Gruppe ihn verlangt)
#   - Workflow, der ci-workflows/<gruppe>.yml@v1 aufruft (wo die Gruppe einen hat), mit concurrency
#   - öffentliche Repos: keine Variable RUNNER_PROFIL und kein self-hosted in den Workflows
#   - Secrets der Gruppe vorhanden (Namen) und keine alten Namen aus der Abweichungsliste
# Archivierte Repos und Forks ohne typ-Topic werden übersprungen. Exit 0 auch bei Befunden; die Zahl steht am Ende.

set -euo pipefail
owner="${1:?owner fehlt}"
profiles="${2:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bootstrap/profiles.yaml}"

legacy_names='DEPLOY_TOKEN ANDROID_KEYSTORE_B64 GOOGLE_SERVICES_JSON_B64 DEPLOY_KEY HOMELAB_DEPLOY_KEY DECKLEDGER_DEPLOY_TOKEN CLOSEBY_DEPLOY_TOKEN HELIO_DEPLOY_TOKEN ITINERA_DEPLOY_TOKEN'

total=0
report=""
add() { report+="$1"$'\n'; }

mapfile -t repos < <(gh api "users/$owner/repos?per_page=100&type=owner" --paginate \
  --jq '.[] | select(.archived | not) | [.name, .visibility, (.topics | join(","))] | @tsv')

for line in "${repos[@]}"; do
  IFS=$'\t' read -r name visibility topics <<< "$line"
  repo="$owner/$name"
  [ "$name" = ci-workflows ] && continue
  typ="$(tr ',' '\n' <<< "$topics" | grep '^typ-' || true)"
  thema="$(tr ',' '\n' <<< "$topics" | grep '^thema-' || true)"
  findings=() self_hosted=0

  [ "$(grep -c . <<< "$typ")" = 1 ] || findings+=("typ-Topic: $(paste -sd, <<< "${typ:-fehlt}") (genau eins erwartet)")
  [ "$(grep -c . <<< "$thema")" = 1 ] || findings+=("thema-Topic: $(paste -sd, <<< "${thema:-fehlt}") (genau eins erwartet)")

  group=""
  if [ -n "$typ" ] && [ "$(grep -c . <<< "$typ")" = 1 ]; then
    group="$(yq -r ".groups | to_entries[] | select(.value.typ == \"$typ\") | .key" "$profiles")"
    [ -n "$group" ] || findings+=("typ-Topic $typ unbekannt")
  fi

  if [ -n "$group" ]; then
    prof() { yq -r "(.groups.\"$group\".$1 // .defaults.$1) | $2" "$profiles"; }
    for b in $(prof branches '.[]'); do
      gh api "repos/$repo/branches/$b" --silent 2> /dev/null || findings+=("Branch $b fehlt")
    done

    wf="$(prof workflow '.')"
    files="$(gh api "repos/$repo/contents/.github/workflows" --jq '.[].path' 2> /dev/null || true)"
    callers="" no_concurrency=""
    for f in $files; do
      body="$(gh api "repos/$repo/contents/$f" -H 'Accept: application/vnd.github.raw' 2> /dev/null || true)"
      if [ -n "$wf" ] && grep -q "axelcypher/ci-workflows/.github/workflows/$wf@" <<< "$body"; then
        callers+="$f "
        grep -q '^concurrency:' <<< "$body" || no_concurrency+="$f "
      fi
      # Der Standard-Ausdruck der Templates wählt eigene Runner nur für private Repos
      # (github.event.repository.private && …); solche Zeilen zählen nicht.
      grep -E 'self-hosted|helen-linux|RUNNER_PROFIL|CI_RUNNER' <<< "$body" \
        | grep -v 'github.event.repository.private &&' | grep -q . && self_hosted=1
    done
    if [ -n "$wf" ]; then
      [ -n "$callers" ] || findings+=("kein Workflow ruft ci-workflows/$wf auf")
      [ -z "$no_concurrency" ] || findings+=("ohne concurrency: $no_concurrency")
    fi

    secrets="$(gh api "repos/$repo/actions/secrets" --jq '.secrets[].name' 2> /dev/null || echo '?')"
    if [ "$secrets" != '?' ]; then
      for s in $(prof secrets 'keys | .[]'); do
        grep -qx "$s" <<< "$secrets" || findings+=("Secret $s fehlt")
      done
      for s in $legacy_names; do
        grep -qx "$s" <<< "$secrets" && findings+=("alter Secret-Name $s")
      done
    fi
  fi

  if [ "$visibility" = public ]; then
    gh api "repos/$repo/actions/variables/RUNNER_PROFIL" --silent 2> /dev/null && findings+=("öffentlich, aber RUNNER_PROFIL gesetzt")
    [ "${self_hosted:-0}" = 1 ] && findings+=("öffentlich, aber Workflow verweist auf eigene Runner")
  fi

  if [ ${#findings[@]} -gt 0 ]; then
    total=$((total + ${#findings[@]}))
    add "### $name (${group:-ohne Gruppe}, $visibility)"
    for f in "${findings[@]}"; do add "- $f"; done
    add ""
  fi
  unset self_hosted
done

echo "## Drift-Bericht $(date -u +%Y-%m-%d)"
echo
if [ "$total" = 0 ]; then
  echo "Keine Abweichungen."
else
  echo "$total Abweichungen in den Repos unten. Regeln: homelab-docs/docs/apps/GitHub-Repos nach Gruppen.md"
  echo
  printf '%s' "$report"
fi
echo
echo "drift $total"
