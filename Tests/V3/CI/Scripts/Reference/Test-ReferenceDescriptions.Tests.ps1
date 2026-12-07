# SPDX-License-Identifier: Apache-2.0

#Requires -Modules Pester

<#
.SYNOPSIS
    Test Pester per V3/CI/Scripts/Reference/Test-ReferenceDescriptions.ps1

.DESCRIPTION
    La verifica gira come in pipeline, in un processo separato, sul checkout finto della PR del repository dei
    moduli (Fixtures/ReferenceFixture.ps1): i moduli Terraform comuni e il Taskfile con un include. terraform-docs si
    scarica alla prima esecuzione (TERRAFORM_DOCS_PATH lo evita).
#>

BeforeAll {
    . "$PSScriptRoot/Fixtures/ReferenceFixture.ps1"
    $ScriptPath = Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Scripts/Reference/Test-ReferenceDescriptions.ps1"
    $previousToolsDirectory = $env:AGENT_TOOLSDIRECTORY
    if (-not $env:AGENT_TOOLSDIRECTORY) { $env:AGENT_TOOLSDIRECTORY = Join-Path ([IO.Path]::GetTempPath()) 'pester-reference-tools' }

    function Invoke-DescriptionsCheck([string]$Sources, [hashtable]$Environment = @{}) {
        $settings = @{
            GATE_MODE                   = 'enforce'
            DOCUMENT_LANGUAGE           = 'IT'
            REFERENCE_MODULES_DIRECTORY = 'infrastructure/Common/Modules'
            REFERENCE_TASKFILE          = 'infrastructure/Taskfile.yml'
        }
        foreach ($name in $Environment.Keys) { $settings[$name] = $Environment[$name] }
        $previous = @{}
        foreach ($name in $settings.Keys) {
            $previous[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $settings[$name])
        }
        try {
            $output = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -WorkingDirectory $Sources -File $ScriptPath 2>&1
            $lines = @($output | ForEach-Object { "$_" })
            return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $lines; Errors = @($lines | Where-Object { $_ -match '^##vso\[task\.logissue type=error\](.*)$' } | ForEach-Object { $Matches[1] }) }
        }
        finally {
            foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name]) }
        }
    }

    function Add-UndescribedVariable([string]$Sources) {
        Add-Content -LiteralPath (Join-Path $Sources 'infrastructure/Common/Modules/AppService/variables.tf') "`nvariable `"sku`" {`n  type = string`n}`n"
    }

    function Add-UndescribedTask([string]$Sources, [string]$Taskfile = 'infrastructure/Common/Taskfiles/quality.yml') {
        Add-Content -LiteralPath (Join-Path $Sources $Taskfile) "`n  terraform:quality-appservice:`n    cmds:`n      - pwsh -File quality.ps1`n"
    }
}

AfterAll {
    $env:AGENT_TOOLSDIRECTORY = $previousToolsDirectory
}

# Gli scenari del Bug 2415 «La documentazione apre Bug a posteriori e gira di notte: le verifiche vanno sulla PR» che
# riguardano la reference, con il testo dei criteri di accettazione: un It per ogni Allora e ogni E.
Describe 'Funzionalità: Le verifiche della documentazione stanno sulla PR' {

    Context 'Regola: Le descrizioni della reference si verificano sulla PR' {

        Context 'Scenario: Una PR con una variabile senza descrizione è bloccata' {
            BeforeAll {
                $Sources = New-ReferenceSources
                Add-UndescribedVariable $Sources
                $Result = Invoke-DescriptionsCheck $Sources
            }

            AfterAll { Remove-Item -Recurse -Force $Sources -ErrorAction SilentlyContinue }

            It 'Allora la verifica fallisce nominando la variabile e il modulo' {
                $Result.ExitCode | Should -Be 1 -Because ($Result.Output -join "`n")
                $Result.Errors | Should -Be @('infrastructure/Common/Modules: la variabile `sku` del modulo `AppService` senza descrizione')
            }
        }

        Context 'Scenario: Una PR con un task senza descrizione è bloccata' {
            BeforeAll {
                $Sources = New-ReferenceSources
                Add-UndescribedTask $Sources
                $Result = Invoke-DescriptionsCheck $Sources
            }

            AfterAll { Remove-Item -Recurse -Force $Sources -ErrorAction SilentlyContinue }

            It 'Allora la verifica fallisce nominando il task' {
                $Result.ExitCode | Should -Be 1 -Because ($Result.Output -join "`n")
                $Result.Errors | Should -Be @('infrastructure/Taskfile.yml: il task `terraform:quality-appservice` senza descrizione')
            }
        }

        Context 'Scenario: Una PR con tutte le voci descritte passa' {
            BeforeAll {
                $Sources = New-ReferenceSources
                $Result = Invoke-DescriptionsCheck $Sources
            }

            AfterAll { Remove-Item -Recurse -Force $Sources -ErrorAction SilentlyContinue }

            It 'Allora la verifica passa' {
                $Result.ExitCode | Should -Be 0 -Because ($Result.Output -join "`n")
                $Result.Errors | Should -BeNullOrEmpty
            }
        }
    }
}

Describe 'Test-ReferenceDescriptions' {
    BeforeEach { $Sources = New-ReferenceSources }

    AfterEach { Remove-Item -Recurse -Force $Sources -ErrorAction SilentlyContinue }

    It 'elenca ogni voce senza descrizione, gli output compresi, e ignora i task interni' {
        Add-UndescribedVariable $Sources
        Add-Content -LiteralPath (Join-Path $Sources 'infrastructure/Common/Modules/ServiceBus/outputs.tf') "`noutput `"name`" {`n  value = azurerm_servicebus_topic.this.name`n}`n"
        Add-Content -LiteralPath (Join-Path $Sources 'infrastructure/Taskfile.yml') "`n  _interno:`n    internal: true`n    cmds:`n      - pwsh -File interno.ps1`n"

        $result = Invoke-DescriptionsCheck $Sources

        $result.ExitCode | Should -Be 1
        $result.Errors | Should -Be @(
            'infrastructure/Common/Modules: la variabile `sku` del modulo `AppService` senza descrizione'
            'infrastructure/Common/Modules: l''output `name` del modulo `ServiceBus` senza descrizione'
        )
    }

    It 'in modalita'' warn segnala senza bloccare' {
        Add-UndescribedTask $Sources

        $result = Invoke-DescriptionsCheck $Sources @{ GATE_MODE = 'warn' }

        $result.ExitCode | Should -Be 0
        $result.Output | Should -Contain '##vso[task.logissue type=warning]infrastructure/Taskfile.yml: il task `terraform:quality-appservice` senza descrizione'
    }

    It 'in modalita'' off non legge le sorgenti' {
        $result = Invoke-DescriptionsCheck $Sources @{ GATE_MODE = 'off'; REFERENCE_MODULES_DIRECTORY = 'assente' }

        $result.ExitCode | Should -Be 0
        $result.Output | Should -Contain 'Verifica delle descrizioni della reference disattivata (mode: off)'
    }

    It 'verifica solo la sorgente indicata: il Taskfile senza moduli, i moduli senza Taskfile' {
        Add-UndescribedVariable $Sources
        Add-UndescribedTask $Sources

        (Invoke-DescriptionsCheck $Sources @{ REFERENCE_MODULES_DIRECTORY = '' }).Errors | Should -Be @('infrastructure/Taskfile.yml: il task `terraform:quality-appservice` senza descrizione')
        (Invoke-DescriptionsCheck $Sources @{ REFERENCE_TASKFILE = '$(taskfile)' }).Errors | Should -Be @('infrastructure/Common/Modules: la variabile `sku` del modulo `AppService` senza descrizione')
    }

    It 'senza sorgenti fallisce dicendo che cosa manca' {
        $result = Invoke-DescriptionsCheck $Sources @{ REFERENCE_MODULES_DIRECTORY = ''; REFERENCE_TASKFILE = '' }

        $result.ExitCode | Should -Be 1
        $result.Errors | Should -Be @('reference: nessuna sorgente da verificare (modulesDirectory, taskfile)')
    }

    It 'una sorgente che non si legge fa fallire la verifica e la nomina' {
        $result = Invoke-DescriptionsCheck $Sources @{ REFERENCE_MODULES_DIRECTORY = 'infrastructure/Assente' }

        $result.ExitCode | Should -Be 1
        $result.Errors | Should -Match '^reference: cartella dei moduli Terraform inesistente: infrastructure/Assente'
    }

    It 'nomina le voci con le etichette della lingua del documento' {
        Add-UndescribedTask $Sources

        (Invoke-DescriptionsCheck $Sources @{ DOCUMENT_LANGUAGE = 'EN' }).Errors | Should -Match 'the task `terraform:quality-appservice`'
    }
}
