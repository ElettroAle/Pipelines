# SPDX-License-Identifier: Apache-2.0

#Requires -Modules Pester

<#
.SYNOPSIS
    Test Pester dell'installazione npm condivisa dai template Angular (V3/CI/Common/Steps/npm-install.yaml).

.DESCRIPTION
    I test leggono il testo dei template: un progetto con il suo .npmrc si autentica al feed prima di npm ci, uno senza
    installa come prima. Il passo che cerca il .npmrc si esegue davvero, su una cartella con il file e su una senza.
#>

BeforeAll {
    $script:Root = Resolve-Path "$PSScriptRoot/../../../../.."

    function Get-TemplateText([string]$Path) {
        $file = Join-Path $Root $Path
        if (-not (Test-Path -LiteralPath $file)) { return '' }
        return [IO.File]::ReadAllText($file) -replace "`r`n", "`n"
    }

    $script:Install = Get-TemplateText 'V3/CI/Common/Steps/npm-install.yaml'

    function Invoke-NpmrcLookup([string]$Directory) {
        $body = [regex]::Match($Install, '(?ms)^  - powershell: \|\n(.*?)^    displayName:').Groups[1].Value
        $body | Should -Not -BeNullOrEmpty
        $script = $body.Replace('${{ parameters.workingDirectory }}', $Directory)
        return (& ([scriptblock]::Create($script)) 6>&1 | Out-String)
    }
}

Describe 'Installazione npm condivisa' {
    It 'Con il .npmrc nel progetto richiede l''autenticazione' {
        Set-Content -LiteralPath (Join-Path $TestDrive '.npmrc') -Value '@scope:registry=https://example.invalid/'
        Invoke-NpmrcLookup "$TestDrive" | Should -Match '##vso\[task\.setvariable variable=npmrcFound\]true'
    }

    It 'Senza .npmrc non la richiede' {
        $empty = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'senza')).FullName
        Invoke-NpmrcLookup $empty | Should -Match '##vso\[task\.setvariable variable=npmrcFound\]false'
    }

    It 'L''autenticazione dipende da quella ricerca e legge il .npmrc del progetto' {
        $task = [regex]::Match($Install, '(?ms)^  - task: npmAuthenticate@0\n.*?(?=^  - |\z)').Value
        $task | Should -Match "condition: and\(succeeded\(\), eq\(variables\['npmrcFound'\], 'true'\)\)"
        $task | Should -Match ([regex]::Escape("workingFile: '`${{ parameters.workingDirectory }}/.npmrc'"))
    }

    It 'Ricerca, autenticazione e npm ci sono in quest''ordine' {
        $Install | Should -Match '(?s)variable=npmrcFound.*npmAuthenticate@0.*script: npm ci'
    }
}

Describe 'Il template <_> installa con il passo condiviso' -ForEach @('angular-build', 'angular-publish', 'angular-quality') {
    BeforeAll { $text = Get-TemplateText "V3/CI/Common/Steps/$_.yaml" }

    It 'Referenzia npm-install.yaml dopo Node.js' {
        $text | Should -Match '(?s)UseNode@1.*template: \./npm-install\.yaml'
    }

    It 'Non esegue npm ci per conto proprio' {
        $text | Should -Not -Match 'script: npm ci'
    }
}
