# SPDX-License-Identifier: Apache-2.0

#Requires -Modules Pester

<#
.SYNOPSIS
    Test Pester per V3/CI/Scripts/Adr/Register-Decisions.ps1 e DecisionRegistration.ps1

.DESCRIPTION
    Ogni test costruisce il repository delle decisioni, con un bare repo come origin e il punto di
    partenza registrato su 'main', e una board locale (Fixtures/AzureDevOpsStub.ps1) con le PR dei
    repository sorgente, i loro Task e i work item aperti dei rifiuti. La registrazione gira nel checkout come
    in pipeline e non salva commit.
#>

BeforeAll {
    . "$PSScriptRoot/Fixtures/AzureDevOpsStub.ps1"
    $script:EntryScript = Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Scripts/Adr/Register-Decisions.ps1"
    . (Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Scripts/Adr/DecisionRegistration.ps1")
    $script:Stub = Start-AzureDevOpsStub
    $script:Project = 'Progetto'
    $script:Baseline = '2026-01-01T00:00:00Z'

    function Invoke-Git([string]$Directory) {
        $output = git -C $Directory -c user.name=t -c user.email=t@t -c core.autocrlf=false @args 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git ${args}: $output" }
        return $output
    }

    function New-Decision([string]$Title, [string]$Front = '') {
        return "---`nstatus: accepted`ndate: 2025-12-01$Front`n---`n`n# $Title`n`n## Contesto e problema`n`nServe una scelta.`n`n## Opzioni considerate`n`n- Prima`n- Seconda`n`n## Esito della decisione`n`nSi sceglie la prima.`n"
    }

    function New-TaskAdr([string]$Title, [string]$Extra = '') {
        return "# $Title`n`n## Contesto e problema`n`nIl problema del lavoro.`n`n## Fattori decisionali`n`n- Una regola del repository.`n`n## Opzioni considerate`n`n- Una via`n- Un'altra via`n`n## Esito della decisione`n`nSi sceglie una via.$Extra"
    }

    function New-DecisionsRepository([hashtable]$Files = @{}, [switch]$WithoutBaseline) {
        $root = Join-Path ([IO.Path]::GetTempPath()) "pester-register-$(New-Guid)"
        $origin = "$root/origin.git"
        $work = "$root/work"
        git init -q --bare -b main $origin
        git init -q -b main $work
        New-Item -ItemType Directory -Force "$work/docs/decisions" | Out-Null
        $corpus = @{
            'docs/decisions/0001-esempio.md'          = New-Decision 'Esempio'
            'docs/decisions/0003-regole-di-rete.md'   = New-Decision 'Regole di rete'
            'docs/decisions/README.md'                = "# Decisioni`n"
        }
        foreach ($name in $Files.Keys) { $corpus[$name] = $Files[$name] }
        if (-not $WithoutBaseline) { $corpus['.decisions-baseline'] = "$Baseline`n" }
        foreach ($name in $corpus.Keys) { [IO.File]::WriteAllText("$work/$name", $corpus[$name]) }
        Invoke-Git $work add -A | Out-Null
        Invoke-Git $work commit -q -m 'corpus' | Out-Null
        Invoke-Git $work remote add origin $origin | Out-Null
        Invoke-Git $work push -q origin main | Out-Null
        Invoke-Git $work fetch -q origin | Out-Null
        return @{ Root = $root; Work = $work; Origin = $origin }
    }

    function Set-Board([object[]]$Integrations = @(), [hashtable]$WorkItems = @{}, [object[]]$OpenWorkItems = @(), [object[]]$PullRequests = @()) {
        $routes = New-AzureDevOpsRoutes $Project $Integrations $WorkItems @('Negozio.Api', 'Negozio.Infra') -OpenWorkItems $OpenWorkItems -PullRequests $PullRequests
        Set-AzureDevOpsRoutes $Stub $routes
        return $routes
    }

    function Set-RegistrationEnvironment([string]$Sources = 'Negozio.Api:dev;Negozio.Infra') {
        $env:ADR_REGISTER_SOURCES = $Sources
        $env:SYSTEM_COLLECTIONURI = "$($Stub.Endpoint)/"
        $env:SYSTEM_TEAMPROJECT = $Project
        $env:SYSTEM_ACCESSTOKEN = ''
        $env:ADR_REGISTER_DESCRIPTION_FILE = Join-Path $script:Repository.Root 'description.md'
    }

    function Invoke-Registration {
        Push-Location $script:Repository.Work
        try { return Invoke-DecisionRegistration (Get-RegistrationSettings) }
        finally { Pop-Location }
    }

    function Get-NewDecisions {
        return @(Get-ChildItem "$($script:Repository.Work)/docs/decisions" -Filter '*.md' | Where-Object Name -NotMatch '^(0001|0003)-|README' | Sort-Object Name)
    }

    function Get-Text([string]$Relative) {
        return [IO.File]::ReadAllText((Join-Path $script:Repository.Work $Relative))
    }

    function Get-BugRequests {
        return @(Get-AzureDevOpsRequests $Stub | Where-Object { $_.Method -eq 'POST' -and $_.Path -match '/wit/workitems/' })
    }

    function Get-PatchRequests {
        return @(Get-AzureDevOpsRequests $Stub | Where-Object { $_.Method -eq 'PATCH' })
    }

    function Direct([int]$Id, [int[]]$WorkItems, [string]$Closed = '2026-02-01T10:00:00Z') {
        return @{ Repository = 'Negozio.Infra'; Id = $Id; Closed = $Closed; WorkItems = $WorkItems }
    }

    function Promotion([int]$Id, [object[]]$Merged, [string]$Closed = '2026-02-01T10:00:00Z') {
        return @{ Repository = 'Negozio.Api'; Id = $Id; Closed = $Closed; DevelopmentBranch = 'dev'; Merged = $Merged }
    }
}

AfterAll {
    Stop-AzureDevOpsStub $Stub
    'ADR_REGISTER_SOURCES', 'SYSTEM_COLLECTIONURI', 'SYSTEM_TEAMPROJECT', 'SYSTEM_ACCESSTOKEN', 'ADR_REGISTER_DESCRIPTION_FILE' | ForEach-Object { Remove-Item "env:$_" -ErrorAction SilentlyContinue }
}

Describe 'Register-Decisions' {
    AfterEach {
        if ($script:Repository) { Remove-Item -Recurse -Force $script:Repository.Root -ErrorAction SilentlyContinue }
    }

    It 'senza punto di partenza registra l''istante del server e nessuna decisione' {
        $script:Repository = New-DecisionsRepository -WithoutBaseline
        Set-RegistrationEnvironment
        Set-Board @(Direct 1300 @(1600)) @{ 1600 = @{ Description = New-TaskAdr 'Scelta' } } | Out-Null

        $outcome = Invoke-Registration

        $outcome.Status | Should -Be 'baseline'
        $outcome.Publish | Should -BeTrue
        (Get-Text '.decisions-baseline').Trim() | Should -Match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$'
        Get-NewDecisions | Should -BeNullOrEmpty
    }

    It 'trascrive l''ADR di un Task della PR integrata nel ramo principale, con Task, PR e data nel frontmatter' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        $adr = New-TaskAdr 'Code durevoli per gli eventi'
        Set-Board @(Direct 1300 @(1600)) @{ 1600 = @{ Description = $adr } } | Out-Null

        $outcome = Invoke-Registration

        $outcome.Status | Should -Be 'registered'
        $decision = Get-NewDecisions
        $decision.Name | Should -Be '0004-code-durevoli-per-gli-eventi.md'
        $content = Get-Text 'docs/decisions/0004-code-durevoli-per-gli-eventi.md'
        $content | Should -Be "---`nstatus: accepted`nversion: 1`ndate: 2026-02-01`ntask: 1600`npull-request: 1300`n---`n`n$adr`n"
        (Get-Text '.decisions-baseline').Trim() | Should -Not -Be $Baseline
        [IO.File]::ReadAllText((Join-Path $script:Repository.Root 'description.md')) | Should -Match '0004-code-durevoli-per-gli-eventi: Task 1600, PR 1300 di Negozio.Infra'
    }

    It 'prende i Task dalle PR verso il ramo di sviluppo contenute nella promozione, non da quelle verso altri rami' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @(Promotion 1400 @(@{ Id = 1300; WorkItems = @(1600) }, @{ Id = 1350; WorkItems = @(1650); Target = 'staging' })) @{
            1600 = @{ Description = New-TaskAdr 'Scelta promossa' }
            1650 = @{ Description = New-TaskAdr 'Promozione intermedia' }
        } | Out-Null

        Invoke-Registration | Out-Null

        @(Get-NewDecisions).Name | Should -Be @('0004-scelta-promossa.md')
        Get-Text 'docs/decisions/0004-scelta-promossa.md' | Should -Match "(?m)^task: 1600`n^pull-request: 1300`n^promotion: 1400$"
    }

    It 'non registra nulla e lascia il punto di partenza senza integrazioni nella finestra' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @(Direct 1300 @(1600) '2025-12-31T23:59:59Z') @{ 1600 = @{ Description = New-TaskAdr 'Vecchia' } } | Out-Null

        $outcome = Invoke-Registration

        $outcome.Status | Should -Be 'unchanged'
        $outcome.Publish | Should -BeFalse
        Get-NewDecisions | Should -BeNullOrEmpty
        (Get-Text '.decisions-baseline').Trim() | Should -Be $Baseline
    }

    It 'registra una decisione per ogni Task di una PR, con numeri diversi, e ignora gli altri tipi di work item' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @(Direct 1302 @(1612, 1602, 1700)) @{
            1602 = @{ Description = New-TaskAdr 'Prima scelta' }
            1612 = @{ Description = New-TaskAdr 'Seconda scelta' }
            1700 = @{ Type = 'Bug'; Description = 'non una decisione' }
        } | Out-Null

        Invoke-Registration | Out-Null

        @(Get-NewDecisions).Name | Should -Be @('0004-prima-scelta.md', '0005-seconda-scelta.md')
    }

    It 'non registra di nuovo il Task che ha gia'' una decisione nel corpus' {
        $script:Repository = New-DecisionsRepository @{ 'docs/decisions/0004-gia-registrata.md' = New-Decision 'Gia registrata' "`ntask: 1600`npull-request: 1300" }
        Set-RegistrationEnvironment
        Set-Board @((Direct 1310 @(1600)), (Direct 1311 @(1600) '2026-02-02T10:00:00Z')) @{ 1600 = @{ Description = New-TaskAdr 'Gia registrata' } } | Out-Null

        $outcome = Invoke-Registration

        $outcome.Status | Should -Be 'unchanged'
        @(Get-NewDecisions).Name | Should -Be @('0004-gia-registrata.md')
    }

    It 'registra una sola volta il Task che arriva con due PR nella stessa finestra' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @((Direct 1300 @(1600)), (Direct 1310 @(1600) '2026-02-02T10:00:00Z')) @{ 1600 = @{ Description = New-TaskAdr 'Una volta' } } | Out-Null

        Invoke-Registration | Out-Null

        @(Get-NewDecisions).Name | Should -Be @('0004-una-volta.md')
        Get-Text 'docs/decisions/0004-una-volta.md' | Should -Match '(?m)^pull-request: 1300$'
    }

    It 'sostituisce in modo reciproco la decisione che l''ADR nomina con l''etichetta della lingua' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @(Direct 1305 @(1605)) @{ 1605 = @{ Description = New-TaskAdr 'Regole per servizio' "`n`n## Ulteriori informazioni`n`nSostituisce [0003-regole-di-rete](0003-regole-di-rete.md)." } } | Out-Null
        $before = Get-Text 'docs/decisions/0003-regole-di-rete.md'

        Invoke-Registration | Out-Null

        Get-Text 'docs/decisions/0004-regole-per-servizio.md' | Should -Match '(?m)^supersedes: 0003-regole-di-rete$'
        $replaced = Get-Text 'docs/decisions/0003-regole-di-rete.md'
        $replaced | Should -Match "(?m)^status: superseded`n^superseded-by: 0004-regole-per-servizio$"
        ($replaced -replace "superseded`nsuperseded-by: 0004-regole-per-servizio", 'accepted') | Should -Be $before
    }

    It 'conserva gli a capo CRLF della decisione sostituita' {
        $content = "---`r`nstatus: accepted`r`nsuperseded-by: vecchio`r`n---`r`n`r`n# Titolo`r`n"
        Set-Superseded $content '0009-nuova' | Should -Be "---`r`nstatus: superseded`r`nsuperseded-by: 0009-nuova`r`n---`r`n`r`n# Titolo`r`n"
        Set-Superseded "---`ndate: 2026-01-01`n---`n" '0009-nuova' | Should -Be "---`ndate: 2026-01-01`nstatus: superseded`nsuperseded-by: 0009-nuova`n---`n"
    }

    It 'apre un work item <motivo> e lascia il corpus com''era' -ForEach @(
        @{ motivo = 'decisione tecnica mancante'; Description = ''; Format = 'markdown' }
        @{ motivo = "sezione mancante 'Fattori decisionali'"; Description = '<h2>Contesto e problema</h2><p>Testo.</p><h2>Opzioni considerate</h2><h2>Esito della decisione</h2>'; Format = 'html' }
        @{ motivo = "la decisione sostituita '0042-inesistente' non e' una decisione accettata del corpus"; Description = "# Sostituisce nulla`n`n## Contesto e problema`n`nTesto.`n`n## Fattori decisionali`n`nUna regola.`n`n## Opzioni considerate`n`n- Una`n`n## Esito della decisione`n`nUna.`n`nSostituisce 0042-inesistente."; Format = 'markdown' }
        @{ motivo = "sezione mancante 'Esito della decisione'"; Description = "# Senza esito`n`n## Contesto e problema`n`nTesto.`n`n## Fattori decisionali`n`nUna regola.`n`n## Opzioni considerate`n`n- Una"; Format = 'markdown' }
    ) {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @(Direct 1306 @(1606)) @{ 1606 = @{ Description = $Description; Format = $Format } } | Out-Null

        $outcome = Invoke-Registration

        $outcome.Status | Should -Be 'rejected'
        $outcome.WorkItems | Should -Be @(9001)
        Get-NewDecisions | Should -BeNullOrEmpty
        Invoke-Git $script:Repository.Work status --porcelain -- docs/decisions | Should -BeNullOrEmpty
        $bug = @(Get-BugRequests)
        $bug.Count | Should -Be 1
        $bug[0].Path | Should -Be "/$Project/_apis/wit/workitems/`$Bug"
        $operations = $bug[0].Body | ConvertFrom-Json
        ($operations | Where-Object path -EQ '/fields/System.Title').value | Should -BeLike "Decisione del Task 1606 non registrata: *$motivo*"
        ($operations | Where-Object path -EQ '/fields/System.Tags').value -split '; ' | Should -Be @('decision-rejected:1606')
        ($operations | Where-Object path -EQ '/fields/Microsoft.VSTS.TCM.ReproSteps').value | Should -Match 'PR 1306 di Negozio.Infra'
        ($operations | Where-Object path -EQ '/relations/-').value.url | Should -Be "$($Stub.Endpoint)/_apis/wit/workItems/1606"
        (Get-Text '.decisions-baseline').Trim() | Should -Not -Be $Baseline
    }

    It 'con il ramo sorgente della bozza prende le integrazioni in quel ramo e, per il repository che non lo ha, quelle in main (ADR-2125)' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        $routes = New-AzureDevOpsRoutes $Project @((Promotion 1400 @(@{ Id = 1300; WorkItems = @(1600) })), (Direct 1306 @(1606))) @{
            1600 = @{ Description = New-TaskAdr 'Notifiche in staging' }
            1606 = @{ Description = '' }
        }
        $routes["GET /$Project/_apis/git/repositories/Negozio.Api/refs"] = @{ status = 200; body = @{ value = @(@{ name = 'refs/heads/staging-vecchio' }, @{ name = 'refs/heads/staging' }) } }
        $routes["GET /$Project/_apis/git/repositories/Negozio.Infra/refs"] = @{ status = 200; body = @{ value = @(@{ name = 'refs/heads/staging-vecchio' }) } }
        Set-AzureDevOpsRoutes $Stub $routes
        $env:SOURCE_BRANCH = 'staging'
        $env:TARGET_BRANCH = 'staging'
        try { $outcome = Invoke-Registration }
        finally { Remove-Item env:SOURCE_BRANCH, env:TARGET_BRANCH -ErrorAction SilentlyContinue }

        $lists = @(Get-AzureDevOpsRequests $Stub | Where-Object { $_.Method -eq 'GET' -and $_.Path -like '*/pullrequests' })
        ($lists | Where-Object Path -Like '*/Negozio.Api/*').Query | Should -Match 'targetRefName=refs/heads/staging&'
        ($lists | Where-Object Path -Like '*/Negozio.Infra/*').Query | Should -Match 'targetRefName=refs/heads/main&'
        @(Get-NewDecisions).Name | Should -Be @('0004-notifiche-in-staging.md')
        $outcome.WorkItems | Should -Be @(9001)
        $operations = (Get-BugRequests)[0].Body | ConvertFrom-Json
        ($operations | Where-Object path -EQ '/fields/System.Title').value | Should -BeLike 'Decisione del Task 1606 non registrata: *'
        ($operations | Where-Object path -EQ '/fields/System.Tags').value | Should -Be 'decision-rejected:1606' -Because 'la causa non dipende dal ramo'
        ($operations | Where-Object path -EQ '/fields/Microsoft.VSTS.TCM.ReproSteps').value | Should -Match 'arrivato nel ramo main con la PR 1306 di Negozio.Infra'
    }

    It 'senza ramo sorgente legge le integrazioni nel ramo di destinazione, senza chiedere i rami dei repository' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @(Direct 1300 @(1600)) @{ 1600 = @{ Description = New-TaskAdr 'Scelta in main' } } | Out-Null

        Invoke-Registration | Out-Null

        @(Get-AzureDevOpsRequests $Stub | Where-Object Path -Like '*/refs') | Should -BeNullOrEmpty
        @(Get-AzureDevOpsRequests $Stub | Where-Object { $_.Path -like '*/Negozio.Infra/pullrequests' }).Query | Should -Match 'targetRefName=refs/heads/main&'
    }

    It 'registra nonostante i rilievi che il corpus aveva gia''' {
        $script:Repository = New-DecisionsRepository @{ 'docs/decisions/0002-senza-esito.md' = "---`nstatus: accepted`n---`n`n# Senza esito`n" }
        Set-RegistrationEnvironment
        Set-Board @(Direct 1300 @(1600)) @{ 1600 = @{ Description = New-TaskAdr 'Nuova' } } | Out-Null

        $outcome = Invoke-Registration

        $outcome.Status | Should -Be 'registered'
        @(Get-NewDecisions | Where-Object Name -Match '^0004').Name | Should -Be @('0004-nuova.md')
    }

    It 'fallisce senza cambiare nulla se la board non risponde, e la run successiva recupera' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        $routes = Set-Board @(Direct 1307 @(1607)) @{ 1607 = @{ Description = New-TaskAdr 'Recuperata' } }
        $routes.Remove("GET /$Project/_apis/wit/workitems/1607")
        Set-AzureDevOpsRoutes $Stub $routes

        { Invoke-Registration } | Should -Throw
        Get-NewDecisions | Should -BeNullOrEmpty
        (Get-Text '.decisions-baseline').Trim() | Should -Be $Baseline

        Set-Board @(Direct 1307 @(1607)) @{ 1607 = @{ Description = New-TaskAdr 'Recuperata' } } | Out-Null
        Invoke-Registration | Out-Null
        @(Get-NewDecisions).Name | Should -Be @('0004-recuperata.md')
    }

    It 'una bozza riparte dal punto di partenza del ramo di base e registra di nuovo le stesse decisioni (ADR-2232)' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @(Direct 1303 @(1603)) @{ 1603 = @{ Description = New-TaskAdr 'Prima integrazione' } } | Out-Null
        [IO.File]::WriteAllText((Join-Path $script:Repository.Work '.decisions-baseline'), "2026-06-01T00:00:00Z`n")
        $env:TARGET_BRANCH = 'staging'
        $env:SOURCE_BRANCH = 'main'
        $env:BASE_BRANCH = 'main'
        try { $outcome = Invoke-Registration }
        finally { Remove-Item env:TARGET_BRANCH, env:SOURCE_BRANCH, env:BASE_BRANCH -ErrorAction SilentlyContinue }

        $outcome.Status | Should -Be 'registered'
        @(Get-NewDecisions).Name | Should -Be @('0004-prima-integrazione.md')
        "$(Invoke-Git $script:Repository.Work log -1 --format=%s)".Trim() | Should -Be 'corpus'
        @(Invoke-Git $script:Repository.Origin for-each-ref --format='%(refname)') | Should -Be @('refs/heads/main')
    }

    It 'senza il ramo di base nell''origin registra il punto di partenza' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @(Direct 1300 @(1600)) @{ 1600 = @{ Description = New-TaskAdr 'Scelta' } } | Out-Null
        $env:BASE_BRANCH = 'assente'
        try { $outcome = Invoke-Registration }
        finally { Remove-Item env:BASE_BRANCH -ErrorAction SilentlyContinue }

        $outcome.Status | Should -Be 'baseline'
        Get-NewDecisions | Should -BeNullOrEmpty
    }

    It 'aggiorna con un commento il work item ancora aperto dello stesso Task, anche aperto da un altro ramo o dal flusso precedente, invece di aprirne un altro (ADR-2237)' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @(Direct 1306 @(1606)) @{ 1606 = @{ Description = '' } } -OpenWorkItems @(@{ Id = 8123; Title = 'Decisione del Task 1606 non registrata in staging: decisione tecnica mancante' }) | Out-Null

        $outcome = Invoke-Registration

        $outcome.Status | Should -Be 'rejected'
        $outcome.WorkItems | Should -Be @(8123)
        Get-BugRequests | Should -BeNullOrEmpty
        $patch = @(Get-PatchRequests)
        $patch.Count | Should -Be 1
        $patch[0].Path | Should -Be "/$Project/_apis/wit/workitems/8123"
        ($patch[0].Body | ConvertFrom-Json).path | Should -Be '/fields/System.History'
        $query = (@(Get-AzureDevOpsRequests $Stub | Where-Object Path -Like '*/wit/wiql')[0].Body | ConvertFrom-Json).query
        $query | Should -Match ([regex]::Escape("([System.Tags] CONTAINS 'decision-rejected:1606' OR [System.Title] CONTAINS 'Decisione del Task 1606 non registrata')"))
        $query | Should -Match "\[System\.WorkItemType\] = 'Bug'"
    }

    It 'chiude il work item del Task quando la sua decisione entra (ADR-2237)' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @(Direct 1300 @(1600)) @{ 1600 = @{ Description = New-TaskAdr 'Ora entra' } } -OpenWorkItems @(@{ Id = 8124; Title = 'Decisione del Task 1600 non registrata: decisione non in Markdown'; Tags = @('decision-rejected:1600') }) | Out-Null

        $outcome = Invoke-Registration

        $outcome.Status | Should -Be 'registered'
        $operations = @((Get-PatchRequests)[0].Body | ConvertFrom-Json)
        ($operations | Where-Object path -EQ '/fields/System.State').value | Should -Be 'Closed'
        ($operations | Where-Object path -EQ '/fields/System.History').value | Should -Match '0004-ora-entra'
        $query = (@(Get-AzureDevOpsRequests $Stub | Where-Object Path -Like '*/wit/wiql')[0].Body | ConvertFrom-Json).query
        $query | Should -Match ([regex]::Escape("([System.Tags] CONTAINS 'decision-rejected:1600' OR [System.Title] CONTAINS 'Decisione del Task 1600 non registrata')"))
    }

    It 'registra anche se la board non chiude il work item risolto' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        $routes = Set-Board @(Direct 1300 @(1600)) @{ 1600 = @{ Description = New-TaskAdr 'Chiusura mancata' } }
        $routes["POST /$Project/_apis/wit/wiql"] = @{ status = 500; body = @{ message = 'board non disponibile' } }
        Set-AzureDevOpsRoutes $Stub $routes

        (Invoke-Registration).Status | Should -Be 'registered'
        @(Get-NewDecisions).Name | Should -Be @('0004-chiusura-mancata.md')
    }

    It 'riprende i Task in coda leggendo solo le PR dei repository sorgente, risolti una volta per run (ADR-2398)' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @((Direct 1340 @(1640) '2025-12-10T10:00:00Z'), (Direct 1341 @(1641) '2025-12-11T10:00:00Z')) @{
            1640 = @{ Description = New-TaskAdr 'Con una PR della wiki'; PullRequests = @(@{ Id = 1399; Repository = 'Negozio.wiki' }, 1340) }
            1641 = @{ Description = New-TaskAdr 'Solo sorgenti'; PullRequests = @(1341) }
        } @(
            @{ Id = 8240; Title = 'Decisione del Task 1640 non registrata: decisione non in Markdown'; Tags = @('decision-rejected:1640') }
            @{ Id = 8241; Title = 'Decisione del Task 1641 non registrata: decisione non in Markdown'; Tags = @('decision-rejected:1641') }
        ) | Out-Null

        $outcome = Invoke-Registration

        $outcome.Status | Should -Be 'registered'
        $outcome.Registered | Should -Be @('0004-con-una-pr-della-wiki', '0005-solo-sorgenti')
        $requests = @(Get-AzureDevOpsRequests $Stub)
        @($requests | Where-Object Path -Like '*/git/pullrequests/1399') | Should -BeNullOrEmpty -Because 'una PR di un repository che non e'' una sorgente non si legge'
        @($requests | Where-Object Path -EQ "/$Project/_apis/git/repositories").Count | Should -Be 2 -Because 'una lettura per l''istante del server e una per gli id delle sorgenti'
    }

    It 'salta con un avviso il Task in coda che la board non trova, lo lascia in coda e registra gli altri (ADR-2398)' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @(Direct 1343 @(1643) '2025-12-12T10:00:00Z') @{
            1643 = @{ Description = New-TaskAdr 'Trovato'; PullRequests = @(1343) }
        } @(
            @{ Id = 8242; Title = 'Decisione del Task 1642 non registrata: decisione non in Markdown'; Tags = @('decision-rejected:1642') }
            @{ Id = 8243; Title = 'Decisione del Task 1643 non registrata: decisione non in Markdown'; Tags = @('decision-rejected:1643') }
        ) | Out-Null

        $outcome = Invoke-Registration 6>&1
        $warnings = @($outcome | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { "$_" })
        $result = $outcome | Where-Object { $_ -is [hashtable] }

        $result.Status | Should -Be 'registered'
        $result.Registered | Should -Be @('0004-trovato')
        $warnings | Should -Contain '##vso[task.logissue type=warning]Task 1642 in coda non trovato sulla board: resta in coda'
        $item = Get-AzureDevOpsBoard $Stub | Where-Object id -EQ 8242
        $item.state | Should -Be 'Active'
        @($item.comments) | Should -BeNullOrEmpty
    }

    It 'ricava il nome dal titolo del Task se l''ADR non ha un titolo, senza accenti' {
        ConvertTo-Slug 'Perché l''identità è unica' | Should -Be 'perche-l-identita-e-unica'
        ConvertTo-Slug '!!!' | Should -Be 'decisione'
        (ConvertTo-Slug ('parola ' * 30)).Length | Should -BeLessOrEqual 60
    }

    It 'legge le sorgenti con e senza ramo di sviluppo e rifiuta una configurazione senza sorgenti' {
        $source = ConvertTo-Source ' Negozio.Api : dev '
        $source.Name | Should -Be 'Negozio.Api'
        $source.DevelopmentBranch | Should -Be 'dev'
        (ConvertTo-Source 'Negozio.Infra').DevelopmentBranch | Should -Be ''
        $env:ADR_REGISTER_SOURCES = '$(sources)'
        { Get-RegistrationSettings } | Should -Throw '*ADR_REGISTER_SOURCES*'
    }

    It 'come passo della pipeline scrive nel checkout senza chiedere una PR e chiude con un avviso per un work item' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @((Direct 1300 @(1600)), (Direct 1306 @(1606))) @{ 1600 = @{ Description = New-TaskAdr 'Entra' }; 1606 = @{ Description = '' } } | Out-Null

        Push-Location $script:Repository.Work
        try { $output = & pwsh -NoProfile -File $EntryScript 2>&1 | ForEach-Object { "$_" } }
        finally { Pop-Location }

        $LASTEXITCODE | Should -Be 0
        ($output -join "`n") | Should -Not -Match 'task\.setvariable'
        ($output -join "`n") | Should -Match 'type=warning\]Decisioni non registrate, work item 9001'
        @(Get-NewDecisions).Name | Should -Be @('0004-entra.md')
    }

    It 'come passo della pipeline fallisce con una configurazione sbagliata' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment ''

        Push-Location $script:Repository.Work
        try { $output = & pwsh -NoProfile -File $EntryScript 2>&1 | ForEach-Object { "$_" } }
        finally { Pop-Location }

        $LASTEXITCODE | Should -Be 1
        ($output -join "`n") | Should -Match 'type=error\]registrazione delle decisioni'
    }
}

# Gli scenari del Bug 2397 «Registrazione delle decisioni: un Task corretto in Markdown non viene più ripreso», con
# il testo dei criteri di accettazione: un It per ogni Allora e ogni E. I work item aperti dei rifiuti sono la coda dei
# Task da riprendere (ADR-2398). Il punto di partenza registrato e' il 2026-01-01: le integrazioni dei Task in coda
# sono piu' vecchie.
Describe 'Funzionalità: Ripresa delle decisioni non registrate' {
    BeforeAll {
        function Rejection([int]$Id, [int]$Task, [string]$Reason = 'decisione non in Markdown', [string]$State = 'Active', [switch]$Legacy) {
            $title = if ($Legacy) { "Decisione del Task $Task non registrata in staging: $Reason" } else { "Decisione del Task $Task non registrata: $Reason" }
            $tags = if ($Legacy) { @() } else { @("decision-rejected:$Task") }
            return @{ Id = $Id; Title = $title; Tags = $tags; State = $State }
        }

        function Get-BoardItem([int]$Id) {
            return Get-AzureDevOpsBoard $Stub | Where-Object id -EQ $Id
        }

        function Get-DecisionOf([int]$Task) {
            return @(Get-NewDecisions | Where-Object { [IO.File]::ReadAllText($_.FullName) -match "(?m)^task: $Task$" })
        }

        $script:QueueRepositories = [Collections.Generic.List[string]]::new()

        function New-QueueRepository {
            $script:Repository = New-DecisionsRepository
            $QueueRepositories.Add($script:Repository.Root)
        }

        function Invoke-QueueRun([object[]]$Integrations, [hashtable]$WorkItems, [object[]]$OpenWorkItems, [object[]]$PullRequests = @(), [string]$Sources = 'Negozio.Api:dev;Negozio.Infra') {
            New-QueueRepository
            Set-RegistrationEnvironment $Sources
            Set-Board $Integrations $WorkItems $OpenWorkItems $PullRequests | Out-Null
            $script:Outcome = Invoke-Registration
            $script:Requests = @(Get-AzureDevOpsRequests $Stub)
        }
    }

    AfterAll {
        $QueueRepositories | ForEach-Object { Remove-Item -Recurse -Force $_ -ErrorAction SilentlyContinue }
    }

    Context 'Scenario: Un Task corretto dopo lo scarto entra alla run successiva' {
        BeforeAll {
            Invoke-QueueRun @(Promotion 1420 @(@{ Id = 1320; WorkItems = @(1620); Closed = '2025-12-10T10:00:00Z' }) '2025-12-15T10:00:00Z') @{
                1620 = @{ Description = New-TaskAdr 'Corretta dopo lo scarto'; PullRequests = @(1320) }
            } @(Rejection 8200 1620)
            $script:Decision = @(Get-DecisionOf 1620)
            $script:Content = if ($Decision) { [IO.File]::ReadAllText($Decision[0].FullName) } else { '' }
        }

        It 'Allora la decisione del Task entra nel corpus con data, PR e promozione della sua integrazione' {
            $Decision.Count | Should -Be 1
            $Content | Should -Match "(?m)^date: 2025-12-15`n^task: 1620`n^pull-request: 1320`n^promotion: 1420$"
        }

        It 'E il suo work item di rifiuto si chiude' {
            (Get-BoardItem 8200).state | Should -Be 'Closed'
            @((Get-BoardItem 8200).comments)[-1] | Should -Match "entrata nel corpus come $($Decision[0].BaseName)"
        }
    }

    Context 'Scenario: Un work item aperto prima del tag si riprende dal titolo' {
        BeforeAll {
            Invoke-QueueRun @(Direct 1321 @(1621) '2025-12-14T10:00:00Z') @{
                1621 = @{ Description = New-TaskAdr 'Ripresa dal titolo'; PullRequests = @(1321) }
            } @(Rejection 8201 1621 -Legacy)
        }

        It 'Allora la decisione del Task N entra nel corpus e il work item si chiude' {
            @(Get-DecisionOf 1621).Count | Should -Be 1
            (Get-BoardItem 8201).state | Should -Be 'Closed'
        }
    }

    Context 'Scenario: Più work item aperti per lo stesso Task' {
        BeforeAll {
            Invoke-QueueRun @(Direct 1322 @(1622) '2025-12-13T10:00:00Z') @{
                1622 = @{ Description = New-TaskAdr 'Due work item'; PullRequests = @(1322) }
            } @((Rejection 8202 1622), (Rejection 8203 1622 'decisione tecnica mancante' -Legacy))
        }

        It 'Allora la decisione entra una sola volta e tutti e due i work item si chiudono' {
            @(Get-DecisionOf 1622).Count | Should -Be 1
            @(Get-NewDecisions).Count | Should -Be 1
            (Get-BoardItem 8202).state | Should -Be 'Closed'
            (Get-BoardItem 8203).state | Should -Be 'Closed'
        }
    }

    Context 'Scenario: Un Task in coda di una sorgente con ramo di sviluppo' {
        BeforeAll {
            $merged = @{ Id = 1323; WorkItems = @(1623); Closed = '2025-12-01T10:00:00Z' }
            Invoke-QueueRun @(
                (Promotion 1421 @($merged) '2025-11-20T10:00:00Z')
                (Promotion 1422 @(@{ Id = 1399; WorkItems = @(); Closed = '2025-12-04T10:00:00Z' }) '2025-12-05T10:00:00Z')
                (Promotion 1423 @($merged) '2025-12-08T10:00:00Z')
            ) @{
                1623 = @{ Description = New-TaskAdr 'Promossa dopo lo sviluppo'; PullRequests = @(1323) }
            } @(Rejection 8204 1623)
        }

        It 'Allora il frontmatter della decisione porta la PR di sviluppo e la promozione' {
            $decision = @(Get-DecisionOf 1623)
            $decision.Count | Should -Be 1
            [IO.File]::ReadAllText($decision[0].FullName) | Should -Match "(?m)^date: 2025-12-08`n^task: 1623`n^pull-request: 1323`n^promotion: 1423$"
        }
    }

    Context 'Scenario: Un Task in coda non ancora arrivato nel ramo di integrazione' {
        BeforeAll {
            Invoke-QueueRun @(Promotion 1425 @(@{ Id = 1325; WorkItems = @(1625); Closed = '2025-12-01T10:00:00Z' }) '2099-01-01T10:00:00Z') @{
                1625 = @{ Description = New-TaskAdr 'Non ancora promossa'; PullRequests = @(1324, 1325, 1326, 1327) }
            } @(Rejection 8205 1625) @(
                @{ Id = 1324; Repository = 'Negozio.Api'; Target = 'feature'; Closed = '2025-12-01T09:00:00Z' }
                @{ Id = 1326; Repository = 'Negozio.Infra'; Target = 'main'; Status = 'active' }
                @{ Id = 1327; Repository = 'Negozio.Infra'; Target = 'staging'; Closed = '2025-12-02T10:00:00Z' }
            )
        }

        It 'Allora il Task non entra, il suo work item non cambia e resta in coda' {
            Get-DecisionOf 1625 | Should -BeNullOrEmpty
            @($Requests | Where-Object { $_.Method -eq 'PATCH' }) | Should -BeNullOrEmpty
            (Get-BoardItem 8205).state | Should -Be 'Active'
            (Get-BoardItem 8205).title | Should -Be 'Decisione del Task 1625 non registrata: decisione non in Markdown'
            $Outcome.Status | Should -Be 'unchanged'
        }
    }

    Context 'Scenario: Un Task in coda ancora rifiutato per gli stessi motivi' {
        BeforeAll {
            Invoke-QueueRun @(Direct 1328 @(1626) '2025-12-12T10:00:00Z') @{
                1626 = @{ Description = '<div><br></div>'; Format = 'html'; PullRequests = @(1328) }
            } @(Rejection 8206 1626 'decisione tecnica mancante')
        }

        It 'Allora il work item non riceve né commento né modifica' {
            @($Requests | Where-Object { $_.Method -eq 'PATCH' }) | Should -BeNullOrEmpty
            @($Requests | Where-Object { $_.Method -eq 'POST' -and $_.Path -match '/wit/workitems/' }) | Should -BeNullOrEmpty
            @((Get-BoardItem 8206).comments) | Should -BeNullOrEmpty
        }

        It 'E l''esito è unchanged, senza pubblicazione, e il punto di partenza non si sposta' {
            $Outcome.Status | Should -Be 'unchanged'
            $Outcome.Publish | Should -BeFalse
            $Outcome.Lines | Should -Contain '- Task 1626 ancora in coda (PR 1328 di Negozio.Infra): work item 8206, decisione tecnica mancante'
            (Get-Text '.decisions-baseline').Trim() | Should -Be $Baseline
        }
    }

    Context 'Scenario: Un Task in coda rifiutato per un motivo diverso' {
        BeforeAll {
            Invoke-QueueRun @(Direct 1329 @(1627) '2025-12-11T10:00:00Z') @{
                1627 = @{ Description = "# Senza esito`n`n## Contesto e problema`n`nTesto.`n`n## Fattori decisionali`n`nUna regola.`n`n## Opzioni considerate`n`n- Una"; PullRequests = @(1329) }
            } @(Rejection 8207 1627)
        }

        It 'Allora il suo work item riceve il titolo con il nuovo motivo e un commento con i nuovi motivi' {
            $item = Get-BoardItem 8207
            $item.title | Should -BeLike "Decisione del Task 1627 non registrata: *sezione mancante 'Esito della decisione'*"
            $item.title | Should -Not -Match 'decisione non in Markdown'
            @($item.comments).Count | Should -Be 1
            [Net.WebUtility]::HtmlDecode(@($item.comments)[0]) | Should -Match "Motivi:.*sezione mancante 'Esito della decisione'"
            $item.state | Should -Be 'Active'
            $Outcome.Status | Should -Be 'rejected'
            $Outcome.WorkItems | Should -Be @(8207)
            Get-DecisionOf 1627 | Should -BeNullOrEmpty
        }
    }

    Context 'Scenario: Un Task con il work item chiuso non si riprende' {
        BeforeAll {
            Invoke-QueueRun @((Direct 1330 @(1628) '2025-12-10T10:00:00Z'), (Direct 1331 @(1629) '2025-12-10T11:00:00Z')) @{
                1628 = @{ Description = New-TaskAdr 'Chiuso a mano'; PullRequests = @(1330) }
                1629 = @{ Description = New-TaskAdr 'Rimosso a mano'; PullRequests = @(1331) }
            } @((Rejection 8208 1628 -State 'Closed'), (Rejection 8209 1629 -State 'Removed'))
        }

        It 'Allora il Task non viene ripreso' {
            Get-NewDecisions | Should -BeNullOrEmpty
            @($Requests | Where-Object { $_.Path -match '/wit/workitems/(1628|1629)$' }) | Should -BeNullOrEmpty
            $Outcome.Status | Should -Be 'unchanged'
        }
    }

    Context 'Scenario: La bozza riprende i Task in coda arrivati nel suo ramo' {
        BeforeAll {
            New-QueueRepository
            Set-RegistrationEnvironment 'Negozio.Infra'
            $routes = Set-Board @(@{ Repository = 'Negozio.Infra'; Id = 1332; Closed = '2025-12-20T10:00:00Z'; Target = 'staging'; WorkItems = @(1631) }) @{
                1631 = @{ Description = New-TaskAdr 'Arrivata in staging'; PullRequests = @(1332) }
            } @(Rejection 8211 1631)
            $routes["GET /$Project/_apis/git/repositories/Negozio.Infra/refs"] = @{ status = 200; body = @{ value = @(@{ name = 'refs/heads/staging' }) } }
            Set-AzureDevOpsRoutes $Stub $routes
            $env:TARGET_BRANCH = 'staging'
            $env:SOURCE_BRANCH = 'staging'
            $env:BASE_BRANCH = 'main'
            try { $script:Outcome = Invoke-Registration }
            finally { Remove-Item env:TARGET_BRANCH, env:SOURCE_BRANCH, env:BASE_BRANCH -ErrorAction SilentlyContinue }
        }

        It 'Allora la decisione del Task entra nel corpus della bozza' {
            $decision = @(Get-DecisionOf 1631)
            $decision.Count | Should -Be 1
            [IO.File]::ReadAllText($decision[0].FullName) | Should -Match "(?m)^date: 2025-12-20`n^task: 1631`n^pull-request: 1332$"
            $Outcome.Status | Should -Be 'registered'
            (Get-BoardItem 8211).state | Should -Be 'Closed'
        }
    }

    Context 'Scenario: Senza Task in coda il passo si comporta come prima' {
        BeforeAll {
            Invoke-QueueRun @((Direct 1300 @(1600)), (Direct 1306 @(1606))) @{
                1600 = @{ Description = New-TaskAdr 'Nella finestra' }
                1606 = @{ Description = '' }
            } @()
        }

        It 'Allora gli esiti sono quelli di oggi per le integrazioni della finestra' {
            $Outcome.Status | Should -Be 'rejected'
            $Outcome.Registered | Should -Be @('0004-nella-finestra')
            $Outcome.WorkItems | Should -Be @(9001)
            (Get-BoardItem 9001).title | Should -Be 'Decisione del Task 1606 non registrata: decisione tecnica mancante'
            @((Get-BoardItem 9001).tags) | Should -Be @('decision-rejected:1606')
            (Get-Text '.decisions-baseline').Trim() | Should -Not -Be $Baseline
            @($Requests | Where-Object { $_.Method -eq 'PATCH' }) | Should -BeNullOrEmpty
        }
    }
}

# Gli scenari del Bug 2415 «La documentazione apre Bug a posteriori e gira di notte: le verifiche vanno sulla PR» che
# riguardano la registrazione, con il testo dei criteri di accettazione: un It per ogni Allora e ogni E. La decisione
# del Task si verifica con la stessa funzione della verifica delle fonti della PR (ADR-2416); l'HTML passa da pandoc
# vero, e PANDOC_PATH evita lo scaricamento.
Describe 'Funzionalità: Le verifiche della documentazione stanno sulla PR' {
    BeforeAll {
        $script:Bug2415Repositories = [Collections.Generic.List[string]]::new()

        function Invoke-Bug2415Run([hashtable]$WorkItems) {
            $script:Repository = New-DecisionsRepository
            $Bug2415Repositories.Add($script:Repository.Root)
            Set-RegistrationEnvironment
            Set-Board @(Direct 1360 @(1660)) $WorkItems | Out-Null
            $script:Outcome = Invoke-Registration
            $script:Registered = @(Get-NewDecisions)
            $script:Content = if ($Registered) { [IO.File]::ReadAllText($Registered[0].FullName) -replace "`r`n", "`n" } else { '' }
        }
    }

    AfterAll {
        $Bug2415Repositories | ForEach-Object { Remove-Item -Recurse -Force $_ -ErrorAction SilentlyContinue }
    }

    Context 'Regola: La decisione di un Task si verifica con una sola funzione, sulla PR e nella registrazione' {

        Context 'Scenario: Senza il titolo nella decisione vale il titolo del Task' {
            BeforeAll {
                $adr = (New-TaskAdr 'Da togliere') -replace '^# Da togliere\n\n', ''
                Invoke-Bug2415Run @{ 1660 = @{ Title = 'Code durevoli per gli eventi'; Description = $adr } }
            }

            It 'Allora la decisione nel corpus ha come titolo il titolo del Task' {
                $Outcome.Status | Should -Be 'registered'
                $Registered.Name | Should -Be @('0004-code-durevoli-per-gli-eventi.md')
                $Content | Should -Match "(?m)\A---\n(.*\n)*?---\n\n# Code durevoli per gli eventi\n\n## Contesto e problema\n"
                @([regex]::Matches($Content, '(?m)^# ')).Count | Should -Be 1
            }
        }

        Context 'Scenario: La decisione in HTML entra nel corpus in Markdown' {
            BeforeAll {
                $html = '<div><h1>Code <b>durevoli</b></h1><h2>Contesto e problema</h2><p>Gli eventi si perdono.</p><h2>Fattori decisionali</h2><ul><li>Una regola del repository.</li></ul>' +
                '<h2>Opzioni considerate</h2><ul><li>Una coda</li><li>Una tabella</li></ul><h2>Esito della decisione</h2><p>Si sceglie <span style="color:red">la coda</span> &amp; il suo ritentativo.</p></div>'
                Invoke-Bug2415Run @{ 1660 = @{ Title = 'Titolo del Task'; Description = $html; Format = 'html' } }
            }

            It 'Allora il corpus riceve la decisione convertita in Markdown, con data, Task e PR nel frontmatter' {
                $Outcome.Status | Should -Be 'registered'
                $Registered.Name | Should -Be @('0004-code-durevoli.md')
                $Content | Should -Match "\A---\nstatus: accepted\nversion: 1\ndate: 2026-02-01\ntask: 1660\npull-request: 1360\n---\n\n# Code \*\*durevoli\*\*\n"
                $Content | Should -Match '(?m)^## Fattori decisionali$'
                $Content | Should -Match '(?m)^- Una coda$'
                $Content | Should -Match '(?m)^Si sceglie la coda & il suo ritentativo\.$'
                $Content | Should -Not -Match '<'
            }
        }
    }
}