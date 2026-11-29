# SPDX-License-Identifier: Apache-2.0

# Controllo di qualita' delle sorgenti del documento (DocumentSources.ps1): ogni file generato e' quello che la run ha
# scritto, con l'impronta registrata nel file delle sorgenti. Non rigenera nulla e non chiama nessun modello: un
# cambio dei passi integrato dopo l'apertura della PR non la respinge.

. "$PSScriptRoot/../Common/VerificationGate.ps1"
. "$PSScriptRoot/DocumentSources.ps1"

$settings = Get-DocumentSourcesSettings
Invoke-Verification {
    Get-DocumentSourcesIssues $settings | ForEach-Object { New-Issue 'sorgenti del documento' 'impronta' $_ }
} "File generati uguali alle impronte di $($settings.SourcesFile)" 'Verifica delle sorgenti del documento disattivata'
