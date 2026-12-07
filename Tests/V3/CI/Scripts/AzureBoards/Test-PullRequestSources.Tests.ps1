#Requires -Modules Pester

<#
.SYNOPSIS
    Test Pester per V3/CI/Scripts/AzureBoards/Test-PullRequestSources.ps1 e PullRequestSources.ps1

.DESCRIPTION
    Ogni test descrive una board locale (../Adr/Fixtures/AzureDevOpsStub.ps1) con la PR, i work item che
    collega e i loro padri, e il corpus delle decisioni in main del repository che lo porta. La verifica gira come
    in pipeline, con il numero della PR nell'ambiente. Una decisione in HTML passa da pandoc vero: PANDOC_PATH
    evita lo scaricamento.
#>

BeforeAll {
    . "$PSScriptRoot/../Adr/Fixtures/AzureDevOpsStub.ps1"
    $script:EntryScript = Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Scripts/AzureBoards/Test-PullRequestSources.ps1"
    . (Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Scripts/AzureBoards/PullRequestSources.ps1")
    $script:Stub = Start-AzureDevOpsStub
    $script:Project = 'Progetto'
    $script:Repository = 'Negozio.Api'
    $script:DecisionsRepository = 'Decisioni'
    $script:MadrSections = @('Contesto e problema', 'Fattori decisionali', 'Opzioni considerate', 'Esito della decisione')

    function New-Adr([string[]]$Sections = $MadrSections, [string]$Extra = '') {
        $body = @('# Una scelta', '') + @($Sections | ForEach-Object { "## $_"; ''; 'Testo.'; '' })
        return ($body -join "`n") + $Extra
    }

    function New-HtmlAdr([string[]]$Sections = $MadrSections) {
        $body = @($Sections | ForEach-Object { "<h2>$_</h2><p>Testo&nbsp;del <span style=""color:red"">Task</span>.</p>" }) -join ''
        return "<div><h1>Una <b>scelta</b></h1>$body</div>"
    }

    function New-Item-Route([int]$Id, [string]$Type, [hashtable]$Fields = @{}, [int]$Parent = 0, [string]$Format = '') {
        $all = @{ 'System.WorkItemType' = $Type; 'System.Title' = "$Type $Id" }
        foreach ($name in $Fields.Keys) { $all[$name] = $Fields[$name] }
        $body = @{ id = $Id; fields = $all }
        if ($Format) { $body.multilineFieldsFormat = @{ 'System.Description' = $Format } }
        if ($Parent) {
            $body.relations = @(
                @{ rel = 'System.LinkTypes.Related'; url = "http://board/_apis/wit/workItems/9999" }
                @{ rel = 'System.LinkTypes.Hierarchy-Reverse'; url = "http://board/_apis/wit/workItems/$Parent" }
            )
        }
        return @{ status = 200; body = $body }
    }

    # Items: @{ <id> = @{ Type; Fields; Parent; Format } }
    # Decision: il testo della decisione che il repository delle decisioni restituisce in main; senza, nessuna decisione.
    function Set-Board([int[]]$Linked, [hashtable]$Items, [int]$PullRequest = 1300, [string]$Decision = '') {
        $routes = @{
            "GET /$Project/_apis/git/pullrequests/$PullRequest" = @{ status = 200; body = @{ pullRequestId = $PullRequest; repository = @{ id = 'repo-guid'; name = $Repository } } }
            "GET /$Project/_apis/git/repositories/repo-guid/pullRequests/$PullRequest/workitems" = @{ status = 200; body = @{ value = @($Linked | ForEach-Object { @{ id = "$_" } }) } }
        }
        foreach ($id in $Items.Keys) {
            $item = $Items[$id]
            $fields = if ($item.Fields) { $item.Fields } else { @{} }
            $routes["GET /$Project/_apis/wit/workitems/$id"] = New-Item-Route $id $item.Type $fields ([int]$item.Parent) "$($item.Format)"
        }
        if ($Decision) { $routes["GET /$Project/_apis/git/repositories/$DecisionsRepository/items"] = @{ status = 200; body = @{ content = $Decision } } }
        Set-AzureDevOpsRoutes $Stub $routes
    }

    function Requirement([string]$Criteria = '<pre>Funzionalità: una</pre>') { return @{ Type = 'Requirement'; Fields = @{ 'Microsoft.VSTS.Common.AcceptanceCriteria' = $Criteria } } }
    function Bug([string]$Steps = '<p>Si apre la pagina.</p>') { return @{ Type = 'Bug'; Fields = @{ 'Microsoft.VSTS.TCM.ReproSteps' = $Steps } } }
    function Task([int]$Parent, [string]$Description = (New-Adr), [string]$Format = 'markdown') { return @{ Type = 'Task'; Parent = $Parent; Format = $Format; Fields = @{ 'System.Description' = $Description } } }

    function Set-SourcesEnvironment([string]$PullRequest = '1300', [string]$Mode = 'enforce', [string]$Decisions = '') {
        $env:PULL_REQUEST_ID = $PullRequest
        $env:GATE_MODE = $Mode
        $env:SYSTEM_COLLECTIONURI = "$($Stub.Endpoint)/"
        $env:SYSTEM_TEAMPROJECT = $Project
        $env:SYSTEM_ACCESSTOKEN = 'token'
        $env:DECISIONS_REPOSITORY = $Decisions
        $env:DECISIONS_DIRECTORY = ''
    }

    function Invoke-Verification {
        $output = & pwsh -NoProfile -NonInteractive -File $EntryScript 2>&1
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = @($output | ForEach-Object { "$_" }) }
    }

    function Get-Errors($Result) {
        return @($Result.Output | Where-Object { $_ -match '^##vso\[task\.logissue type=error\](.*)$' } | ForEach-Object { $Matches[1] })
    }
}

AfterAll {
    Stop-AzureDevOpsStub $Stub
    'PULL_REQUEST_ID', 'GATE_MODE', 'SYSTEM_COLLECTIONURI', 'SYSTEM_TEAMPROJECT', 'SYSTEM_ACCESSTOKEN', 'DOCUMENT_LANGUAGE', 'DECISIONS_REPOSITORY', 'DECISIONS_DIRECTORY' | ForEach-Object { Remove-Item "env:$_" -ErrorAction SilentlyContinue }
}

# Gli scenari del Bug 2415 «La documentazione apre Bug a posteriori e gira di notte: le verifiche vanno sulla PR» che
# riguardano la verifica delle fonti della PR, con il testo dei criteri di accettazione: un It per ogni Allora e ogni E.
# Gli scenari della registrazione sono in ../Adr/Register-Decisions.Tests.ps1.
Describe 'Funzionalità: Le verifiche della documentazione stanno sulla PR' {
    BeforeEach { Set-SourcesEnvironment }

    Context 'Regola: La decisione di un Task si verifica con una sola funzione, sulla PR e nella registrazione' {

        Context 'Scenario: Una PR con la decisione in HTML conforme al MADR passa' {
            BeforeAll {
                Set-SourcesEnvironment
                Set-Board @(1600) @{ 1600 = (Task 1500 (New-HtmlAdr) 'html'); 1500 = (Requirement) }
                $script:Result = Invoke-Verification
            }

            It 'Allora la verifica passa' {
                $Result.ExitCode | Should -Be 0 -Because ($Result.Output -join "`n")
                Get-Errors $Result | Should -BeNullOrEmpty
            }
        }

        Context 'Scenario: Una PR con la decisione in Markdown conforme al MADR passa' {
            BeforeAll {
                Set-SourcesEnvironment
                Set-Board @(1600) @{ 1600 = (Task 1500 (New-Adr)); 1500 = (Requirement) }
                $script:Result = Invoke-Verification
            }

            It 'Allora la verifica passa' {
                $Result.ExitCode | Should -Be 0 -Because ($Result.Output -join "`n")
                Get-Errors $Result | Should -BeNullOrEmpty
            }
        }

        Context 'Scenario: Una PR con la decisione senza una sezione obbligatoria è bloccata' {
            BeforeAll {
                Set-SourcesEnvironment
                Set-Board @(1600) @{ 1600 = (Task 1500 (New-Adr @('Contesto e problema', 'Opzioni considerate', 'Esito della decisione'))); 1500 = (Requirement) }
                $script:Result = Invoke-Verification
            }

            It 'Allora la verifica fallisce con «Task N: sezione mancante ''Fattori decisionali''»' {
                $Result.ExitCode | Should -Be 1
                Get-Errors $Result | Should -Be @("Task 1600: sezione mancante 'Fattori decisionali'")
            }
        }

        Context 'Scenario: Una PR con le sezioni fuori ordine è bloccata' {
            BeforeAll {
                Set-SourcesEnvironment
                Set-Board @(1600) @{ 1600 = (Task 1500 (New-Adr @('Contesto e problema', 'Opzioni considerate', 'Fattori decisionali', 'Esito della decisione'))); 1500 = (Requirement) }
                $script:Result = Invoke-Verification
            }

            It 'Allora la verifica fallisce e nomina le sezioni fuori ordine' {
                $Result.ExitCode | Should -Be 1
                Get-Errors $Result | Should -Be @("Task 1600: sezioni fuori ordine: 'Opzioni considerate' prima di 'Fattori decisionali'")
            }
        }

        Context 'Scenario: Una PR con il Task senza decisione è bloccata' {
            BeforeAll {
                Set-SourcesEnvironment
                Set-Board @(1600) @{ 1600 = (Task 1500 '<div><br></div>' 'html'); 1500 = (Requirement) }
                $script:Result = Invoke-Verification
            }

            It 'Allora la verifica fallisce con «Task N: decisione tecnica mancante»' {
                $Result.ExitCode | Should -Be 1
                Get-Errors $Result | Should -Be @('Task 1600: decisione tecnica mancante')
            }
        }

        Context 'Scenario: Una PR con una sostituzione verso una decisione non accettata del corpus è bloccata' -ForEach @(
            @{ Caso = 'assente dal corpus'; Decision = '' }
            @{ Caso = 'non accettata'; Decision = "---`nstatus: superseded`nsuperseded-by: 0007-altra`n---`n`n# Regole di rete`n" }
        ) {
            BeforeAll {
                Set-SourcesEnvironment -Decisions $DecisionsRepository
                Set-Board @(1600) @{ 1600 = (Task 1500 (New-Adr -Extra "`nSostituisce [0003-regole-di-rete](0003-regole-di-rete.md).`n")); 1500 = (Requirement) } -Decision $Decision
                $script:Result = Invoke-Verification
                $script:Read = @(Get-AzureDevOpsRequests $Stub | Where-Object Path -EQ "/$Project/_apis/git/repositories/$DecisionsRepository/items")
            }

            It 'Allora la verifica fallisce e nomina la decisione sostituita (<Caso>)' {
                $Result.ExitCode | Should -Be 1
                Get-Errors $Result | Should -Be @("Task 1600: la decisione sostituita '0003-regole-di-rete' non e' una decisione accettata del corpus")
                $Read.Count | Should -Be 1
                [uri]::UnescapeDataString($Read[0].Query) | Should -Match 'path=/docs/decisions/0003-regole-di-rete\.md&versionDescriptor\.version=main&versionDescriptor\.versionType=branch&includeContent=true'
            }
        }
    }
}

Describe 'Funzionalità: Fonti di una PR verificate prima dell''integrazione' {
    BeforeEach { Set-SourcesEnvironment }

    Context 'Schema dello scenario: fonti complete' {
        It 'il Task 1600 figlio di <padre> con <fonte>: la verifica passa' -ForEach @(
            @{ padre = 'il Requirement 1500'; fonte = 'i criteri di accettazione'; Parent = 1500; Item = { Requirement } }
            @{ padre = 'il Bug 1504'; fonte = 'i passi di riproduzione'; Parent = 1504; Item = { Bug } }
        ) {
            Set-Board @(1600) @{ 1600 = (Task $Parent); $Parent = (& $Item) }

            $result = Invoke-Verification

            $result.ExitCode | Should -Be 0
            Get-Errors $result | Should -BeNullOrEmpty
        }
    }

    Context 'Schema dello scenario: fonte mancante' {
        It 'collegata a <collegamento> con <difetto>: la verifica fallisce nominando <elemento> e "<parte>"' -ForEach @(
            @{ collegamento = 'il solo Requirement 1500'; difetto = 'nessun Task collegato'; elemento = 'PR 1300'; parte = 'Task collegato'
                Linked = @(1500); Items = { @{ 1500 = (Requirement) } } }
            @{ collegamento = 'il Task 1600 figlio di 1500'; difetto = 'il Requirement 1500 senza criteri'; elemento = 'Requirement 1500'; parte = 'criteri di accettazione'
                Linked = @(1600); Items = { @{ 1600 = (Task 1500); 1500 = (Requirement '') } } }
            @{ collegamento = 'il Task 1600 figlio del Bug 1505'; difetto = 'il Bug 1505 senza passi'; elemento = 'Bug 1505'; parte = 'passi di riproduzione'
                Linked = @(1600); Items = { @{ 1600 = (Task 1505); 1505 = (Bug '<div> </div>') } } }
            @{ collegamento = 'il Task 1600'; difetto = 'il Task 1600 senza padre'; elemento = 'Task 1600'; parte = 'Requirement o Bug padre'
                Linked = @(1600); Items = { @{ 1600 = (Task 0) } } }
        ) {
            Set-Board $Linked (& $Items)

            $result = Invoke-Verification

            $result.ExitCode | Should -Be 1
            Get-Errors $result | Should -Contain "${elemento}: manca `"$parte`""
        }

        It 'collegata al Task 1600 senza la sezione <sezione>: la verifica fallisce nominando la sezione' -ForEach @(
            @{ sezione = 'Contesto e problema' }, @{ sezione = 'Fattori decisionali' }, @{ sezione = 'Opzioni considerate' }, @{ sezione = 'Esito della decisione' }
        ) {
            Set-Board @(1600) @{ 1600 = (Task 1500 (New-Adr @($MadrSections | Where-Object { $_ -ne $sezione }))); 1500 = (Requirement) }

            $result = Invoke-Verification

            $result.ExitCode | Should -Be 1
            Get-Errors $result | Should -Be @("Task 1600: sezione mancante '$sezione'")
        }
    }

    Context 'Scenario: fonti completate dopo il fallimento' {
        It 'la verifica ripetuta dopo l''aggiunta della sezione passa' {
            Set-Board @(1600) @{ 1600 = (Task 1500 (New-Adr @('Contesto e problema', 'Fattori decisionali', 'Esito della decisione'))); 1500 = (Requirement) }
            $failed = Invoke-Verification
            $failed.ExitCode | Should -Be 1
            Get-Errors $failed | Should -Contain "Task 1600: sezione mancante 'Opzioni considerate'"

            Set-Board @(1600) @{ 1600 = (Task 1500); 1500 = (Requirement) }
            $result = Invoke-Verification

            $result.ExitCode | Should -Be 0
        }
    }
}

Describe 'Test-PullRequestSources' {
    BeforeEach { Set-SourcesEnvironment }

    It 'nomina ogni parte mancante di ogni Task e legge una sola volta il padre comune' {
        Set-Board @(1600, 1601, 1500) @{
            1600 = (Task 1500 (New-Adr @('Esito della decisione')))
            1601 = (Task 1500 '')
            1500 = (Requirement)
        }

        $result = Invoke-Verification

        $errors = Get-Errors $result
        $errors | Should -Contain "Task 1600: sezione mancante 'Contesto e problema'"
        $errors | Should -Contain "Task 1600: sezione mancante 'Opzioni considerate'"
        $errors | Should -Contain 'Task 1601: decisione tecnica mancante'
        @(Get-AzureDevOpsRequests $Stub | Where-Object Path -EQ "/$Project/_apis/wit/workitems/1500").Count | Should -Be 1
    }

    It 'in modalita'' warn segnala senza bloccare' {
        Set-SourcesEnvironment -Mode 'warn'
        Set-Board @(1500) @{ 1500 = (Requirement) }

        $result = Invoke-Verification

        $result.ExitCode | Should -Be 0
        $result.Output | Should -Contain '##vso[task.logissue type=warning]PR 1300: manca "Task collegato"'
    }

    It 'in modalita'' off non legge la board' {
        Set-SourcesEnvironment -Mode 'off'
        Set-Board @() @{}

        $result = Invoke-Verification

        $result.ExitCode | Should -Be 0
        Get-AzureDevOpsRequests $Stub | Should -BeNullOrEmpty
    }

    It 'fuori dalla build di una PR fallisce dicendo che serve la PR' {
        Set-SourcesEnvironment -PullRequest '$(System.PullRequest.PullRequestId)'

        $result = Invoke-Verification

        $result.ExitCode | Should -Be 1
        Get-Errors $result | Should -Match 'build di una PR'
    }

    It 'con la board che non risponde fallisce nominando l''errore' {
        Set-Board @() @{} -PullRequest 1
        $result = Invoke-Verification

        $result.ExitCode | Should -Be 1
        Get-Errors $result | Should -Match 'fonti della PR 1300'
    }

    It 'senza il repository delle decisioni passa una sostituzione senza leggerla, e il log lo dice' {
        Set-Board @(1600) @{ 1600 = (Task 1500 (New-Adr -Extra "`nSostituisce 0042-inesistente.`n")); 1500 = (Requirement) }

        $result = Invoke-Verification

        $result.ExitCode | Should -Be 0
        $result.Output | Should -Contain 'Corpus delle decisioni non indicato (decisionsRepository): la sostituzione di una decisione non si verifica'
        @(Get-AzureDevOpsRequests $Stub | Where-Object Path -Like '*/items') | Should -BeNullOrEmpty
    }

    It 'con il repository delle decisioni che non risponde fallisce nominando l''errore' {
        Set-SourcesEnvironment -Decisions $DecisionsRepository
        $routes = @{
            "GET /$Project/_apis/git/pullrequests/1300" = @{ status = 200; body = @{ pullRequestId = 1300; repository = @{ id = 'repo-guid'; name = $Repository } } }
            "GET /$Project/_apis/git/repositories/repo-guid/pullRequests/1300/workitems" = @{ status = 200; body = @{ value = @(@{ id = '1600' }) } }
            "GET /$Project/_apis/wit/workitems/1600" = New-Item-Route 1600 'Task' @{ 'System.Description' = (New-Adr -Extra "`nSostituisce 0003-regole.`n") } 1500 'markdown'
            "GET /$Project/_apis/wit/workitems/1500" = New-Item-Route 1500 'Requirement' @{ 'Microsoft.VSTS.Common.AcceptanceCriteria' = 'Scenario: uno' }
            "GET /$Project/_apis/git/repositories/$DecisionsRepository/items" = @{ status = 500; body = @{ message = 'repository non disponibile' } }
        }
        Set-AzureDevOpsRoutes $Stub $routes

        $result = Invoke-Verification

        $result.ExitCode | Should -Be 1
        Get-Errors $result | Should -Match 'fonti della PR 1300'
    }
}

Describe 'Get-SourceIssues' {
    BeforeEach { Set-SourcesEnvironment }

    It 'con le fonti complete non ha rilievi' {
        Set-Board @(1600, 1601) @{ 1600 = (Task 1500); 1601 = (Task 1504); 1500 = (Requirement); 1504 = (Bug) }

        Get-SourceIssues (Get-SourcesSettings) 6>$null | Should -BeNullOrEmpty
    }

    It 'nomina il Bug senza passi, il requisito senza criteri e il Task senza padre' {
        Set-Board @(1600, 1601, 1602) @{ 1600 = (Task 1505); 1601 = (Task 1500); 1602 = (Task 0); 1505 = (Bug ''); 1500 = (Requirement '') }

        Get-SourceIssues (Get-SourcesSettings) 6>$null | Should -Be @(
            'Bug 1505: manca "passi di riproduzione"'
            'Requirement 1500: manca "criteri di accettazione"'
            'Task 1602: manca "Requirement o Bug padre"'
        )
    }

    It 'senza Task collegati nomina la PR' {
        Set-Board @() @{}

        Get-SourceIssues (Get-SourcesSettings) 6>$null | Should -Be @('PR 1300: manca "Task collegato"')
    }

    It 'chiede la board con il token della build' {
        Set-Board @(1600) @{ 1600 = (Task 1500); 1500 = (Requirement) }

        Get-SourceIssues (Get-SourcesSettings) 6>$null | Out-Null

        $requests = Get-AzureDevOpsRequests $Stub
        $requests.Path | Should -Contain "/$Project/_apis/git/repositories/repo-guid/pullRequests/1300/workitems"
        ($requests | Where-Object Path -EQ "/$Project/_apis/wit/workitems/1600").Query | Should -Match 'expand=relations'
    }

    It 'una decisione accettata del corpus si sostituisce, letta nella cartella delle decisioni indicata' {
        Set-SourcesEnvironment -Decisions $DecisionsRepository
        $env:DECISIONS_DIRECTORY = 'adr/'
        Set-Board @(1600) @{ 1600 = (Task 1500 (New-Adr -Extra "`nSostituisce 0003-regole-di-rete.`n")); 1500 = (Requirement) } -Decision "---`nstatus: accepted`n---`n`n# Regole di rete`n"

        Get-SourceIssues (Get-SourcesSettings) 6>$null | Should -BeNullOrEmpty

        $read = @(Get-AzureDevOpsRequests $Stub | Where-Object Path -Like '*/items')
        [uri]::UnescapeDataString($read[0].Query) | Should -Match 'path=/adr/0003-regole-di-rete\.md&'
    }
}

Describe 'Test-HasText' {
    It 'considera vuoto un campo con soli tag, spazi ed entita''' -ForEach @(
        @{ Value = '' }, @{ Value = $null }, @{ Value = '<div><br></div>' }, @{ Value = '<p>&nbsp;</p>' }
    ) {
        Test-HasText $Value | Should -BeFalse
    }

    It 'considera pieno un campo con del testo' {
        Test-HasText '<pre>Scenario: uno</pre>' | Should -BeTrue
    }
}

Describe 'Get-ParentIssue' {
    It 'accetta come requisito anche User Story e Product Backlog Item' -ForEach @(@{ Type = 'User Story' }, @{ Type = 'Product Backlog Item' }) {
        $parent = [pscustomobject]@{ Id = 1500; Type = $Type; AcceptanceCriteria = 'Scenario: uno'; ReproSteps = '' }

        Get-ParentIssue $parent 1600 | Should -BeNullOrEmpty
    }

    It 'un padre che non e'' ne'' requisito ne'' Bug manca come padre del Task' {
        $parent = [pscustomobject]@{ Id = 200; Type = 'Feature'; AcceptanceCriteria = ''; ReproSteps = '' }

        Get-ParentIssue $parent 1600 | Should -Be 'Task 1600: manca "Requirement o Bug padre"'
    }
}

Describe 'Get-SourcesSettings' {
    It 'toglie la barra finale dall''indirizzo della collezione' {
        Set-SourcesEnvironment

        (Get-SourcesSettings).CollectionUri | Should -Be $Stub.Endpoint
    }

    It 'rifiuta un numero di PR che non e'' un intero' {
        $env:PULL_REQUEST_ID = 'abc'

        { Get-SourcesSettings } | Should -Throw '*build di una PR*'
    }

    It 'senza variabili il corpus non c''e'' e la cartella delle decisioni e'' quella di default' {
        Set-SourcesEnvironment
        $env:DECISIONS_REPOSITORY = '$(decisionsRepository)'

        $settings = Get-SourcesSettings
        $settings.DecisionsRepository | Should -Be ''
        $settings.DecisionsDirectory | Should -Be 'docs/decisions'
    }
}
