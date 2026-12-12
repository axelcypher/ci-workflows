# ci-workflows

Zentrale, wiederverwendbare GitHub-Actions-Workflows für alle Repos von axelcypher, je Funktionsgruppe einer. Dazu das Bootstrap-Skript, das ein Repo nach dem Standard seiner Gruppe einrichtet, und der Drift-Wächter.

Regeln und Standards: Obsidian-Vault, `homelab-docs/docs/apps/GitHub-Repos nach Gruppen.md`. Dieses Repo setzt sie um; ändert sich dort etwas, wird es hier nachgezogen und umgekehrt.

## Workflows

| Workflow | Gruppe | Template |
| --- | --- | --- |
| `container.yml` | Container-Dienste: Image nach GHCR, Deploy-PR in gitops-homelab bzw. gitops-gameserver beim Release | template-container |
| `ha-addon.yml` | HA-Add-ons: addon-linter, Multi-Arch-Image, Version in `config.yaml`, Release | template-ha-addon |
| `tauri.yml` | Desktop-Apps (Tauri): Build je Plattform, signiertes Release mit Updater-Datei | template-tauri |
| `android.yml` | Android-Apps: Lint, Tests, signierte APK und AAB | template-android |
| `obsidian-plugin.yml` | Obsidian-Plugins: Versions-Check, Pre-Release `dev`, Release mit `main.js`, `manifest.json`, `styles.css` | template-obsidian-plugin |
| `wow-addon.yml` | WoW-Addons: luacheck, TOC-Check, BigWigs-Packager | template-wow-addon |
| `doku.yml` | Doku und Vault: `validate-vault.mjs` | template-doku |
| `drift.yml` | Drift-Wächter, wöchentlich aus einem privaten Repo | – |

Keine zentralen Workflows und keine Templates: GitOps (Tobias 03.12.), Forks und Spiegel, Anki-Addons (nur Topics). Native Windows-Apps (Latinum) bauen noch mit eigenen Workflows, veröffentlichen aber über den gemeinsamen Baustein `github-release` (siehe „Release-Text“); Browser-Erweiterungen, wenn ihr Standard steht.

## Ablauf für alle Gruppen

| Ereignis | Was passiert |
| --- | --- |
| PR gegen `dev` oder `main` | Prüfungen: Lint, Tests, Build ohne Veröffentlichung |
| Push auf `dev` | Prüfungen und Testbuild (Image `:dev` und `:sha-<kurz>`, App als Artefakt) |
| Push auf `main` | nur Prüfungen |
| Tag `v*` auf `main` | Release; bei Container-Diensten danach der Deploy-PR |

Obsidian-Plugins nehmen auch Tags ohne `v` an (Obsidian erwartet als Release-Tag die Version aus `manifest.json`).

**Release ohne Tag von Hand (`release-on-main`, in `container.yml`, `obsidian-plugin.yml` und `android.yml`):** Ein Push auf den Default-Branch mit einer Version, für die es noch keinen Tag gibt, wirkt wie der Tag: Image bzw. Release-Dateien, Deploy-PR, danach legt der Workflow Tag und GitHub-Release an. Die Version kommt aus `package.json`, `VERSION` oder `version-command` (Obsidian: `manifest.json`, Android: nur `VERSION`, dort ist `0.0.0` noch kein Release; den Text des Android-Release liefert der Abschnitt `## [X.Y.Z]` aus `CHANGELOG.md`, siehe „Release-Text“). Weil der Tag mit dem `GITHUB_TOKEN` entsteht, startet er keinen weiteren Lauf; gebaut wird im Lauf des Pushs auf `main`. Mit `release-on-main` setzt niemand den Tag von Hand, und der Aufrufer bricht Läufe auf `main` nicht ab (`cancel-in-progress: ${{ github.ref != 'refs/heads/main' }}`), sonst landet das Release auf dem nächsten Commit. Ablauf wie bei Latinum: `main` bekommt nur PRs aus `dev`, der Merge mit erhöhter Version ist das Release. Der Aufrufer braucht dafür `permissions: contents: write`.

**Container-Dienste (`container.yml`):** Der Prüfbefehl bekommt seine Werkzeuge über `node-version` (auch `file:.nvmrc`), `python-version` und `go-version` (auch `file:go.mod`). `smoke-command` startet das gebaute Image (Variable `IMAGE`) im Testbuild und vor jedem Push. Den Deploy-PR öffnet die GitHub App `axelcypher-homelab-deploy` (Secrets `DEPLOY_APP_ID`, `DEPLOY_APP_PRIVATE_KEY` aus Vault `extern/github/deploy-app`, setzt das Bootstrap; Token je Lauf mit `actions/create-github-app-token`). Er setzt das Release-Tag in einer Datei (`deploy-file`, `deploy-kind`, `deploy-key`) oder in mehreren (`deploy-targets`, je Zeile `<datei> <yaml|env> <schlüssel>`, z. B. k3s-`values.yaml` und Docker-`prod.env`). Ein Repo mit mehreren Images ruft `container.yml` je Image parallel auf; nur ein Aufruf legt das Release an und öffnet den Deploy-PR, die anderen setzen `create-release: false` und kein `deploy-repo`. Weil der Workflow einen Release-Job enthält, gibt jeder Aufrufer `contents: write` und `packages: write`.

## Release-Text: CHANGELOG.md, Baustein `github-release`

Jedes Release bekommt seinen Text aus dem Abschnitt `## [X.Y.Z]` in `CHANGELOG.md`, in allen Repos gleich (Tobias 12.12.). Keine von GitHub erzeugten PR-Listen, keine eigenen Release-Dateien je Repo.

- **Format:** [Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/), auf Englisch. Oben `## [Unreleased]`, je Release `## [X.Y.Z] - YYYY-MM-DD`, darunter nur die Abschnitte `### Added`, `### Changed`, `### Deprecated`, `### Removed`, `### Fixed`, `### Security` in dieser Reihenfolge, Einträge als `- …`.
- **Baustein:** `.github/actions/github-release` (Composite Action) legt das Release an oder vervollständigt es: Text aus dem Abschnitt (fehlt er oder ist er leer, bricht der Schritt vor dem Veröffentlichen ab), Tag auf dem Commit des Laufs (im Tag-Lauf `--verify-tag`), `-` in der Version = Vorabversion, ein zweiter Lauf ergänzt nur fehlende Dateien, ein hängender Entwurf wird abgeschlossen. `android.yml` nutzt ihn, die Windows-Apps rufen ihn in ihrem Release-Job auf:

```yaml
- uses: axelcypher/ci-workflows/.github/actions/github-release@v1
  with:
    tag: v${{ env.VERSION }}
    files: |
      dist/*.msi
      dist/SHA256SUMS.txt
```

  Eingaben: `tag` (Pflicht), `files` (eine Datei oder ein Glob je Zeile, leer = ohne Dateien), `changelog` (Standard `CHANGELOG.md`), `title` (Standard der Tag), `append` (Markdown unter dem Abschnitt), `target` (Standard `github.sha`), `token` (Standard `github.token`, braucht `contents: write`). Läuft mit `bash`, also auch auf Windows-Runnern.
- **Prüfen vor dem Release:** `bash release.sh notes X.Y.Z CHANGELOG.md` aus dem Ordner des Bausteins gibt den Abschnitt aus oder bricht ab.

## Einbinden

Jedes Repo hat eine kurze `.github/workflows/ci.yml` (aus dem Template), die den Workflow seiner Gruppe aufruft:

```yaml
jobs:
  ci:
    if: ${{ !startsWith(github.event.repository.name, 'template-') }}
    uses: axelcypher/ci-workflows/.github/workflows/container.yml@v1
    with:
      runs-on: ${{ … Runner-Ausdruck aus dem Template … }}
    secrets: inherit
```

- **Version:** `@v1` ist ein beweglicher Tag auf dem letzten kompatiblen Stand. Brechende Änderungen bekommen `v2`; die Repos ziehen dann bewusst nach. Verschoben wird `v1` nur nach Tobias' Freigabe mit dem genauen Commit, über den Workflow `tag-v1.yml` (von Hand auf `main` starten, Eingabe `commit` = aktueller Stand von `main`, sonst bricht er ab).
- **Runner:** öffentliche Repos immer GitHub-hosted. Private Repos nach der Variable `RUNNER_PROFIL`: `homelab` = Docker-Runner auf vm-docker-01/-02 (`["self-hosted","homelab"]`), `switch` = Schalter `CI_RUNNER` (`helen` → `helen-linux`, sonst GitHub-hosted). Der Ausdruck steht fertig im Template.
- **concurrency** setzt der Aufrufer (je Workflow und Ref, `cancel-in-progress: true`; mit `release-on-main` `cancel-in-progress: ${{ github.ref != 'refs/heads/main' }}`).
- **Template-Schutz:** In Repos, deren Name mit `template-` beginnt, läuft die CI nicht.

## Android: Spiegel, Locale, SDK

`android.yml` legt in beiden Jobs ein Gradle-Init-Skript an, das Maven Central (`repo.maven.apache.org`,
`repo1.maven.org`) auf Googles Spiegel `maven-central.storage-download.googleapis.com` umlenkt, weil Maven Central
GitHub-Runnern oft mit 429 antwortet (wie im Image der helen-Runner). Fehlt dem Spiegel eine Datei, fragt Gradle danach
Maven Central selbst (Repository am Ende der Settings-Repositorys). Steht `mavenCentral()` in `pluginManagement` vor
`gradlePluginPortal()` (wie in der Vorlage), kommen auch Plugin-Dateien vom Spiegel. Der letzte Schritt jedes Jobs
löscht das Skript wieder. Die Jobs laufen mit `LANG`/`LC_ALL` = `C.UTF-8`. Fehlt dem Runner das Android-SDK (kein
Ordner unter `ANDROID_HOME`, etwa `helen-linux`), richtet `android-actions/setup-android` es ein (ohne Cache, die
Runner dort sind ephemeral; die Action nimmt dabei die SDK-Lizenzen an); GitHub-hosted Runner bringen es mit.

## Versionscode bei Android und Tauri

`github.run_number` zählt je Workflow-Datei von vorn. Apps, deren Updater den Versionscode vergleicht (bisher
`run_number` des alten Workflows), bekommen beim Umstieg `version-code-offset` = letzte `run_number` des alten
Workflows und `version-code-env` = Name der Variablen, die der Build liest (z. B. `CLOSEBY_VERSION_CODE`).
Beide Workflows setzen daraus `CI_VERSION_CODE` und die genannte Variable auf `run_number + Versatz`.

## Bootstrap

`bootstrap/bootstrap.sh <owner/repo> --group <gruppe> --thema <thema-…>` richtet ein Repo ein: Topics `typ-`/`thema-`, Branch `dev`, Branch-Schutz, Merge-Einstellungen, `RUNNER_PROFIL` und die Secrets der Gruppe aus dem Vault (Mount `apps`, Zuordnung in `bootstrap/profiles.yaml`). Secret-Werte gehen per Pipe an `gh secret set` und erscheinen nie in der Ausgabe; fehlt ein Wert im Vault, wird das Secret mit Warnung übersprungen. `--dry-run` zeigt nur, was passieren würde.

Secrets lassen sich nicht in einem Template ablegen: GitHub kopiert beim Erzeugen aus einem Template nur Dateien. Deshalb setzt sie das Bootstrap.

## Drift-Wächter

`drift.yml` ruft `drift/drift.sh` auf und prüft wöchentlich jedes aktive Repo: ein `typ-` und ein `thema-`Topic, Branch `dev`, Aufruf des Gruppen-Workflows mit `concurrency`, keine eigenen Runner in öffentlichen Repos, Secrets der Gruppe vorhanden und keine alten Secret-Namen. Der Bericht landet als Issue „Drift-Bericht“ im aufrufenden privaten Repo (ci-drift); ohne Befunde wird das Issue geschlossen. Lesezugriff über eine eigene kleine GitHub App (Secrets `DRIFT_APP_ID`, `DRIFT_APP_PRIVATE_KEY` aus Vault `extern/github/drift-app`, nur Read-only-Rechte, auf allen Repos installiert); der Workflow holt je Lauf einen Token mit `actions/create-github-app-token`. Kein PAT.

## Designschema

Templates verweisen auf das gemeinsame Designschema ihrer Gruppe (Gruppenseite, Abschnitt Designschema): Latinum nach tessera, die ophir-Apps nach ophir-cards, WoW Retail grau/gold und Forever bronze, Browser-Erweiterungen ein gemeinsames Design.
