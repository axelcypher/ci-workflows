# shellcheck shell=bash
# Einmal vor allen Tests: fehlt ein Werkzeug, sagt das eine klare Meldung statt vieler roter Tests.
setup_suite() {
  local tool
  for tool in git jq node yq; do
    command -v "$tool" > /dev/null || { echo "$tool fehlt" >&2; return 1; }
  done
  yq --version | grep -q mikefarah || { echo "yq ist nicht yq v4 von mikefarah (wie auf den GitHub-Runnern)" >&2; return 1; }
}
