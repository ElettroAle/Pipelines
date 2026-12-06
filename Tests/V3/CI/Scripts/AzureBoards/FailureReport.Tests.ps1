# SPDX-License-Identifier: Apache-2.0

#Requires -Modules Pester

<#
.SYNOPSIS
    Test Pester per V3/CI/Scripts/AzureBoards/FailureWorkItems.ps1, FailureReport.ps1 e Publish-FailureReport.ps1

.DESCRIPTION
    La board e' un endpoint locale con stato (Fixtures/BoardStub.ps1): i work item creati restano, una query WIQL li
    ritrova per tag e stato, una modifica ne cambia lo stato e i commenti, e la timeline della build e' quella che la
    prova scrive. Publish-FailureReport.ps1 gira come in pipeline, in un processo a parte, una volta per run.
#>

BeforeAll {
    . "$PSScriptRoot/Fixtures/BoardStub.ps1"
    . "$PSScriptRoot/../../../../../V3/CI/Scripts/AzureBoards/FailureReport.ps1"
    $script:EntryScript = Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Scripts/AzureBoards/Publish-FailureReport.ps1"
    $script:Template = Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Common/Steps/azureBoards-failure-report.yaml"
    $script:Board = Start-BoardStub
    $script:Pipeline = 'Document.Staging'

    function Invoke-Run([string]$JobStatus, [int]$BuildId = 900, [hashtable]$Overrides = @{}) {
        $variables = @{
            AGENT_JOBSTATUS = $JobStatus; BUILD_BUILDID = "$BuildId"; BUILD_DEFINITIONNAME = 'definizione'; FAILURE_PIPELINE_NAME = $Pipeline
            FAILURE_AREA_PATH = 'Progetto\Documento'; FAILURE_WORK_ITEM_TYPE = ''; FAILURE_CLOSED_STATE = ''
            SYSTEM_COLLECTIONURI = "$($Board.Endpoint)/organizzazione/"; SYSTEM_TEAMPROJECT = 'Progetto'; SYSTEM_ACCESSTOKEN = 'token'
        }
        foreach ($name in $Overrides.Keys) { $variables[$name] = $Overrides[$name] }
        $previous = @{}
        foreach ($name in $variables.Keys) { $previous[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $variables[$name]) }
        try {
            $output = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $EntryScript 2>&1
            return @{ ExitCode = $LASTEXITCODE; Output = (@($output | ForEach-Object { "$_" }) -join "`n") }
        }
        finally { foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name]) } }
    }

    function Set-FailedStep([string]$Step, [string]$Message) {
        Set-BoardTimeline $Board @(
            @{ Name = 'Checkout'; Result = 'succeeded'; Finish = '2026-11-20T10:00:00Z' }
            @{ Name = $Step; Result = 'failed'; Finish = '2026-11-20T10:05:00Z'; Errors = @($Message, 'secondo errore') }
            @{ Name = 'Failure report'; Result = 'failed'; Finish = '2026-11-20T10:06:00Z' }
        )
    }

    function Get-OpenBugs {
        return @(Get-BoardWorkItems $Board | Where-Object { $_.state -ne 'Closed' })
    }
}

AfterAll {
    Stop-BoardStub $Board
}

# Lo scenario del requisito 2231 «Un documento, una run, una PR» sui guasti che si ripetono, con il testo dei criteri
# di accettazione: un It per ogni Allora e ogni E (ADR-2237).
Describe 'Funzionalità: Un documento, una run, una PR' {

    Context 'Scenario: Un guasto che si ripete' {
        BeforeAll {
            Reset-BoardStub $Board
            Set-FailedStep 'Documentation updated with the change' 'aggiornamento della documentazione: richiesta 7f3a9c21 fallita alle 10:05:31 dopo 3 tentativi'
            $first = Invoke-Run 'Failed' 901
            Set-FailedStep 'Documentation updated with the change' 'aggiornamento della documentazione: richiesta 0b44e8d0 fallita alle 11:47:02 dopo 4 tentativi'
            $second = Invoke-Run 'Failed' 902
            $third = Invoke-Run 'Failed' 903
            $failing = @(Get-BoardWorkItems $Board)
            Set-BoardTimeline $Board @(@{ Name = 'Documentation updated with the change'; Result = 'succeeded'; Finish = '2026-11-21T10:00:00Z' })
            $success = Invoke-Run 'Succeeded' 904
            $after = @(Get-BoardWorkItems $Board)
        }

        It 'Allora sulla board esiste un solo Bug per quella causa, aggiornato a ogni run e non uno per run' {
            $first.ExitCode, $second.ExitCode, $third.ExitCode | Should -Be @(0, 0, 0)
            $failing.Count | Should -Be 1
            $failing[0].type | Should -Be 'Bug'
            $failing[0].title | Should -Be "${Pipeline}: Documentation updated with the change fallito"
            $failing[0].repro | Should -Match 'richiesta 7f3a9c21 fallita'
            $failing[0].repro | Should -Match ([regex]::Escape('_build/results?buildId=901'))
            $failing[0].area | Should -Be 'Progetto\Documento'
            @($failing[0].tags) | Should -Contain "failure-pipeline:$Pipeline"
            @($failing[0].comments).Count | Should -Be 2
            $failing[0].comments[0] | Should -Match ([regex]::Escape('buildId=902'))
            $failing[0].comments[1] | Should -Match ([regex]::Escape('buildId=903'))
            $second.Output | Should -Match 'work item 5001 aggiornato'
        }

        It 'E il Bug si chiude da solo alla prima run riuscita' {
            $success.ExitCode | Should -Be 0
            $after.Count | Should -Be 1
            $after[0].state | Should -Be 'Closed'
            @($after[0].comments)[-1] | Should -Match ([regex]::Escape('buildId=904'))
            $success.Output | Should -Match 'guasti chiusi: work item 5001'
        }
    }
}

Describe 'Publish-FailureReport.ps1 come in pipeline' {
    It 'una causa diversa apre un secondo Bug' {
        Reset-BoardStub $Board
        Set-FailedStep 'Documentation updated with the change' 'modello non disponibile'
        Invoke-Run 'Failed' | Out-Null
        Set-FailedStep 'Decisions of the work arrived in staging' 'registrazione delle decisioni: board non raggiungibile'
        $run = Invoke-Run 'Failed'

        $run.Output | Should -Match 'work item 5002 aperto'
        @(Get-OpenBugs).title | Should -Be @("${Pipeline}: Documentation updated with the change fallito", "${Pipeline}: Decisions of the work arrived in staging fallito")
    }

    It 'la run riuscita chiude solo i Bug della sua pipeline' {
        Reset-BoardStub $Board @(
            @{ id = 7001; type = 'Bug'; state = 'Active'; tags = @('failure:aaaaaaaaaaaa', "failure-pipeline:$Pipeline"); comments = @() }
            @{ id = 7002; type = 'Bug'; state = 'Active'; tags = @('failure:bbbbbbbbbbbb', 'failure-pipeline:Document'); comments = @() }
        )
        Invoke-Run 'SucceededWithIssues' | Out-Null
        (Get-BoardWorkItems $Board | Where-Object id -EQ 7001).state | Should -Be 'Closed'
        (Get-BoardWorkItems $Board | Where-Object id -EQ 7002).state | Should -Be 'Active'
    }

    It 'una run riuscita senza guasti aperti non cambia nulla' {
        Reset-BoardStub $Board
        $run = Invoke-Run 'Succeeded'
        $run.Output | Should -Match 'nessun guasto aperto'
        @(Get-BoardRequests $Board | Where-Object Method -EQ 'PATCH') | Should -BeNullOrEmpty
    }

    It 'un job annullato non chiama la board' {
        Reset-BoardStub $Board
        $run = Invoke-Run 'Canceled'
        $run.Output | Should -Match 'Job Canceled: nessun guasto da riportare'
        Get-BoardRequests $Board | Should -BeNullOrEmpty
    }

    It 'un errore della board non fa fallire il passo' {
        Reset-BoardStub $Board -Failing
        Set-FailedStep 'Documentation updated with the change' 'modello non disponibile'
        $run = Invoke-Run 'Failed'
        $run.ExitCode | Should -Be 0
        $run.Output | Should -Match 'type=warning\]guasto non riportato sulla board'
    }

    It 'un passo fallito senza errori scritti prende il suo nome come causa, e il tipo e lo stato sono parametri' {
        Reset-BoardStub $Board
        Set-BoardTimeline $Board @(@{ Name = 'Sources of the staging documentation'; Result = 'failed'; Finish = '2026-11-20T10:00:00Z' })
        Invoke-Run 'Failed' 905 @{ FAILURE_WORK_ITEM_TYPE = 'Issue'; FAILURE_CLOSED_STATE = 'Done' } | Out-Null
        $item = @(Get-BoardWorkItems $Board)[0]
        $item.type | Should -Be 'Issue'
        $item.repro | Should -Match 'Sources of the staging documentation fallito'
        Invoke-Run 'Succeeded' 906 @{ FAILURE_WORK_ITEM_TYPE = 'Issue'; FAILURE_CLOSED_STATE = 'Done' } | Out-Null
        @(Get-BoardWorkItems $Board)[0].state | Should -Be 'Done'
    }

    It 'un job fallito senza passi falliti nella timeline apre comunque il Bug del job' {
        Reset-BoardStub $Board
        Set-BoardTimeline $Board @()
        Invoke-Run 'Failed' | Out-Null
        @(Get-BoardWorkItems $Board)[0].title | Should -Be "${Pipeline}: job fallito"
    }
}

Describe 'Causa di un guasto' {
    It 'numeri, impronte, identificativi e orari non cambiano la causa' {
        $first = ConvertTo-FailureCause 'richiesta 7f3a9c21 fallita alle 10:05:31, build 3fa85f64-5717-4562-b3fc-2c963f66afa6'
        $second = ConvertTo-FailureCause 'richiesta 0b44e8d0 fallita alle 11:47:02, build 1b2c3d4e-0000-4000-8000-000000000001'
        $first | Should -Be $second
        ConvertTo-FailureCause 'modello non disponibile' | Should -Not -Be (ConvertTo-FailureCause 'board non disponibile')
    }

    It 'la causa resta corta e senza spazi ripetuti' {
        (ConvertTo-FailureCause ('parola   ' * 100)).Length | Should -Be 200
    }

    It 'il tag della causa e'' stabile e corto' {
        Get-FailureTag 'chiave' | Should -Be (Get-FailureTag 'chiave')
        Get-FailureTag 'chiave' | Should -Match '^failure:[0-9a-f]{12}$'
        Get-FailureTag 'chiave' | Should -Not -Be (Get-FailureTag 'altra chiave')
    }

    It 'il primo passo fallito e'' quello che finisce prima, e il suo primo errore' {
        $timeline = [pscustomobject]@{ records = @(
                [pscustomobject]@{ type = 'Task'; name = 'Dopo'; result = 'failed'; order = 1; finishTime = '2026-11-20T10:09:00Z'; issues = @() }
                [pscustomobject]@{ type = 'Job'; name = 'Job'; result = 'failed'; order = 2; finishTime = '2026-11-20T10:01:00Z'; issues = @() }
                [pscustomobject]@{ type = 'Task'; name = 'Prima'; result = 'failed'; order = 3; finishTime = '2026-11-20T10:02:00Z'; issues = @([pscustomobject]@{ type = 'warning'; message = 'avviso' }, [pscustomobject]@{ type = 'error'; message = 'errore' }) }
            )
        }
        $failure = Get-FirstFailure $timeline
        $failure.Step | Should -Be 'Prima'
        $failure.Message | Should -Be 'errore'
        Get-FirstFailure ([pscustomobject]@{ records = @() }) | Should -BeNullOrEmpty
    }

    It 'senza build la timeline non si legge' {
        { Get-BuildTimeline @{ BuildId = ''; Board = @{} } } | Should -Throw '*BUILD_BUILDID*'
    }

    It 'una variabile della pipeline non definita vale il default' {
        Get-FailureSetting '$(areaPath)' 'default' | Should -Be 'default'
        (New-FailureBoard '' '$(areaPath)' '').ClosedState | Should -Be 'Closed'
    }
}

Describe 'Work item per causa con un titolo del flusso precedente (ADR-2237)' {
    BeforeAll {
        function New-TestBoard {
            $settings = New-FailureBoard
            $settings.CollectionUri = "$($Board.Endpoint)/organizzazione"
            $settings.Project = 'Progetto'
            $settings.AccessToken = 'token'
            return $settings
        }
    }

    It 'un work item aperto senza il tag ma con il titolo del flusso precedente riceve il commento, non un doppione' {
        Reset-BoardStub $Board @(@{ id = 2224; type = 'Bug'; state = 'New'; title = 'Decisione del Task 2194 non registrata in staging: decisione non in Markdown'; tags = @(); comments = @() })
        $published = Publish-FailureWorkItem (New-TestBoard) 'decision-rejected:2194' 'Decisione del Task 2194 non registrata: decisione non in Markdown' '<p>di nuovo</p>' -LegacyTitle 'Decisione del Task 2194 non registrata'
        $published.Id | Should -Be 2224
        $published.Created | Should -BeFalse
        $items = @(Get-BoardWorkItems $Board)
        $items.Count | Should -Be 1
        @($items[0].comments) | Should -Be @('<p>di nuovo</p>')
    }

    It 'il titolo di un altro Task non conta come la stessa causa' {
        Reset-BoardStub $Board @(@{ id = 2225; type = 'Bug'; state = 'New'; title = 'Decisione del Task 21945 non registrata in staging: decisione non in Markdown'; tags = @(); comments = @() })
        $published = Publish-FailureWorkItem (New-TestBoard) 'decision-rejected:2194' 'Decisione del Task 2194 non registrata: decisione non in Markdown' '<p>nuovo</p>' -LegacyTitle 'Decisione del Task 2194 non registrata'
        $published.Created | Should -BeTrue
        @((Get-BoardWorkItems $Board | Where-Object id -EQ $published.Id).tags) | Should -Contain 'decision-rejected:2194'
    }

    It 'la causa risolta chiude anche il work item del flusso precedente' {
        Reset-BoardStub $Board @(@{ id = 2226; type = 'Bug'; state = 'New'; title = 'Decisione del Task 2194 non registrata in main: motivo'; tags = @(); comments = @() })
        $closed = @(Close-FailureWorkItems (New-TestBoard) 'decision-rejected:2194' '<p>registrata</p>' -LegacyTitle 'Decisione del Task 2194 non registrata')
        $closed | Should -Be @(2226)
        (Get-BoardWorkItems $Board)[0].state | Should -Be 'Closed'
    }
}

Describe 'Work item aperti di cause in coda, ritrovati dal titolo (ADR-2398)' {
    BeforeAll {
        function New-QueueBoard {
            $settings = New-FailureBoard
            $settings.CollectionUri = "$($Board.Endpoint)/organizzazione"
            $settings.Project = 'Progetto'
            $settings.AccessToken = 'token'
            return $settings
        }
    }

    It 'restituisce id e titolo dei soli work item aperti del tipo il cui titolo contiene il testo, con o senza tag' {
        Reset-BoardStub $Board @(
            @{ id = 3003; type = 'Bug'; state = 'New'; title = 'Decisione del Task 12 non registrata: motivo'; tags = @('decision-rejected:12'); comments = @() }
            @{ id = 3001; type = 'Bug'; state = 'Active'; title = 'Decisione del Task 11 non registrata in main: motivo'; tags = @(); comments = @() }
            @{ id = 3002; type = 'Bug'; state = 'Closed'; title = 'Decisione del Task 13 non registrata: motivo'; tags = @(); comments = @() }
            @{ id = 3004; type = 'Bug'; state = 'Removed'; title = 'Decisione del Task 14 non registrata: motivo'; tags = @(); comments = @() }
            @{ id = 3005; type = 'Issue'; state = 'New'; title = 'Decisione del Task 15 non registrata: motivo'; tags = @(); comments = @() }
            @{ id = 3006; type = 'Bug'; state = 'New'; title = 'Un altro guasto'; tags = @(); comments = @() }
        )

        $found = @(Find-OpenFailureWorkItemsByTitle (New-QueueBoard) 'Decisione del Task')

        $found.Id | Should -Be @(3001, 3003)
        $found.Title | Should -Be @('Decisione del Task 11 non registrata in main: motivo', 'Decisione del Task 12 non registrata: motivo')
    }

    It 'legge i titoli a blocchi di 200 work item' {
        Reset-BoardStub $Board @(1..201 | ForEach-Object { @{ id = 4000 + $_; type = 'Bug'; state = 'New'; title = "Decisione del Task $_ non registrata: motivo"; tags = @(); comments = @() } })

        $found = @(Find-OpenFailureWorkItemsByTitle (New-QueueBoard) 'Decisione del Task')

        $found.Count | Should -Be 201
        @(Get-BoardRequests $Board | Where-Object { $_.Method -eq 'GET' -and $_.Path -like '*/wit/workitems' }).Count | Should -Be 2
    }

    It 'senza work item aperti non legge alcun titolo' {
        Reset-BoardStub $Board

        @(Find-OpenFailureWorkItemsByTitle (New-QueueBoard) 'Decisione del Task') | Should -BeNullOrEmpty
        @(Get-BoardRequests $Board | Where-Object Method -EQ 'GET') | Should -BeNullOrEmpty
    }

    It 'cambia il titolo del work item con un commento, e il titolo resta nel limite' {
        Reset-BoardStub $Board @(@{ id = 3010; type = 'Bug'; state = 'New'; title = 'Decisione del Task 20 non registrata: vecchio motivo'; tags = @(); comments = @() })

        Set-FailureWorkItemTitle (New-QueueBoard) 3010 ('Decisione del Task 20 non registrata: ' + ('nuovo motivo ' * 30)) '<p>nuovi motivi</p>'

        $item = @(Get-BoardWorkItems $Board)[0]
        $item.title | Should -BeLike 'Decisione del Task 20 non registrata: nuovo motivo*'
        $item.title.Length | Should -Be 255
        @($item.comments) | Should -Be @('<p>nuovi motivi</p>')
        $item.state | Should -Be 'New'
    }
}

Describe 'azureBoards-failure-report.yaml (ADR-2237)' {
    BeforeAll { $script:Text = [IO.File]::ReadAllText($Template) -replace "`r`n", "`n" }

    It 'gira sempre in fondo al job, anche dopo un passo fallito' {
        $Text | Should -Match '(?m)^    condition: always\(\)$'
    }

    It 'passa allo script lo stato del job, la pipeline, l''Area Path, il tipo e lo stato di chiusura' {
        foreach ($variable in 'AGENT_JOBSTATUS: \$\(Agent\.JobStatus\)', 'FAILURE_PIPELINE_NAME: \$\{\{ parameters\.pipelineName \}\}', 'FAILURE_AREA_PATH', 'FAILURE_WORK_ITEM_TYPE', 'FAILURE_CLOSED_STATE', 'SYSTEM_ACCESSTOKEN') {
            $Text | Should -Match "(?m)^      $variable"
        }
    }
}
