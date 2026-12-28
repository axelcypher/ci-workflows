#!/usr/bin/env bash
# Drift-Wächter: prüft alle aktiven Repos eines Owners gegen den Standard ihrer Funktionsgruppe
# (homelab-docs: GitHub-Repos nach Gruppen) und schreibt einen Markdown-Bericht auf stdout.
#
#   drift.sh <owner> [profiles.yaml]
#
# Geprüft wird nur, was sich über die API lesen lässt; Secret-Werte werden nie gelesen, nur ihre Namen.
#   - mindestens ein typ-Topic (jedes bekannt, je Gruppe geprüft) und genau ein thema-Topic
#   - Branch dev vorhanden (wo die Gruppe ihn verlangt)
#   - Workflow, der ci-workflows/<gruppe>.yml@v1 aufruft (wo die Gruppe einen hat), mit concurrency
#   - öffentliche Repos: keine Variable RUNNER_PROFIL und kein self-hosted in den Workflows
#   - Secrets der Gruppe vorhanden (Namen) und keine alten Namen aus der Abweichungsliste
# Archivierte Repos werden übersprungen. Exit 0 auch bei Befunden; die Zahl steht am Ende.

set -euo pipefail
owner="${1:?owner fehlt}"
profiles="${2:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bootstrap/profiles.yaml}"

legacy_names='DEPLOY_TOKEN ANDROID_KEYSTORE_B64 GOOGLE_SERVICES_JSON_B64 DEPLOY_KEY HOMELAB_DEPLOY_KEY DECKLEDGER_DEPLOY_TOKEN CLOSEBY_DEPLOY_TOKEN HELIO_DEPLOY_TOKEN ITINERA_DEPLOY_TOKEN'

total=0
report=""
add() { report+="$1"$'\n'; }

# Mit App-Token liefert nur installation/repositories auch private Repos (users/<owner>/repos zeigt einem
# Installations-Token nur öffentliche); mit einem PAT (DRIFT_TOKEN) bleibt users/<owner>/repos.
# Templates (typ-template) haben bewusst kein thema-Topic und keine CI; sie fallen hier heraus.
jq_row='select((.archived | not) and (.is_template | not)) | [.name, .visibility, (.topics | join(","))] | @tsv'
if gh api 'installation/repositories?per_page=1' --silent 2> /dev/null; then
  list="$(gh api 'installation/repositories?per_page=100' --paginate \
    --jq ".repositories[] | select(.owner.login == \"$owner\") | $jq_row")"
else
  list="$(gh api "users/$owner/repos?per_page=100&type=owner" --paginate --jq ".[] | $jq_row")"
fi
# Ohne Liste wurde nichts geprüft: abbrechen, sonst sähe der Bericht sauber aus und das Issue würde geschlossen.
[ -n "$list" ] || { echo "Keine Repos von $owner lesbar" >&2; exit 1; }
mapfile -t repos <<< "$list"

# Prüft ein Repo gegen eine Gruppe; ein Repo, das mehreres baut, hat mehrere typ-Topics und wird gegen jede geprüft.
check_group() {
  local group="$1" b wf files f body callers="" no_concurrency="" other_ref="" call secrets s
  prof() { yq -r "(.groups.\"$group\".$1 // .defaults.$1) | $2" "$profiles"; }
  for b in $(prof branches '.[]'); do
    grep -qx "$b" <<< "$branches_seen" && continue
    branches_seen+="$b"$'\n'
    gh api "repos/$repo/branches/$b" --silent 2> /dev/null || findings+=("Branch $b fehlt")
  done

  wf="$(prof workflow '.')"
  if [ -n "$wf" ]; then
    # Nur echte Aufrufe zählen, keine auskommentierten.
    call="^[[:space:]]*uses:[[:space:]]*[\"']?axelcypher/ci-workflows/\.github/workflows/${wf//./\\.}@"
    files="$(gh api "repos/$repo/contents/.github/workflows" --jq '.[].path' 2> /dev/null || true)"
    for f in $files; do
      body="$(gh api "repos/$repo/contents/$f" -H 'Accept: application/vnd.github.raw' 2> /dev/null || true)"
      if grep -qE "$call" <<< "$body"; then
        callers+="$f "
        grep -q '^concurrency:' <<< "$body" || no_concurrency+="$f "
        ! grep -E "$call" <<< "$body" | grep -qvE "${call}v1[\"']?([[:space:]]|\$)" || other_ref+="$f "
      fi
    done
    [ -n "$callers" ] || findings+=("kein Workflow ruft ci-workflows/$wf auf")
    [ -z "$other_ref" ] || findings+=("ci-workflows/$wf nicht auf @v1: $other_ref")
    [ -z "$no_concurrency" ] || findings+=("ohne concurrency: $no_concurrency")
  fi

  secrets="$(gh api "repos/$repo/actions/secrets" --jq '.secrets[].name' 2> /dev/null)" || secrets='?' # gh schreibt auch Fehlerantworten auf stdout
  [ "$secrets" != '?' ] || return 0
  for s in $(prof secrets 'keys | .[]'); do
    grep -qx "$s" <<< "$secrets" || findings+=("Secret $s fehlt")
  done
}

for line in "${repos[@]}"; do
  IFS=$'\t' read -r name visibility topics <<< "$line"
  repo="$owner/$name"
  # ci-workflows und ci-drift sind die CI selbst; waybound bleibt unangetastet (Tobias).
  case "$name" in ci-workflows | ci-drift | waybound) continue ;; esac
  typ="$(tr ',' '\n' <<< "$topics" | grep '^typ-' || true)"
  thema="$(tr ',' '\n' <<< "$topics" | grep '^thema-' || true)"
  findings=() self_hosted=0 groups="" branches_seen=""

  [ -n "$typ" ] || findings+=("typ-Topic fehlt")
  [ "$(grep -c . <<< "$thema")" = 1 ] || findings+=("thema-Topic: $(paste -sd, <<< "${thema:-fehlt}") (genau eins erwartet)")

  for t in $typ; do
    group="$(yq -r ".groups | to_entries[] | select(.value.typ == \"$t\") | .key" "$profiles")"
    if [ -z "$group" ]; then
      findings+=("typ-Topic $t unbekannt")
      continue
    fi
    groups+="${groups:+,}$group"
    check_group "$group"
  done

  if [ -n "$groups" ]; then
    # Eigene Runner nur über den Standard-Ausdruck der Templates (github.event.repository.private && …).
    files="$(gh api "repos/$repo/contents/.github/workflows" --jq '.[].path' 2> /dev/null || true)"
    for f in $files; do
      body="$(gh api "repos/$repo/contents/$f" -H 'Accept: application/vnd.github.raw' 2> /dev/null || true)"
      grep -vE '^[[:space:]]*#' <<< "$body" | grep -E 'self-hosted|helen-linux|RUNNER_PROFIL|CI_RUNNER' \
        | grep -v 'github.event.repository.private &&' | grep -q . && self_hosted=1
    done
    secrets="$(gh api "repos/$repo/actions/secrets" --jq '.secrets[].name' 2> /dev/null)" || secrets='?' # gh schreibt auch Fehlerantworten auf stdout
    if [ "$secrets" != '?' ]; then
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
    add "### $name (${groups:-ohne Gruppe}, $visibility)"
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
