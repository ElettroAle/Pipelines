# SPDX-License-Identifier: Apache-2.0

# Registra nel corpus del checkout le decisioni dei Task arrivati nel ramo principale dei repository sorgente
# (DecisionRegistration.ps1). Una decisione che non puo' entrare resta in attesa nel checkout e il passo la segnala
# senza fallire: la run fallisce dopo la PR del documento, nella verifica delle attese (Test-PendingDecisions.ps1).
# Fallisce invece una configurazione sbagliata o un errore del repository o dell'API, e la run successiva riprende
# dallo stesso punto di partenza.

. "$PSScriptRoot/DecisionRegistration.ps1"

try { $outcome = Invoke-DecisionRegistration (Get-RegistrationSettings) }
catch {
    Write-Host "##vso[task.logissue type=error]registrazione delle decisioni: $($_.Exception.Message)"
    exit 1
}

$outcome.Lines | ForEach-Object { Write-Host $_ }
$outcome.Rejected | ForEach-Object { Write-Host "##vso[task.logissue type=warning]$(Get-PendingDecisionMessage $_)" }
exit 0
