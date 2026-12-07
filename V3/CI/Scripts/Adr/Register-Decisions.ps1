# SPDX-License-Identifier: Apache-2.0

# Registra nel corpus del checkout le decisioni dei Task arrivati nel ramo principale dei repository sorgente
# (DecisionRegistration.ps1). Una decisione che non puo' entrare fa fallire il passo con il Task e i motivi, cosi' la
# run non apre la PR; fallisce anche una configurazione sbagliata o un errore del repository o dell'API. In ogni caso
# la run successiva riprende dallo stesso punto di partenza.

. "$PSScriptRoot/DecisionRegistration.ps1"

try { $outcome = Invoke-DecisionRegistration (Get-RegistrationSettings) }
catch {
    Write-Host "##vso[task.logissue type=error]registrazione delle decisioni: $($_.Exception.Message)"
    exit 1
}

$outcome.Lines | ForEach-Object { Write-Host $_ }
if ($outcome.Status -eq 'rejected') {
    foreach ($rejected in $outcome.Rejected) {
        Write-Host "##vso[task.logissue type=error]Decisione del Task $($rejected.Task) non registrata ($($rejected.Integration)): $($rejected.Reasons -join '; ')"
    }
    exit 1
}
exit 0
