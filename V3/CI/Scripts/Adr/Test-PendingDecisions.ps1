# SPDX-License-Identifier: Apache-2.0

# Verifica dei Task in attesa lasciati dalla registrazione delle decisioni (DecisionRegistration.ps1): un errore per
# ogni Task del file di attesa del checkout, con l'integrazione e i motivi, e il passo fallisce. Senza file, o con il
# file vuoto, il passo riesce.

. "$PSScriptRoot/DecisionRegistration.ps1"

try { $issues = @(Get-PendingDecisionIssues (Get-Setting $env:ADR_REGISTER_PENDING '.decisions-pending')) }
catch {
    Write-Host "##vso[task.logissue type=error]decisioni in attesa: $($_.Exception.Message)"
    exit 1
}

if (-not $issues) {
    Write-Host '##[section]Nessuna decisione in attesa'
    exit 0
}
$issues | ForEach-Object { Write-Host "##vso[task.logissue type=error]$_" }
exit 1
