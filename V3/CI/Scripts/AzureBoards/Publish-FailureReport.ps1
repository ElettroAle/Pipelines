# SPDX-License-Identifier: Apache-2.0

# In fondo al job: con il job fallito apre o aggiorna il work item della causa, con il job riuscito chiude quelli
# della pipeline (FailureReport.ps1). Il passo non fa mai fallire la run: un errore della board e' un avviso.

. "$PSScriptRoot/FailureReport.ps1"

try { Write-Host (Invoke-FailureReport (Get-FailureReportSettings)) }
catch { Write-Host "##vso[task.logissue type=warning]guasto non riportato sulla board: $($_.Exception.Message)" }
exit 0
