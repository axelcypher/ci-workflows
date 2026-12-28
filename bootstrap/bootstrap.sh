#!/usr/bin/env bash
# Richtet ein Repo nach dem Standard seiner Funktionsgruppe ein (homelab-docs: GitHub-Repos nach Gruppen).
#
#   bootstrap.sh <owner/repo> --group <gruppe> --thema <thema-…> [--app <name>] [--profil homelab|switch]
#                [--skip-secrets] [--dry-run]
#
# Was es tut (jeder Schritt ist wiederholbar, vorhandene Werte werden überschrieben):
#   1. Topics: typ-<gruppe> und thema-<bereich> setzen, alte typ-/thema-Topics ersetzen, andere Topics bleiben
#   2. Branch dev aus main anlegen, falls er fehlt
#   3. Branch-Schutz für main und dev: Änderungen nur per PR, kein Force-Push, kein Löschen
#   4. Repo-Einstellungen: Squash-Merge, Branch nach Merge löschen
#   5. Variable RUNNER_PROFIL (homelab | switch; öffentliche Repos bekommen keine, sie laufen auf GitHub)
#   6. Secrets und Variablen der Gruppe aus dem Vault (Mount apps); Werte gehen per Pipe an gh, nie in die Ausgabe
#
# Braucht: gh (angemeldet, Admin-Recht auf das Repo), yq v4 (mikefarah), für Schritt 6 vault (VAULT_ADDR, Anmeldung).
# Läuft auf helen (RC) oder überall, wo gh und vault angemeldet sind. Neue Repos legt es nicht an.

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
profiles="$here/profiles.yaml"

repo="" group="" thema="" app="" profil="" skip_secrets=0 dry=0
usage() { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
[ $# -gt 0 ] || usage
repo="$1"; shift
while [ $# -gt 0 ]; do
  case "$1" in
    --group) group="$2"; shift 2 ;;
    --thema) thema="$2"; shift 2 ;;
    --app) app="$2"; shift 2 ;;
    --profil) profil="$2"; shift 2 ;;
    --skip-secrets) skip_secrets=1; shift ;;
    --dry-run) dry=1; shift ;;
    -h|--help) usage ;;
    *) echo "Unbekannte Option: $1" >&2; usage ;;
  esac
done

[[ "$repo" == */* ]] || { echo "Repo als owner/name angeben" >&2; exit 2; }
[ -n "$group" ] || { echo "--group fehlt" >&2; exit 2; }
command -v yq > /dev/null || { echo "yq (mikefarah, v4) fehlt" >&2; exit 1; }
yq -e ".groups.\"$group\"" "$profiles" > /dev/null 2>&1 || { echo "Unbekannte Gruppe: $group" >&2; exit 2; }
if [ -n "$thema" ]; then
  yq -e ".themen[] | select(. == \"$thema\")" "$profiles" > /dev/null 2>&1 || { echo "Unbekanntes Thema: $thema (siehe themen in profiles.yaml)" >&2; exit 2; }
fi
name="${repo#*/}"
app="${app:-$name}"

warn() { echo "WARNUNG: $*" >&2; }
step() { echo "== $*"; }
run() { if [ "$dry" = 1 ]; then echo "  (dry-run) $*"; else "$@"; fi; }
prof() { yq -r "(.groups.\"$group\".$1 // .defaults.$1) | $2" "$profiles"; }

visibility="$(gh api "repos/$repo" --jq .visibility)"
default_branch="$(gh api "repos/$repo" --jq .default_branch)"
echo "Repo $repo ($visibility), Gruppe $group, App $app"

# 1. Topics
step "Topics"
typ="$(prof typ '.')"
# Erst lesen, dann filtern: Scheitert das Lesen, bricht das Skript hier ab, statt die übrigen Topics zu löschen.
old="$(gh api "repos/$repo/topics" --jq '.names[]')"
mapfile -t keep < <(grep -vE '^(typ-|thema-|$)' <<< "$old")
topics=("${keep[@]}" "$typ")
if [ -n "$thema" ]; then
  topics+=("$thema")
else
  mapfile -t old_thema < <(grep '^thema-' <<< "$old")
  [ ${#old_thema[@]} -gt 0 ] && topics+=("${old_thema[@]}") || warn "kein thema- gesetzt (--thema angeben)"
fi
args=(); for t in "${topics[@]}"; do [ -n "$t" ] && args+=(-f "names[]=$t"); done
echo "  ${topics[*]}"
run gh api -X PUT "repos/$repo/topics" "${args[@]}" --silent

# 2. Branches
step "Branches"
mapfile -t branches < <(prof branches '.[]')
for b in "${branches[@]}"; do
  if gh api "repos/$repo/branches/$b" --silent 2> /dev/null; then
    echo "  $b vorhanden"
  else
    sha="$(gh api "repos/$repo/git/ref/heads/$default_branch" --jq .object.sha)"
    echo "  $b anlegen aus $default_branch"
    run gh api -X POST "repos/$repo/git/refs" -f "ref=refs/heads/$b" -f "sha=$sha" --silent
  fi
done

# 3. Branch-Schutz
step "Branch-Schutz"
mapfile -t protect < <(prof protect '.[]')
for b in "${protect[@]}"; do
  body='{"required_status_checks":null,"enforce_admins":false,"required_pull_request_reviews":{"required_approving_review_count":0},"restrictions":null,"allow_force_pushes":false,"allow_deletions":false}'
  if [ "$dry" = 1 ]; then
    echo "  (dry-run) Schutz für $b"
  elif ! printf '%s' "$body" | gh api -X PUT "repos/$repo/branches/$b/protection" --input - --silent 2> /dev/null; then
    warn "Branch-Schutz für $b nicht gesetzt (privates Repo ohne passenden Tarif oder fehlendes Admin-Recht)"
  else
    echo "  $b geschützt"
  fi
done

# 4. Repo-Einstellungen
step "Einstellungen"
run gh api -X PATCH "repos/$repo" -F allow_squash_merge=true -F delete_branch_on_merge=true -F allow_auto_merge=true --silent

# 5. Runner-Profil
step "Runner-Profil"
if [ "$visibility" = public ]; then
  [ "$profil" = homelab ] && { echo "homelab ist für öffentliche Repos nicht erlaubt (fremder Code auf eigenen Runnern)" >&2; exit 2; }
  if gh api "repos/$repo/actions/variables/RUNNER_PROFIL" --silent 2> /dev/null; then
    echo "  öffentlich: RUNNER_PROFIL entfernen"
    run gh api -X DELETE "repos/$repo/actions/variables/RUNNER_PROFIL" --silent
  else
    echo "  öffentlich: GitHub-hosted, keine Variable"
  fi
else
  profil="${profil:-switch}"
  case "$profil" in homelab|switch) ;; *) echo "--profil homelab oder switch" >&2; exit 2 ;; esac
  echo "  RUNNER_PROFIL=$profil"
  run gh variable set RUNNER_PROFIL --repo "$repo" --body "$profil"
fi

# 6. Secrets und Variablen aus dem Vault
vault_get() { # <pfad#schlüssel> -> Wert auf stdout (nur für Pipes)
  local ref="${1//\{app\}/$app}" mount
  mount="$(yq -r '.defaults.vault_mount' "$profiles")"
  vault kv get -mount="$mount" -field="${ref#*#}" "${ref%%#*}" 2> /dev/null
}
step "Secrets"
if [ "$skip_secrets" = 1 ]; then
  echo "  übersprungen (--skip-secrets)"
else
  mapfile -t secret_names < <(prof secrets 'keys | .[]')
  if [ ${#secret_names[@]} -gt 0 ]; then
    command -v vault > /dev/null || { warn "vault fehlt, Secrets übersprungen"; secret_names=(); }
  fi
  for s in "${secret_names[@]}"; do
    ref="$(prof secrets ".\"$s\"")"
    shown="${ref//\{app\}/$app}"
    # Nur einmal lesen: Fällt Vault danach aus, würde sonst ein leerer Wert gesetzt.
    value="$(vault_get "$ref" || true)"
    if [ -z "$value" ]; then
      warn "$s: nichts unter apps/$shown, übersprungen"
      continue
    fi
    if [ "$dry" = 1 ]; then echo "  (dry-run) $s aus apps/$shown"; continue; fi
    printf '%s' "$value" | gh secret set "$s" --repo "$repo"
    echo "  $s gesetzt (aus apps/$shown)"
  done
  mapfile -t var_names < <(prof variables 'keys | .[]')
  for v in "${var_names[@]}"; do
    val_ref="$(prof variables ".\"$v\"")"
    if [[ "$val_ref" == vault:* ]]; then
      ref="${val_ref#vault:}"
      shown="${ref//\{app\}/$app}"
      value="$(vault_get "$ref" || true)"
      [ -n "$value" ] || { warn "$v: nichts unter apps/$shown, übersprungen"; continue; }
    else
      value="$val_ref"
    fi
    echo "  Variable $v"
    run gh variable set "$v" --repo "$repo" --body "$value"
  done
fi

echo "Fertig: $repo"
