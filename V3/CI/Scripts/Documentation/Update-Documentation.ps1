# SPDX-License-Identifier: Apache-2.0

# Aggiorna la documentazione del checkout con il cambiamento rispetto al ramo di base (DocumentationUpdate.ps1).
# Un aggiornamento respinto a ogni stesura e un modello non disponibile fermano il passo: la run non apre la PR con il
# testo vecchio, e la run successiva riprende lo stesso cambiamento. Ferma il passo anche una configurazione sbagliata
# o un errore del repository.

. "$PSScriptRoot/DocumentationUpdate.ps1"

try { $outcome = Invoke-DocumentationUpdate (Get-UpdateSettings) }
catch {
    Write-Host "##vso[task.logissue type=error]aggiornamento della documentazione: $($_.Exception.Message)"
    exit 1
}

if ($outcome.Status -in 'unavailable', 'rejected') {
    Write-Host "##vso[task.logissue type=error]$($outcome.Message)"
    exit 1
}
Write-Host "##[section]$($outcome.Message)"
exit 0
