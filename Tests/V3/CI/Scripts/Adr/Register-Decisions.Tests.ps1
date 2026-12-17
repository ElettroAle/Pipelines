# SPDX-License-Identifier: Apache-2.0

#Requires -Modules Pester

<#
.SYNOPSIS
    Test Pester per V3/CI/Scripts/Adr/Register-Decisions.ps1 e DecisionRegistration.ps1

.DESCRIPTION
    Ogni test costruisce il repository delle decisioni, con un bare repo come origin e il punto di
    partenza registrato su 'main', e una board locale (Fixtures/AzureDevOpsStub.ps1) con le PR dei
    repository sorgente, i loro Task e, dove serve, work item aperti che la registrazione non deve toccare. La
    registrazione gira nel checkout come in pipeline e non salva commit.
#>

BeforeAll {
    . "$PSScriptRoot/Fixtures/AzureDevOpsStub.ps1"
    $script:EntryScript = Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Scripts/Adr/Register-Decisions.ps1"
    $script:PendingScript = Join-Path (Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Scripts/Adr") 'Test-PendingDecisions.ps1'
    $script:StepsDirectory = Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Common/Steps"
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

    # Le richieste che creano, modificano, chiudono o cercano work item.
    function Get-WorkItemWrites {
        return @(Get-AzureDevOpsRequests $Stub | Where-Object { $_.Method -in 'POST', 'PATCH', 'DELETE' -or $_.Path -like '*/wit/wiql' })
    }

    function Direct([int]$Id, [int[]]$WorkItems, [string]$Closed = '2026-02-01T10:00:00Z') {
        return @{ Repository = 'Negozio.Infra'; Id = $Id; Closed = $Closed; WorkItems = $WorkItems }
    }

    function Promotion([int]$Id, [object[]]$Merged, [string]$Closed = '2026-02-01T10:00:00Z', [string]$Source = 'dev') {
        return @{ Repository = 'Negozio.Api'; Id = $Id; Closed = $Closed; DevelopmentBranch = 'dev'; Source = $Source; Merged = $Merged }
    }

    function Get-PendingFile {
        $path = Join-Path $script:Repository.Work '.decisions-pending'
        if (-not (Test-Path -LiteralPath $path)) { return $null }
        return @([IO.File]::ReadAllText($path) | ConvertFrom-Json)
    }

    function Invoke-PendingVerification([hashtable]$Environment = @{}) {
        $saved = @{}
        foreach ($name in $Environment.Keys) { $saved[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $Environment[$name]) }
        Push-Location $script:Repository.Work
        try { $output = & pwsh -NoProfile -File $PendingScript 2>&1 | ForEach-Object { "$_" } }
        finally {
            Pop-Location
            foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
        }
        return @{ ExitCode = $LASTEXITCODE; Output = $output -join "`n" }
    }

    # La PR del documento porta il checkout nel ramo di base: la run successiva ne legge punto di partenza e attese.
    function Complete-RunPullRequest {
        Invoke-Git $script:Repository.Work add -A | Out-Null
        if (-not (Invoke-Git $script:Repository.Work status --porcelain)) { return }
        Invoke-Git $script:Repository.Work commit -q -m 'docs: document updated from the source repositories' | Out-Null
        Invoke-Git $script:Repository.Work push -q origin main | Out-Null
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

    It 'mette in attesa il Task per <motivo>, con la sua integrazione, e sposta il punto di partenza' -ForEach @(
        @{ motivo = 'decisione tecnica mancante'; Description = ''; Format = 'markdown' }
        @{ motivo = "sezione mancante 'Fattori decisionali'"; Description = '<h2>Contesto e problema</h2><p>Testo.</p><h2>Opzioni considerate</h2><h2>Esito della decisione</h2>'; Format = 'html' }
        @{ motivo = "la decisione sostituita '0042-inesistente' non e' una decisione accettata del corpus"; Description = "# Sostituisce nulla`n`n## Contesto e problema`n`nTesto.`n`n## Fattori decisionali`n`nUna regola.`n`n## Opzioni considerate`n`n- Una`n`n## Esito della decisione`n`nUna.`n`nSostituisce 0042-inesistente."; Format = 'markdown' }
        @{ motivo = "sezione mancante 'Esito della decisione'"; Description = "# Senza esito`n`n## Contesto e problema`n`nTesto.`n`n## Fattori decisionali`n`nUna regola.`n`n## Opzioni considerate`n`n- Una"; Format = 'markdown' }
    ) {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @(Direct 1306 @(1606)) @{ 1606 = @{ Description = $Description; Format = $Format } } | Out-Null

        $outcome = Invoke-Registration

        $outcome.Status | Should -Be 'pending'
        $outcome.Publish | Should -BeTrue
        $outcome.Rejected.Task | Should -Be @(1606)
        $outcome.Rejected[0].Integration | Should -Be 'PR 1306 di Negozio.Infra'
        $outcome.Rejected[0].Reasons -join '; ' | Should -BeLike "*$motivo*"
        Get-NewDecisions | Should -BeNullOrEmpty
        Invoke-Git $script:Repository.Work status --porcelain -- docs/decisions | Should -BeNullOrEmpty
        Get-WorkItemWrites | Should -BeNullOrEmpty
        (Get-Text '.decisions-baseline').Trim() | Should -Not -Be $Baseline
        $pending = Get-PendingFile
        $pending.task | Should -Be @(1606)
        $pending[0].repository | Should -Be 'Negozio.Infra'
        $pending[0].pullRequest | Should -Be 1306
        $pending[0].reasons -join '; ' | Should -BeLike "*$motivo*"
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
        $outcome.Status | Should -Be 'pending'
        $outcome.Registered | Should -Be @('0004-notifiche-in-staging')
        $outcome.Rejected.Task | Should -Be @(1606)
        $outcome.Rejected[0].Integration | Should -Be 'PR 1306 di Negozio.Infra'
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

    It 'come passo della pipeline scrive nel checkout senza chiedere una PR e riesce, avvisando del Task respinto e dei motivi' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @((Direct 1300 @(1600)), (Direct 1306 @(1606))) @{ 1600 = @{ Description = New-TaskAdr 'Entra' }; 1606 = @{ Description = '' } } | Out-Null

        Push-Location $script:Repository.Work
        try { $output = & pwsh -NoProfile -File $EntryScript 2>&1 | ForEach-Object { "$_" } }
        finally { Pop-Location }

        $LASTEXITCODE | Should -Be 0
        ($output -join "`n") | Should -Not -Match 'task\.setvariable|SucceededWithIssues|type=error'
        ($output -join "`n") | Should -Match ([regex]::Escape('type=warning]Decisione del Task 1606 non registrata (PR 1306 di Negozio.Infra): decisione tecnica mancante'))
        @(Get-NewDecisions).Name | Should -Be @('0004-entra.md')
        Get-WorkItemWrites | Should -BeNullOrEmpty
    }

    It 'come passo della pipeline chiude con successo quando ogni decisione entra' {
        $script:Repository = New-DecisionsRepository
        Set-RegistrationEnvironment
        Set-Board @(Direct 1300 @(1600)) @{ 1600 = @{ Description = New-TaskAdr 'Entra' } } | Out-Null

        Push-Location $script:Repository.Work
        try { $output = & pwsh -NoProfile -File $EntryScript 2>&1 | ForEach-Object { "$_" } }
        finally { Pop-Location }

        $LASTEXITCODE | Should -Be 0
        ($output -join "`n") | Should -Match '0004-entra: Task 1600, PR 1300 di Negozio.Infra'
    }

    It 'con gli stessi Task in attesa e nessuna decisione nuova lascia il checkout com''era' {
        $pending = '[{"task":1608,"repository":"Negozio.Api","branch":"main","pullRequest":1308,"promotion":1408,"closed":"2026-02-01T10:00:00.0000000Z","reasons":["decisione tecnica mancante"]}]'
        $script:Repository = New-DecisionsRepository @{ '.decisions-pending' = "$pending`n" }
        Set-RegistrationEnvironment
        Set-Board @() @{ 1608 = @{ Description = '' } } | Out-Null

        $outcome = Invoke-Registration

        $outcome.Status | Should -Be 'unchanged'
        $outcome.Publish | Should -BeFalse
        $outcome.Rejected.Integration | Should -Be @('PR 1308 di Negozio.Api, promossa con la PR 1408')
        Invoke-Git $script:Repository.Work status --porcelain | Should -BeNullOrEmpty
        [IO.File]::ReadAllText((Join-Path $script:Repository.Root 'description.md')) | Should -Match ([regex]::Escape('- Task 1608 (PR 1308 di Negozio.Api, promossa con la PR 1408): decisione tecnica mancante'))
    }

    It 'la verifica delle attese nomina ogni Task del file, e nessuno senza file o con il file vuoto' {
        $script:Repository = New-DecisionsRepository
        $path = Join-Path $script:Repository.Work 'attese.json'
        [IO.File]::WriteAllText($path, '[{"task":1609,"repository":"Negozio.Api","branch":"main","pullRequest":1309,"promotion":1409,"closed":"2026-02-01T10:00:00Z","reasons":["uno","due"]}]')
        Push-Location $script:Repository.Work
        try {
            Get-PendingDecisionIssues 'attese.json' | Should -Be @('Decisione del Task 1609 non registrata (PR 1309 di Negozio.Api, promossa con la PR 1409): uno; due')
            [IO.File]::WriteAllText($path, "  `n")
            Get-PendingDecisionIssues 'attese.json' | Should -BeNullOrEmpty
            Get-PendingDecisionIssues 'assente.json' | Should -BeNullOrEmpty
            [IO.File]::WriteAllText($path, '{ non json')
            { Get-PendingDecisionIssues 'attese.json' } | Should -Throw
        }
        finally { Pop-Location }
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

# Gli scenari del Bug 2415 «La documentazione non apre work item» che riguardano la registrazione, con il testo dei
# criteri di accettazione: un It per ogni Allora e ogni E. La decisione respinta resta in attesa e la run fallisce
# nella verifica delle attese, dopo la PR del documento; la board locale conserva le richieste: nessuna crea,
# modifica, chiude o cerca work item.
Describe 'Funzionalità: La documentazione non apre work item e un passo che non riesce fa fallire la run' {
    BeforeAll {
        $script:NoWorkItemRepositories = [Collections.Generic.List[string]]::new()

        function New-NoWorkItemRepository {
            $script:Repository = New-DecisionsRepository
            $NoWorkItemRepositories.Add($script:Repository.Root)
            Set-RegistrationEnvironment
        }

        function Invoke-EntryScript {
            Push-Location $script:Repository.Work
            try { $output = & pwsh -NoProfile -File $EntryScript 2>&1 | ForEach-Object { "$_" } }
            finally { Pop-Location }
            return @{ ExitCode = $LASTEXITCODE; Output = $output -join "`n" }
        }

        $script:InvalidDecision = "# Senza esito`n`n## Contesto e problema`n`nTesto.`n`n## Fattori decisionali`n`nUna regola.`n`n## Opzioni considerate`n`n- Una"
    }

    AfterAll {
        $NoWorkItemRepositories | ForEach-Object { Remove-Item -Recurse -Force $_ -ErrorAction SilentlyContinue }
    }

    Context 'Scenario: Una decisione non valida arrivata nel ramo di integrazione fa fallire la run' {
        BeforeAll {
            New-NoWorkItemRepository
            Set-Board @(Direct 1370 @(1670)) @{ 1670 = @{ Description = $InvalidDecision } } -OpenWorkItems @(@{ Id = 8270; Title = 'Decisione del Task 1670 non registrata: decisione tecnica mancante'; Tags = @('decision-rejected:1670') }) | Out-Null
            $script:Run = Invoke-EntryScript
            $script:Writes = @(Get-WorkItemWrites)
            $script:Verification = Invoke-PendingVerification
        }

        It 'Allora il passo fallisce e nomina il Task e i motivi' {
            $Run.ExitCode | Should -Be 0 -Because 'la registrazione mette in attesa il Task e lascia uscire il documento'
            $Verification.ExitCode | Should -Be 1
            $Verification.Output | Should -Match ([regex]::Escape("##vso[task.logissue type=error]Decisione del Task 1670 non registrata (PR 1370 di Negozio.Infra): sezione mancante 'Esito della decisione'"))
        }

        It 'E nessun work item viene creato, modificato o chiuso' {
            $Writes | Should -BeNullOrEmpty
            $item = Get-AzureDevOpsBoard $Stub | Where-Object id -EQ 8270
            $item.state | Should -Be 'Active'
            @($item.comments) | Should -BeNullOrEmpty
            @(Get-AzureDevOpsBoard $Stub).Count | Should -Be 1
        }

        It 'E il Task resta in attesa per la run successiva' {
            (Get-PendingFile).task | Should -Be @(1670)
            Get-NewDecisions | Should -BeNullOrEmpty
        }
    }

    Context 'Scenario: Il Task corretto entra alla run successiva' {
        BeforeAll {
            New-NoWorkItemRepository
            Set-Board @(Direct 1371 @(1671)) @{ 1671 = @{ Description = $InvalidDecision } } | Out-Null
            $script:Failed = Invoke-Registration
            Set-Board @(Direct 1371 @(1671)) @{ 1671 = @{ Description = New-TaskAdr 'Corretta nel Task' } } | Out-Null
            $script:Outcome = Invoke-Registration
        }

        It 'Allora la decisione entra nel corpus e il punto di partenza avanza' {
            $Failed.Status | Should -Be 'pending'
            $Outcome.Status | Should -Be 'registered'
            @(Get-NewDecisions).Name | Should -Be @('0004-corretta-nel-task.md')
            Get-Text 'docs/decisions/0004-corretta-nel-task.md' | Should -Match "(?m)^task: 1671`n^pull-request: 1371$"
            (Get-Text '.decisions-baseline').Trim() | Should -Not -Be $Baseline
        }
    }

    Context 'Scenario: La registrazione non legge work item di rifiuto' {
        BeforeAll {
            New-NoWorkItemRepository
            Set-Board @((Direct 1372 @(1672)), (Direct 1373 @(1673) '2025-12-20T10:00:00Z')) @{
                1672 = @{ Description = New-TaskAdr 'Nella finestra' }
                1673 = @{ Description = New-TaskAdr 'Prima del punto di partenza'; PullRequests = @(1373) }
            } -OpenWorkItems @(@{ Id = 8273; Title = 'Decisione del Task 1673 non registrata: decisione tecnica mancante'; Tags = @('decision-rejected:1673') }) | Out-Null
            $script:Outcome = Invoke-Registration
            $script:Requests = @(Get-AzureDevOpsRequests $Stub)
        }

        It "Allora la registrazione esamina solo le integrazioni fra il punto di partenza e l'istante della run" {
            $Outcome.Status | Should -Be 'registered'
            $Outcome.Registered | Should -Be @('0004-nella-finestra')
            @($Requests | Where-Object Path -Like '*/wit/wiql') | Should -BeNullOrEmpty
            @($Requests | Where-Object Path -Like '*/wit/workitems/1673') | Should -BeNullOrEmpty
            @($Requests | Where-Object Path -Like '*/git/pullrequests/1373') | Should -BeNullOrEmpty
            $Requests | Where-Object Path -Like '*/pullrequests' | ForEach-Object { [uri]::UnescapeDataString($_.Query) } | Should -Match ([regex]::Escape("minTime=$(([DateTimeOffset]$Baseline).ToString('o'))"))
        }
    }
}

# Gli scenari del difetto «La registrazione delle decisioni prende i Task dei back-merge e una decisione respinta
# blocca tutto il documento», dal comportamento atteso: un It per ogni Allora e ogni E. Il back-merge e la PR dal ramo
# principale sono PR verso il ramo di sviluppo contenute nella promozione; il file di attesa passa da una run
# all'altra con la PR del documento, che qui porta il checkout nel ramo di base dell'origin.
Describe 'Funzionalità: Solo il lavoro dei rami di lavoro, e una decisione respinta non blocca il documento' {
    BeforeAll {
        $script:PendingRepositories = [Collections.Generic.List[string]]::new()

        function New-PendingRepository([hashtable]$Files = @{}) {
            $script:Repository = New-DecisionsRepository $Files
            $PendingRepositories.Add($script:Repository.Root)
            Set-RegistrationEnvironment
        }

        function Get-RequestedPaths {
            return @(Get-AzureDevOpsRequests $Stub | ForEach-Object Path)
        }

        $script:InvalidDecision = "# Senza esito`n`n## Contesto e problema`n`nTesto.`n`n## Fattori decisionali`n`nUna regola.`n`n## Opzioni considerate`n`n- Una"
    }

    AfterAll {
        $PendingRepositories | ForEach-Object { Remove-Item -Recurse -Force $_ -ErrorAction SilentlyContinue }
    }

    Context 'Scenario: Una promozione che contiene un back-merge porta solo il lavoro dei rami di lavoro' {
        BeforeAll {
            New-PendingRepository
            Set-Board @(Promotion 1400 @(@{ Id = 1300; WorkItems = @(1600) }, @{ Id = 1310; WorkItems = @(1610); Source = 'staging' }) -Source 'staging') @{
                1600 = @{ Description = New-TaskAdr 'Lavoro dal ramo di lavoro' }
                1610 = @{ Description = '' }
            } | Out-Null
            $script:Outcome = Invoke-Registration
            $script:Paths = Get-RequestedPaths
        }

        It 'Allora la decisione del Task della PR dal ramo di lavoro entra nel corpus' {
            $Outcome.Status | Should -Be 'registered'
            @(Get-NewDecisions).Name | Should -Be @('0004-lavoro-dal-ramo-di-lavoro.md')
            Get-Text 'docs/decisions/0004-lavoro-dal-ramo-di-lavoro.md' | Should -Match "(?m)^task: 1600`n^pull-request: 1300`n^promotion: 1400$"
        }

        It 'E il back-merge dal ramo sorgente della promozione non porta Task' {
            $Paths | Should -Not -Contain "/$Project/_apis/git/repositories/Negozio.Api/pullRequests/1310/workitems"
            $Paths | Should -Not -Contain "/$Project/_apis/wit/workitems/1610"
            Get-PendingFile | Should -BeNullOrEmpty
        }
    }

    Context 'Scenario: Una promozione verso main che contiene un back-merge da main verso il ramo di sviluppo non porta i suoi Task' {
        BeforeAll {
            New-PendingRepository
            $routes = Set-Board @(Promotion 1402 @(@{ Id = 1330; WorkItems = @(1630) }, @{ Id = 1331; WorkItems = @(1631); Source = 'main' }) -Source 'staging') @{
                1630 = @{ Description = New-TaskAdr 'Lavoro promosso in main' }
                1631 = @{ Description = '' }
            }
            $script:Routes = $routes
            $script:Outcome = Invoke-Registration
            $script:Paths = Get-RequestedPaths
            $script:BackMerge = (Get-AzureDevOpsRequests $Stub | Where-Object Path -EQ "/$Project/_apis/git/pullrequests/1331" | Select-Object -First 1)
        }

        It 'Allora solo la decisione del Task della PR dal ramo di lavoro entra nel corpus' {
            $Outcome.Status | Should -Be 'registered'
            @(Get-NewDecisions).Name | Should -Be @('0004-lavoro-promosso-in-main.md')
        }

        It 'E il back-merge da refs/heads/main non porta Task' {
            $BackMerge | Should -Not -BeNullOrEmpty -Because 'la PR del back-merge si legge, con il suo ramo sorgente'
            $Routes["GET /$Project/_apis/git/pullrequests/1331"].body.sourceRefName | Should -Be 'refs/heads/main'
            $Routes["GET /$Project/_apis/git/pullrequests/1331"].body.targetRefName | Should -Be 'refs/heads/dev'
            $Paths | Should -Not -Contain "/$Project/_apis/git/repositories/Negozio.Api/pullRequests/1331/workitems"
            $Paths | Should -Not -Contain "/$Project/_apis/wit/workitems/1631"
            Get-PendingFile | Should -BeNullOrEmpty
        }
    }

    Context 'Scenario: Una PR dal ramo principale verso il ramo di sviluppo non porta Task' {
        BeforeAll {
            New-PendingRepository
            $routes = New-AzureDevOpsRoutes $Project @(Promotion 1401 @(@{ Id = 1320; WorkItems = @(1620); Source = 'main' }, @{ Id = 1321; WorkItems = @(1621); Source = 'dev' }) -Source 'dev') @{
                1620 = @{ Description = '' }
                1621 = @{ Description = '' }
            } @('Negozio.Infra')
            $routes["GET /$Project/_apis/git/repositories/Negozio.Api/refs"] = @{ status = 200; body = @{ value = @(@{ name = 'refs/heads/staging' }) } }
            $routes["GET /$Project/_apis/git/repositories/Negozio.Infra/refs"] = @{ status = 200; body = @{ value = @() } }
            Set-AzureDevOpsRoutes $Stub $routes
            $env:SOURCE_BRANCH = 'staging'
            $env:TARGET_BRANCH = 'staging'
            try { $script:Outcome = Invoke-Registration }
            finally { Remove-Item env:SOURCE_BRANCH, env:TARGET_BRANCH -ErrorAction SilentlyContinue }
            $script:Paths = Get-RequestedPaths
        }

        It 'Allora nessun Task della PR dal ramo principale o dal ramo di sviluppo si legge' {
            $Outcome.Status | Should -Be 'unchanged'
            $Paths | Should -Not -Contain "/$Project/_apis/wit/workitems/1620"
            $Paths | Should -Not -Contain "/$Project/_apis/wit/workitems/1621"
            Get-PendingFile | Should -BeNullOrEmpty
            (Get-Text '.decisions-baseline').Trim() | Should -Be $Baseline
        }
    }

    Context 'Scenario: Un Task respinto non blocca le decisioni valide' {
        BeforeAll {
            New-PendingRepository
            Set-Board @((Direct 1306 @(1606) '2026-02-01T08:00:00Z'), (Direct 1300 @(1600))) @{
                1600 = @{ Description = New-TaskAdr 'Decisione valida' }
                1606 = @{ Description = $InvalidDecision }
            } | Out-Null
            Push-Location $script:Repository.Work
            try { $script:Output = (& pwsh -NoProfile -File $EntryScript 2>&1 | ForEach-Object { "$_" }) -join "`n"; $script:ExitCode = $LASTEXITCODE }
            finally { Pop-Location }
        }

        It 'Allora la decisione valida entra nel corpus' {
            @(Get-NewDecisions).Name | Should -Be @('0004-decisione-valida.md')
        }

        It 'E il punto di partenza avanza' {
            (Get-Text '.decisions-baseline').Trim() | Should -Not -Be $Baseline
        }

        It 'E il Task respinto resta in attesa con la sua integrazione e i motivi' {
            $pending = Get-PendingFile
            $pending.task | Should -Be @(1606)
            $pending[0].repository | Should -Be 'Negozio.Infra'
            $pending[0].pullRequest | Should -Be 1306
            ([DateTimeOffset]$pending[0].closed).UtcDateTime | Should -Be ([DateTimeOffset]'2026-02-01T08:00:00Z').UtcDateTime
            $pending[0].reasons | Should -Be @("sezione mancante 'Esito della decisione'")
        }

        It 'E il passo della registrazione riesce e avvisa del Task in attesa' {
            $ExitCode | Should -Be 0 -Because $Output
            $Output | Should -Match ([regex]::Escape("##vso[task.logissue type=warning]Decisione del Task 1606 non registrata (PR 1306 di Negozio.Infra): sezione mancante 'Esito della decisione'"))
        }

        It 'E la descrizione della PR del documento nomina la decisione registrata e il Task in attesa' {
            $description = [IO.File]::ReadAllText((Join-Path $script:Repository.Root 'description.md'))
            $description | Should -Match '0004-decisione-valida: Task 1600, PR 1300 di Negozio.Infra'
            $description | Should -Match ([regex]::Escape("Task 1606 (PR 1306 di Negozio.Infra): sezione mancante 'Esito della decisione'"))
        }
    }

    Context 'Scenario: Un Task in attesa corretto entra alla run successiva' {
        BeforeAll {
            New-PendingRepository
            $integrations = @((Direct 1371 @(1671)), (Direct 1372 @(1672) '2026-02-02T10:00:00Z'))
            Set-Board $integrations @{ 1671 = @{ Description = $InvalidDecision }; 1672 = @{ Description = $InvalidDecision } } | Out-Null
            $script:First = Invoke-Registration
            Complete-RunPullRequest
            Set-Board $integrations @{ 1671 = @{ Description = New-TaskAdr 'Corretta dopo' }; 1672 = @{ Description = $InvalidDecision } } | Out-Null
            $script:Second = Invoke-Registration
            $script:SecondPending = Get-PendingFile
            $script:SecondPaths = Get-RequestedPaths
            Complete-RunPullRequest
            Set-Board $integrations @{ 1671 = @{ Description = New-TaskAdr 'Corretta dopo' }; 1672 = @{ Description = New-TaskAdr 'Corretta per ultima' } } | Out-Null
            $script:Third = Invoke-Registration
        }

        It 'Allora la decisione del Task corretto entra nel corpus con la sua integrazione' {
            $First.Status | Should -Be 'pending'
            $Second.Status | Should -Be 'pending'
            $Second.Registered | Should -Be @('0004-corretta-dopo')
            Get-Text 'docs/decisions/0004-corretta-dopo.md' | Should -Match "(?m)^date: 2026-02-01`n^task: 1671`n^pull-request: 1371$"
            $SecondPaths | Where-Object { $_ -like '*/pullRequests/*/workitems' } | Should -BeNullOrEmpty -Because 'le integrazioni sono prima del punto di partenza nuovo'
        }

        It 'E il Task registrato esce dal file di attesa, e quello ancora respinto resta' {
            $SecondPending.task | Should -Be @(1672)
        }

        It 'E il file di attesa rimasto vuoto si cancella' {
            $Third.Status | Should -Be 'registered'
            $Third.Registered | Should -Be @('0005-corretta-per-ultima')
            Test-Path (Join-Path $script:Repository.Work '.decisions-pending') | Should -BeFalse
        }
    }

    Context 'Scenario: La bozza riprova i Task in attesa del ramo di base' {
        BeforeAll {
            $pending = '[{"task":1690,"repository":"Negozio.Infra","branch":"main","pullRequest":1390,"promotion":null,"closed":"2026-02-01T10:00:00Z","reasons":["decisione tecnica mancante"]}]'
            New-PendingRepository @{ '.decisions-pending' = "$pending`n" }
            Set-Board @() @{ 1690 = @{ Description = New-TaskAdr 'Ripresa dalla bozza' } } | Out-Null
            Remove-Item (Join-Path $script:Repository.Work '.decisions-pending') -Force
            $env:TARGET_BRANCH = 'staging'
            $env:SOURCE_BRANCH = 'main'
            try { $script:Outcome = Invoke-Registration }
            finally { Remove-Item env:TARGET_BRANCH, env:SOURCE_BRANCH -ErrorAction SilentlyContinue }
        }

        It 'Allora la bozza registra la decisione del Task in attesa nel ramo di base' {
            $Outcome.Status | Should -Be 'registered'
            @(Get-NewDecisions).Name | Should -Be @('0004-ripresa-dalla-bozza.md')
            Get-Text 'docs/decisions/0004-ripresa-dalla-bozza.md' | Should -Match "(?m)^task: 1690`n^pull-request: 1390$"
            Test-Path (Join-Path $script:Repository.Work '.decisions-pending') | Should -BeFalse
        }
    }

    Context 'Scenario: La run che lascia Task in attesa fallisce dopo la PR del documento' {
        BeforeAll {
            New-PendingRepository
        }

        It 'Allora la verifica fallisce con un errore per ogni Task in attesa, con integrazione e motivi' {
            $entries = '[{"task":1680,"repository":"Negozio.Infra","branch":"main","pullRequest":1380,"promotion":null,"closed":"2026-02-01T10:00:00Z","reasons":["decisione tecnica mancante"]},' +
            '{"task":1681,"repository":"Negozio.Api","branch":"main","pullRequest":1381,"promotion":1481,"closed":"2026-02-01T10:00:00Z","reasons":["sezione mancante ''Fattori decisionali''","sezione mancante ''Esito della decisione''"]}]'
            [IO.File]::WriteAllText((Join-Path $script:Repository.Work '.decisions-pending'), "$entries`n")

            $run = Invoke-PendingVerification

            $run.ExitCode | Should -Be 1
            $errors = @($run.Output -split "`n" | Where-Object { $_ -like '##vso`[task.logissue type=error`]*' })
            $errors | Should -Be @(
                "##vso[task.logissue type=error]Decisione del Task 1680 non registrata (PR 1380 di Negozio.Infra): decisione tecnica mancante"
                "##vso[task.logissue type=error]Decisione del Task 1681 non registrata (PR 1381 di Negozio.Api, promossa con la PR 1481): sezione mancante 'Fattori decisionali'; sezione mancante 'Esito della decisione'"
            )
        }

        It 'E con il file di attesa vuoto o assente la verifica passa' {
            [IO.File]::WriteAllText((Join-Path $script:Repository.Work '.decisions-pending'), '')
            (Invoke-PendingVerification).ExitCode | Should -Be 0
            [IO.File]::WriteAllText((Join-Path $script:Repository.Work '.decisions-pending'), "[]`n")
            (Invoke-PendingVerification).ExitCode | Should -Be 0
            Remove-Item (Join-Path $script:Repository.Work '.decisions-pending') -Force
            (Invoke-PendingVerification).ExitCode | Should -Be 0
            $other = Join-Path $script:Repository.Work 'registri/attese.json'
            New-Item -ItemType Directory -Force (Split-Path $other) | Out-Null
            [IO.File]::WriteAllText($other, '[{"task":1682,"repository":"Negozio.Infra","branch":"main","pullRequest":1382,"promotion":null,"closed":"2026-02-01T10:00:00Z","reasons":["decisione tecnica mancante"]}]')
            (Invoke-PendingVerification @{ ADR_REGISTER_PENDING = 'registri/attese.json' }).Output | Should -Match 'Task 1682'
        }

        It 'E la verifica e la registrazione leggono lo stesso file di attesa, accanto al punto di partenza' {
            $Register = [IO.File]::ReadAllText((Join-Path $StepsDirectory 'adr-register.yaml')) -replace "`r`n", "`n"
            $Verify = Join-Path $StepsDirectory 'adr-pending-verify.yaml'
            Test-Path $Verify | Should -BeTrue -Because 'la verifica dei Task in attesa e'' uno step template della libreria'
            $Verify = [IO.File]::ReadAllText($Verify) -replace "`r`n", "`n"
            foreach ($template in $Register, $Verify) {
                $template | Should -Match "(?m)^  - name: pendingFile`n    type: string`n    default: '\.decisions-pending'$"
                $template | Should -Match '(?m)^      ADR_REGISTER_PENDING: \$\{\{ parameters\.pendingFile \}\}$'
            }
            $Verify | Should -Match ([regex]::Escape("filePath: '`${{ parameters.templatesDirectory }}/V3/CI/Scripts/Adr/Test-PendingDecisions.ps1'"))
            $Verify | Should -Match "(?m)^      workingDirectory: '\$\(Build\.SourcesDirectory\)'$"
        }
    }
}
