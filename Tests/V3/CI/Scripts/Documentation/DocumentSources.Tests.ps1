# SPDX-License-Identifier: Apache-2.0

#Requires -Modules Pester

<#
.SYNOPSIS
    Test Pester per V3/CI/Scripts/Documentation/DocumentSources.ps1, Write-DocumentSources.ps1,
    Promote-Documentation.ps1 e Test-DocumentSources.ps1

.DESCRIPTION
    Ogni prova costruisce il repository del documento, con un bare repo come origin, il ramo principale e il ramo
    di bozza, un repository sorgente con il suo origin e i checkout delle run, e il repository dei template con il
    suo origin e i checkout delle run. La PR della run si apre con Publish-PullRequest.ps1 verso l'endpoint locale di
    Azure Repos (../AzureRepos/Fixtures/AzureReposStub.ps1); il modello linguistico e' l'endpoint finto delle prove
    dei moduli, che conta le richieste. Gli script girano come in pipeline, in un processo a parte.
#>

BeforeAll {
    . "$PSScriptRoot/../Common/Fixtures/Documentation/DocumentationFixture.ps1"
    . "$PSScriptRoot/../LanguageModel/Fixtures/ModelEndpointStub.ps1"
    . "$PSScriptRoot/../../../../../V3/CI/Scripts/Documentation/DocumentSources.ps1"
    $Scripts = Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Scripts"
    $Templates = Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Common/Steps"

    $script:StubState = Join-Path ([IO.Path]::GetTempPath()) "pester-document-pr-$(New-Guid)"
    New-Item -ItemType Directory -Path $StubState | Out-Null
    $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
    $script:StubEndpoint = "http://127.0.0.1:$port"
    $stubScript = Resolve-Path "$PSScriptRoot/../AzureRepos/Fixtures/AzureReposStub.ps1"
    $script:Stub = Start-ThreadJob -ArgumentList $StubEndpoint, $StubState, "$stubScript" -ScriptBlock {
        param($Endpoint, $State, $Script)
        & $Script $Endpoint $State
    }
    $script:Model = Start-ModelEndpoint
    $script:Workspaces = [Collections.Generic.List[string]]::new()
    $script:Source = 'Negozio.Notifier'
    $script:TemplatesRepository = 'Pipelines'
    $script:Generated = 'docs/architecture/c4/generated'
    $script:NotifierModel = "$Generated/containers/negozio-notifier.dsl"
    $script:WorkerModel = "$Generated/containers/negozio-worker.dsl"
    $script:Page = 'docs/architecture/05_building_block_view.md'

    function Reset-Stub {
        Get-ChildItem $StubState -File | Remove-Item -Force
    }

    function Get-StubRequests {
        return @(Get-ChildItem $StubState -Filter 'request-*.json' | ForEach-Object { Get-Content -Raw $_.FullName | ConvertFrom-Json })
    }

    function Invoke-Git([string]$Directory) {
        $output = git -C $Directory -c user.name=t -c user.email=t@t -c core.autocrlf=false @args 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git ${args}: $output" }
        return $output
    }

    function New-Workspace([string]$Name) {
        $path = Join-Path ([IO.Path]::GetTempPath()) "pester-document-$Name-$(New-Guid)"
        New-Item -ItemType Directory -Path $path | Out-Null
        $Workspaces.Add($path)
        return $path
    }

    function Write-Files([string]$Directory, [System.Collections.IDictionary]$Files) {
        foreach ($path in $Files.Keys) {
            $file = Join-Path $Directory $path
            if ($null -eq $Files[$path]) { Remove-Item -Force $file -ErrorAction SilentlyContinue; continue }
            New-Item -ItemType Directory -Force -Path (Split-Path $file) | Out-Null
            [IO.File]::WriteAllText($file, ($Files[$path] -replace "`r`n", "`n"))
        }
    }

    function Save-Files([string]$Directory, [System.Collections.IDictionary]$Files, [string]$Message) {
        Write-Files $Directory $Files
        Invoke-Git $Directory add -A | Out-Null
        Invoke-Git $Directory commit -q --allow-empty -m $Message | Out-Null
    }

    function New-Clone([string]$Origin, [string]$Branch, [string]$Directory) {
        git -c core.autocrlf=false clone -q -b $Branch $Origin $Directory 2>&1 | Out-Null
        Invoke-Git $Directory config core.autocrlf false | Out-Null
        return $Directory
    }

    function Get-OriginFile([string]$Origin, [string]$Branch, [string]$Path) {
        return (git -C $Origin show "${Branch}:$Path" 2>$null) -join "`n"
    }

    function Invoke-Script([string]$Path, [string]$Directory, [hashtable]$Environment) {
        $previous = @{}
        foreach ($name in $Environment.Keys) {
            $previous[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $Environment[$name])
        }
        Push-Location $Directory
        try {
            $output = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $Path 2>&1
            return @{ ExitCode = $LASTEXITCODE; Output = (@($output | ForEach-Object { "$_" }) -join "`n") }
        }
        finally {
            Pop-Location
            foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name]) }
        }
    }

    function Get-PipelineEnvironment([hashtable]$Overrides = @{}) {
        $environment = @{
            SYSTEM_COLLECTIONURI         = "$StubEndpoint/"
            SYSTEM_TEAMPROJECT           = 'Progetto'
            SYSTEM_ACCESSTOKEN           = ''
            GATE_MODE                    = ''
            DRAFT_BRANCH                 = 'staging'
            TARGET_BRANCH                = 'main'
            SOURCE_BRANCH                = ''
            DOCUMENT_SOURCES_FILE        = ''
            DOCUMENT_SOURCES_DIRECTORY   = ''
            DOCUMENT_SOURCE_REPOSITORIES = ''
            DOCUMENT_TEMPLATES_DIRECTORY = ''
            DOCUMENT_GENERATED_PATHS     = ''
            DOCUMENT_PATHS               = ''
        }
        foreach ($name in $Overrides.Keys) { $environment[$name] = $Overrides[$name] }
        return $environment
    }

    function Add-Notifier([System.Collections.IDictionary]$Docs) {
        Edit-Docs $Docs 'docs/architecture/c4/workspace.dsl' '            worker = container' "            notifier = container `"Notifier`" `"Notifiche push`" `"Functions`" `"Applicazione`"`n            worker = container"
        Edit-Docs $Docs $Page "L'API del Motore accoda i lavori lunghi al Worker." "L'API del Motore accoda i lavori lunghi al Worker.`n`nIl Notifier invia le notifiche push."
        $Docs[$NotifierModel] = "notifier = container `"Notifier`" `"Notifiche push`"`n"
    }

    function New-MainDocs {
        $docs = New-ValidDocs
        $docs[$WorkerModel] = "worker = container `"Worker`" `"Lavori lunghi`"`n"
        return $docs
    }

    function Write-Sources([string]$Directory, [string]$Branch, [string]$SourcesDirectory, [string]$TemplatesDirectory) {
        return Invoke-Script "$Scripts/Documentation/Write-DocumentSources.ps1" $Directory (Get-PipelineEnvironment @{
                TARGET_BRANCH = $Branch; SOURCE_BRANCH = $Branch; DOCUMENT_SOURCES_DIRECTORY = $SourcesDirectory; DOCUMENT_SOURCE_REPOSITORIES = $Source
                DOCUMENT_TEMPLATES_DIRECTORY = $TemplatesDirectory
            })
    }

    # Il lavoro arriva in staging nel repository sorgente; la run della bozza scrive nel ramo di bozza del documento la
    # pagina e il modello con il Notifier e le sorgenti, con gli alberi dei repository e dei passi e le impronte dei
    # file generati. Poi staging arriva in main, con o senza una correzione integrata direttamente in main, con o senza
    # un cambiamento dei passi.
    function New-PromotionCase([switch]$WithCorrection, [switch]$WithTemplatesChange, [switch]$WithoutTemplatesRecord) {
        $root = New-Workspace 'case'
        $templatesOrigin = Join-Path $root "origins/$TemplatesRepository.git"
        git init -q --bare -b main $templatesOrigin
        $templatesWork = Join-Path $root 'templates-work'
        Invoke-Git $root init -q -b main $templatesWork | Out-Null
        Invoke-Git $templatesWork remote add origin $templatesOrigin | Out-Null
        Save-Files $templatesWork @{ 'V3/CI/Common/Steps/c4-describe.yaml' = "steps: []`n" } 'base'
        Invoke-Git $templatesWork push -q origin main | Out-Null
        $stagingTemplates = New-Clone $templatesOrigin 'main' (Join-Path $root 'staging-templates')

        $sourceOrigin = Join-Path $root "origins/$Source.git"
        git init -q --bare -b main $sourceOrigin
        $sourceWork = Join-Path $root 'source-work'
        Invoke-Git $root init -q -b main $sourceWork | Out-Null
        Invoke-Git $sourceWork remote add origin $sourceOrigin | Out-Null
        Save-Files $sourceWork @{ 'README.md' = "# Notifier`n" } 'base'
        Invoke-Git $sourceWork push -q origin main | Out-Null
        Invoke-Git $sourceWork checkout -q -b staging | Out-Null
        Save-Files $sourceWork @{ 'src/Notifier.cs' = "class Notifier {}`n" } 'Merged PR 50: Notifier'
        Invoke-Git $sourceWork push -q origin staging | Out-Null
        $stagingSources = Join-Path $root 'staging-sources'
        New-Clone $sourceOrigin 'staging' (Join-Path $stagingSources $Source) | Out-Null

        $docsOrigin = Join-Path $root 'Architettura.Repo.git'
        git init -q --bare -b main $docsOrigin
        $docs = Join-Path $root 'docs-seed'
        Invoke-Git $root init -q -b main $docs | Out-Null
        Invoke-Git $docs config core.autocrlf false | Out-Null
        Invoke-Git $docs remote add origin $docsOrigin | Out-Null
        Save-Files $docs (New-MainDocs) 'base'
        Invoke-Git $docs push -q origin main | Out-Null
        Invoke-Git $docs checkout -q -b staging | Out-Null
        $draft = New-MainDocs
        Add-Notifier $draft
        $draft[$WorkerModel] = $null
        Write-Files $docs $draft
        $written = Write-Sources $docs 'staging' $stagingSources $stagingTemplates
        if ($written.ExitCode -ne 0) { throw "Write-DocumentSources: $($written.Output)" }
        if ($WithoutTemplatesRecord) {
            $file = Join-Path $docs '.document-sources'
            $record = Get-Content -Raw $file | ConvertFrom-Json
            [IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject ([ordered]@{ sources = @($record.sources) }) -Depth 5) + "`n")
        }
        Save-Files $docs @{} 'docs: document of staging'
        Invoke-Git $docs push -q origin staging | Out-Null

        Invoke-Git $sourceWork checkout -q main | Out-Null
        Invoke-Git $sourceWork merge -q --no-ff --no-edit staging -m 'Merged PR 51: staging in main' | Out-Null
        if ($WithCorrection) { Save-Files $sourceWork @{ 'src/Motore.cs' = "class Motore { /* correzione dei lavori doppi */ }`n" } 'Merged PR 52: correzione del Motore' }
        Invoke-Git $sourceWork push -q origin main | Out-Null
        $mainSources = Join-Path $root 'main-sources'
        New-Clone $sourceOrigin 'main' (Join-Path $mainSources $Source) | Out-Null
        if ($WithTemplatesChange) {
            Save-Files $templatesWork @{ 'V3/CI/Common/Steps/c4-describe.yaml' = "steps:`n  - script: echo nuovi passi`n" } 'fix(c4): nuovi passi del modello'
            Invoke-Git $templatesWork push -q origin main | Out-Null
        }
        $mainTemplates = New-Clone $templatesOrigin 'main' (Join-Path $root 'main-templates')
        $docsMain = New-Clone $docsOrigin 'main' (Join-Path $root 'docs-main')
        return [pscustomobject]@{
            Root = $root; DocsOrigin = $docsOrigin; DocsMain = $docsMain; MainSources = $mainSources; StagingSources = $stagingSources
            StagingTemplates = $stagingTemplates; MainTemplates = $mainTemplates; Written = $written
        }
    }

    function Invoke-Promotion($Case, [hashtable]$Overrides = @{}) {
        $environment = @{ DOCUMENT_SOURCES_DIRECTORY = $Case.MainSources; DOCUMENT_TEMPLATES_DIRECTORY = $Case.MainTemplates; DOCUMENT_PATHS = 'docs/architecture;docs/decisions' }
        foreach ($name in $Overrides.Keys) { $environment[$name] = $Overrides[$name] }
        return Invoke-Script "$Scripts/Documentation/Promote-Documentation.ps1" $Case.DocsMain (Get-PipelineEnvironment $environment)
    }

    function Invoke-RunPullRequest([string]$Directory, [string]$Target, [string]$Branch) {
        return Invoke-Script "$Scripts/AzureRepos/Publish-PullRequest.ps1" $Directory @{
            PULL_REQUEST_PATHS = 'docs/architecture;docs/decisions;.document-sources'; PULL_REQUEST_BRANCH = $Branch; PULL_REQUEST_TARGET = $Target
            PULL_REQUEST_TITLE = "docs: document of $Target"; PULL_REQUEST_DESCRIPTION = ''; PULL_REQUEST_DESCRIPTION_FILE = ''; PULL_REQUEST_ORIGIN_DIRECTORY = ''
            PULL_REQUEST_ORIGIN_LABEL = ''; PULL_REQUEST_MERGE_STRATEGY = ''; PULL_REQUEST_AUTO_COMPLETE = ''; PULL_REQUEST_DELETE_SOURCE_BRANCH = ''; PULL_REQUEST_DRAFT = ''
            SYSTEM_COLLECTIONURI = "$StubEndpoint/"; SYSTEM_TEAMPROJECT = 'Progetto'; SYSTEM_ACCESSTOKEN = ''; BUILD_REQUESTEDFOR = ''; BUILD_REQUESTEDFOREMAIL = ''
        }
    }

    function Get-SkipCondition([string]$Template) {
        return [IO.File]::ReadAllText((Join-Path $Templates $Template)).Contains("ne(variables['documentationPromoted'], 'True')")
    }

    function Write-GeneratedRecord([string]$Directory) {
        Push-Location $Directory
        try {
            $record = [ordered]@{
                sources   = @()
                templates = [ordered]@{ repository = $TemplatesRepository; commit = '0' * 40; tree = '0' * 40 }
                generated = Get-GeneratedFingerprints @{ GeneratedPaths = @($Generated) }
            }
            [IO.File]::WriteAllText((Join-Path $Directory '.document-sources'), (ConvertTo-Json -InputObject $record -Depth 5) + "`n")
        }
        finally { Pop-Location }
    }

    # Una PR della run del documento: main con il modello generato scritto dalla run e il file delle sorgenti.
    function New-DocumentPullRequest {
        $root = New-Workspace 'gate'
        $origin = Join-Path $root 'Architettura.Repo.git'
        git init -q --bare -b main $origin
        $work = Join-Path $root 'run'
        Invoke-Git $root init -q -b main $work | Out-Null
        Invoke-Git $work config core.autocrlf false | Out-Null
        Invoke-Git $work remote add origin $origin | Out-Null
        Save-Files $work (New-MainDocs) 'base'
        Invoke-Git $work push -q origin main | Out-Null
        Invoke-Git $work fetch -q origin | Out-Null
        Invoke-Git $work checkout -q -b document/run | Out-Null
        $docs = New-MainDocs
        Add-Notifier $docs
        Write-Files $work $docs
        Write-GeneratedRecord $work
        Save-Files $work @{} 'docs: document of main'
        return $work
    }

    function Invoke-Gate([string]$Directory, [hashtable]$Overrides = @{}) {
        $environment = @{ TARGET_BRANCH = 'main' }
        foreach ($name in $Overrides.Keys) { $environment[$name] = $Overrides[$name] }
        return Invoke-Script "$Scripts/Documentation/Test-DocumentSources.ps1" $Directory (Get-PipelineEnvironment $environment)
    }
}

AfterAll {
    New-Item -ItemType File -Path (Join-Path $StubState 'stop') -Force | Out-Null
    $Stub | Wait-Job -Timeout 10 | Out-Null
    $Stub | Remove-Job -Force
    Remove-Item -Recurse -Force $StubState -ErrorAction SilentlyContinue
    Stop-ModelEndpoint $Model
    $Workspaces | ForEach-Object { Remove-Item -Recurse -Force $_ -ErrorAction SilentlyContinue }
}


# Gli scenari del requisito «Un documento, una run, una PR» sulla promozione della bozza e sul controllo di qualita'
# del documento, con il testo dei criteri di accettazione: un It per ogni Allora e ogni E.
Describe 'Funzionalità: Un documento, una run, una PR' {

    Context 'Scenario: Main riceve esattamente il lavoro di staging' {
        BeforeAll {
            Reset-Stub
            Reset-ModelEndpoint $Model @()
            $case = New-PromotionCase
            $promotion = Invoke-Promotion $case
            $sources = Write-Sources $case.DocsMain 'main' $case.MainSources $case.MainTemplates
            $pullRequest = Invoke-RunPullRequest $case.DocsMain 'main' 'document/main'
            $requests = @(Get-StubRequests)
        }

        It 'Allora la PR verso main porta il documento della bozza' {
            $promotion.ExitCode | Should -Be 0 -Because $promotion.Output
            $promotion.Output | Should -Match ([regex]::Escape('##vso[task.setvariable variable=documentationPromoted]True'))
            $sources.ExitCode | Should -Be 0 -Because $sources.Output
            $pullRequest.ExitCode | Should -Be 0 -Because $pullRequest.Output
            @($requests | Where-Object method -EQ 'POST').Count | Should -Be 1 -Because 'la run apre una sola PR'
            foreach ($path in $Page, $NotifierModel, 'docs/architecture/c4/workspace.dsl') {
                Get-OriginFile $case.DocsOrigin 'document/main' $path | Should -Be (Get-OriginFile $case.DocsOrigin 'staging' $path) -Because $path
            }
            Get-OriginFile $case.DocsOrigin 'document/main' $Page | Should -Match 'Il Notifier invia le notifiche push'
            Get-OriginFile $case.DocsOrigin 'document/main' $WorkerModel | Should -BeNullOrEmpty -Because 'un file tolto dalla bozza non resta nella PR'
        }

        It 'E nessuna stesura del modello linguistico viene pagata' {
            foreach ($template in 'c4-describe.yaml', 'adr-register.yaml', 'documentation-update.yaml', 'documentation-style.yaml', 'flows-verify.yaml') {
                Get-SkipCondition $template | Should -BeTrue -Because "$template non scrive una nuova stesura dopo la promozione"
            }
            Get-ModelEndpointRequests $Model | Should -BeNullOrEmpty
        }
    }

    Context 'Scenario: Un cambio dei template non respinge le PR aperte' {
        BeforeAll {
            Reset-ModelEndpoint $Model @()
            $pullRequest = New-DocumentPullRequest
            $changed = New-PromotionCase -WithTemplatesChange
            $gate = Invoke-Gate $pullRequest
            $verify = [IO.File]::ReadAllText((Join-Path $Templates 'document-sources-verify.yaml'))
            $gateScripts = [IO.File]::ReadAllText("$Scripts/Documentation/Test-DocumentSources.ps1") + [IO.File]::ReadAllText("$Scripts/Documentation/DocumentSources.ps1")
        }

        It "Allora il gate verifica l'impronta della PR e i controlli deterministici senza rigenerare e senza modello linguistico" {
            "$(Invoke-Git $changed.MainTemplates rev-parse 'HEAD^{tree}')".Trim() | Should -Not -Be "$(Invoke-Git $changed.StagingTemplates rev-parse 'HEAD^{tree}')".Trim()
            $gate.Output | Should -Match 'File generati uguali alle impronte di \.document-sources'
            $verify | Should -Not -Match 'c4-model|c4-generate|c4-read|Export-C4CodeModel|serviceConnection|anthropic|endpoint'
            $gateScripts | Should -Not -Match 'LanguageModel|Export-C4CodeModel|Invoke-RestMethod'
            Get-ModelEndpointRequests $Model | Should -BeNullOrEmpty
            Invoke-Git $pullRequest status --porcelain | Should -BeNullOrEmpty -Because 'il gate non riscrive nulla'
        }

        It 'E il gate è verde' {
            $gate.ExitCode | Should -Be 0 -Because $gate.Output
        }
    }

    Context 'Scenario: Un file generato modificato a mano' {
        BeforeAll {
            $pullRequest = New-DocumentPullRequest
            Save-Files $pullRequest @{ $NotifierModel = "notifier = container `"Notifier`" `"Notifiche push e SMS`"`n" } 'docs: notifier a mano'
            $gate = Invoke-Gate $pullRequest
        }

        It 'Allora il gate è rosso e nomina il file' {
            $gate.ExitCode | Should -Be 1
            $gate.Output | Should -Match ('type=error\].*file generato diverso dalla sua impronta in \.document-sources: ' + [regex]::Escape($NotifierModel))
        }
    }
}

Describe 'Sorgenti del documento (ADR-2232)' {
    BeforeAll {
        $case = New-PromotionCase
        $written = Get-OriginFile $case.DocsOrigin 'staging' '.document-sources' | ConvertFrom-Json -AsHashtable
    }

    It 'La run registra il ramo letto, il commit e l''albero git di ogni repository sorgente' {
        $case.Written.ExitCode | Should -Be 0 -Because $case.Written.Output
        $checkout = Join-Path $case.StagingSources $Source
        $written.sources.Count | Should -Be 1
        $written.sources[0].repository | Should -Be $Source
        $written.sources[0].branch | Should -Be 'staging'
        $written.sources[0].commit | Should -Be "$(Invoke-Git $checkout rev-parse HEAD)".Trim()
        $written.sources[0].tree | Should -Be "$(Invoke-Git $checkout rev-parse 'HEAD^{tree}')".Trim()
    }

    It 'La run registra il repository, il commit e l''albero git dei passi che la scrivono' {
        $written.templates.repository | Should -Be $TemplatesRepository
        $written.templates.tree | Should -Be "$(Invoke-Git $case.StagingTemplates rev-parse 'HEAD^{tree}')".Trim()
        $case.Written.Output | Should -Match "$TemplatesRepository \(passi della documentazione\): [0-9a-f]{40}, albero [0-9a-f]{40}"
    }

    It '.document-sources porta l''impronta SHA-256 di ogni file generato, e solo dei file generati' {
        @($written.generated.Keys) | Should -Be @($NotifierModel)
        $expected = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("notifier = container `"Notifier`" `"Notifiche push`"`n"))).ToLowerInvariant()
        $written.generated[$NotifierModel] | Should -Be $expected
        $case.Written.Output | Should -Match 'File generati registrati: 1'
    }

    It 'Gli a capo non cambiano l''impronta' {
        Get-ContentFingerprint ([Text.Encoding]::UTF8.GetBytes("a`r`nb`r`n")) | Should -Be (Get-ContentFingerprint ([Text.Encoding]::UTF8.GetBytes("a`nb`n")))
        Get-ContentFingerprint ([Text.Encoding]::UTF8.GetBytes("a`rb")) | Should -Not -Be (Get-ContentFingerprint ([Text.Encoding]::UTF8.GetBytes('ab')))
    }

    It 'Anche la run del ramo principale scrive le sorgenti, con i file generati che esistono' {
        $directory = New-Workspace 'docs'
        Write-Files $directory @{ $WorkerModel = "worker`n" }
        Push-Location $directory
        try { $sources = Write-DocumentSources @{ SourceBranch = 'main'; SourcesFile = '.document-sources'; SourcesDirectory = $case.MainSources; Repositories = @($Source); TemplatesDirectory = $case.MainTemplates; GeneratedPaths = @($Generated, 'assente.dsl', $WorkerModel) } }
        finally { Pop-Location }
        $sources.sources[0].branch | Should -Be 'main'
        @((Get-Content -Raw (Join-Path $directory '.document-sources') | ConvertFrom-Json -AsHashtable).generated.Keys) | Should -Be @($WorkerModel)
    }

    It 'Un repository senza il ramo sorgente della run si legge su main' {
        $directory = New-Workspace 'docs'
        Push-Location $directory
        try { $sources = Write-DocumentSources @{ SourceBranch = 'dev'; SourcesFile = 'out/.document-sources'; SourcesDirectory = $case.MainSources; Repositories = @($Source); TemplatesDirectory = $case.MainTemplates; GeneratedPaths = @($Generated) } }
        finally { Pop-Location }
        $sources.sources[0].branch | Should -Be 'main'
        Test-Path (Join-Path $directory 'out/.document-sources') | Should -BeTrue
    }

    It 'Senza repository sorgente, checkout o template la scrittura si ferma nominando la causa' {
        { Write-DocumentSources @{ Repositories = @() } } | Should -Throw '*DOCUMENT_SOURCE_REPOSITORIES*'
        { Write-DocumentSources @{ SourcesDirectory = ''; Repositories = @($Source) } } | Should -Throw '*DOCUMENT_SOURCES_DIRECTORY*'
        { Write-DocumentSources @{ SourcesDirectory = $case.Root; Repositories = @('Assente') } } | Should -Throw '*checkout di Assente assente*'
        { Write-DocumentSources @{ SourcesDirectory = $case.MainSources; Repositories = @($Source); SourceBranch = 'main'; TemplatesDirectory = '' } } | Should -Throw '*DOCUMENT_TEMPLATES_DIRECTORY*'
        { Write-DocumentSources @{ SourcesDirectory = $case.MainSources; Repositories = @($Source); SourceBranch = 'main'; TemplatesDirectory = (Join-Path $case.Root 'assente') } } | Should -Throw '*checkout dei passi della documentazione assente*'
    }

    It 'Write-DocumentSources.ps1 fallisce con una configurazione sbagliata' {
        $failed = Invoke-Script "$Scripts/Documentation/Write-DocumentSources.ps1" (New-Workspace 'docs') (Get-PipelineEnvironment)
        $failed.ExitCode | Should -Be 1
        $failed.Output | Should -Match 'type=error\]sorgenti del documento: DOCUMENT_SOURCE_REPOSITORIES'
    }

    It 'Le impostazioni arrivano senza refs/heads, una macro vale il default e le liste sono separate da punto e virgola' {
        $environment = Get-PipelineEnvironment @{ DRAFT_BRANCH = 'refs/heads/bozza'; TARGET_BRANCH = '$(targetBranch)'; SOURCE_BRANCH = 'refs/heads/staging'; DOCUMENT_SOURCE_REPOSITORIES = ' A ; B ;'; DOCUMENT_GENERATED_PATHS = 'docs\modello\ ; altro'; DOCUMENT_PATHS = '$(paths)' }
        $previous = @{}
        foreach ($name in $environment.Keys) { $previous[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $environment[$name]) }
        try { $settings = Get-DocumentSourcesSettings }
        finally { foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name]) } }
        $settings.DraftBranch | Should -Be 'bozza'
        $settings.TargetBranch | Should -Be 'main'
        $settings.SourceBranch | Should -Be 'staging'
        $settings.SourcesFile | Should -Be '.document-sources'
        $settings.Repositories | Should -Be @('A', 'B')
        $settings.GeneratedPaths | Should -Be @('docs/modello', 'altro')
        $settings.DocumentPaths | Should -Be @('docs/architecture', 'docs/decisions')
    }
}

Describe 'Promozione della bozza nel checkout (ADR-2232)' {
    It 'Con sorgenti e passi uguali la bozza entra nel checkout senza aprire PR' {
        Reset-Stub
        $case = New-PromotionCase
        $promotion = Invoke-Promotion $case
        $promotion.ExitCode | Should -Be 0 -Because $promotion.Output
        $promotion.Output | Should -Match 'Documento della bozza di staging copiato nel checkout \(docs/architecture, docs/decisions\)'
        Get-StubRequests | Should -BeNullOrEmpty
        [IO.File]::ReadAllText((Join-Path $case.DocsMain $Page)) | Should -Match 'Il Notifier invia le notifiche push'
        Test-Path (Join-Path $case.DocsMain $WorkerModel) | Should -BeFalse
        Invoke-Git $case.DocsMain diff --cached --name-only | Should -BeNullOrEmpty -Because 'la promozione non tocca l''indice del checkout'
        "$(Invoke-Git $case.DocsMain branch --show-current)".Trim() | Should -Be 'main'
    }

    It 'Main con lavoro che staging non conteneva non promuove e lascia il checkout com''era' {
        $case = New-PromotionCase -WithCorrection
        $promotion = Invoke-Promotion $case
        $promotion.ExitCode | Should -Be 0
        $promotion.Output | Should -Not -Match 'documentationPromoted'
        $promotion.Output | Should -Match "$Source arriva in main con un albero diverso da quello della bozza"
        Invoke-Git $case.DocsMain status --porcelain | Should -BeNullOrEmpty
    }

    It 'Una bozza scritta da passi diversi non si promuove' {
        $case = New-PromotionCase -WithTemplatesChange
        (Invoke-Promotion $case).Output | Should -Match "$TemplatesRepository, i passi che scrivono la documentazione, arriva con un albero diverso da quello della bozza"
    }

    It 'Una bozza registrata senza i passi non si promuove' {
        $case = New-PromotionCase -WithoutTemplatesRecord
        (Invoke-Promotion $case).Output | Should -Match '\.document-sources del ramo staging non registra i passi che hanno scritto la bozza'
    }

    It 'Senza ramo di bozza, senza file o senza checkout la run riscrive il documento' {
        $case = New-PromotionCase
        (Invoke-Promotion $case @{ DRAFT_BRANCH = 'assente' }).Output | Should -Match 'nessun \.document-sources nel ramo assente'
        (Invoke-Promotion $case @{ DOCUMENT_SOURCES_FILE = 'altro/.document-sources' }).Output | Should -Match 'nessun altro/\.document-sources'
        (Invoke-Promotion $case @{ DOCUMENT_SOURCES_DIRECTORY = (New-Workspace 'vuota') }).Output | Should -Match "checkout di $Source assente"
        (Invoke-Promotion $case @{ DOCUMENT_TEMPLATES_DIRECTORY = (New-Workspace 'vuota') }).Output | Should -Match 'checkout dei passi della documentazione assente'
        Get-PromotionObstacle @{ SourcesFile = '.document-sources'; DraftBranch = 'staging' } ([pscustomobject]@{ sources = @() }) | Should -Match 'non elenca repository sorgente'
    }

    It 'Una cartella che la bozza non ha sparisce dal checkout' {
        $case = New-PromotionCase
        Save-Files $case.DocsMain @{ 'docs/glossario/termini.md' = "# Termini`n" } 'glossario solo in main'
        $promotion = Invoke-Promotion $case @{ DOCUMENT_PATHS = 'docs/architecture;docs/glossario' }
        $promotion.ExitCode | Should -Be 0 -Because $promotion.Output
        Test-Path (Join-Path $case.DocsMain 'docs/glossario') | Should -BeFalse
    }

    It 'Promote-Documentation.ps1 fallisce con un errore del repository' {
        $result = Invoke-Script "$Scripts/Documentation/Promote-Documentation.ps1" (New-Workspace 'rotto') (Get-PipelineEnvironment)
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'type=error\]promozione della bozza'
    }
}

Describe 'Verifica delle sorgenti del documento (ADR-2233)' {
    It 'Impronte uguali: il gate è verde' {
        (Invoke-Gate (New-DocumentPullRequest)).ExitCode | Should -Be 0
    }

    It 'Un file generato in più è rosso con il nome' {
        $pullRequest = New-DocumentPullRequest
        $extra = "$Generated/containers/negozio-extra.dsl"
        Save-Files $pullRequest @{ $extra = "extra`n" } 'docs: extra'
        $gate = Invoke-Gate $pullRequest
        $gate.ExitCode | Should -Be 1
        $gate.Output | Should -Match "file generato non registrato in \.document-sources: $([regex]::Escape($extra))"
    }

    It 'Un file generato in meno è rosso con il nome' {
        $pullRequest = New-DocumentPullRequest
        Save-Files $pullRequest @{ $NotifierModel = $null } 'docs: notifier tolto'
        $gate = Invoke-Gate $pullRequest
        $gate.ExitCode | Should -Be 1
        $gate.Output | Should -Match "file generato registrato in \.document-sources e assente: $([regex]::Escape($NotifierModel))"
    }

    It 'Un file generato con gli a capo CRLF ha la stessa impronta' {
        $pullRequest = New-DocumentPullRequest
        $path = Join-Path $pullRequest $NotifierModel
        [IO.File]::WriteAllText($path, ([IO.File]::ReadAllText($path) -replace "`n", "`r`n"))
        (Invoke-Gate $pullRequest).ExitCode | Should -Be 0
    }

    It 'Una PR senza .document-sources che non tocca i file generati passa' {
        $pullRequest = New-DocumentPullRequest
        Invoke-Git $pullRequest checkout -q -B solo-testo origin/main | Out-Null
        Save-Files $pullRequest @{ $Page = (New-ValidDocs)[$Page] + "`nUna riga in piu'.`n" } 'docs: testo'
        $gate = Invoke-Gate $pullRequest
        $gate.ExitCode | Should -Be 0 -Because $gate.Output
    }

    It 'Una PR senza .document-sources che cambia file generati è respinta con il nome' {
        $pullRequest = New-DocumentPullRequest
        Invoke-Git $pullRequest checkout -q -B a-mano origin/main | Out-Null
        Save-Files $pullRequest @{ $WorkerModel = "worker a mano`n" } 'docs: worker a mano'
        $gate = Invoke-Gate $pullRequest
        $gate.ExitCode | Should -Be 1
        $gate.Output | Should -Match "file generato cambiato senza \.document-sources: $([regex]::Escape($WorkerModel))"
    }

    It 'Senza ramo di destinazione e senza .document-sources non c''e'' nulla da confrontare' {
        $pullRequest = New-DocumentPullRequest
        Invoke-Git $pullRequest checkout -q -B senza origin/main | Out-Null
        (Invoke-Gate $pullRequest @{ TARGET_BRANCH = 'assente' }).ExitCode | Should -Be 0
        Get-UnrecordedChanges @{ TargetBranch = ''; GeneratedPaths = @($Generated) } | Should -BeNullOrEmpty
    }

    It 'In modalità warn i rilievi sono avvisi, in modalità off non si verifica' {
        $pullRequest = New-DocumentPullRequest
        Save-Files $pullRequest @{ $NotifierModel = "a mano`n" } 'docs: a mano'
        $warn = Invoke-Gate $pullRequest @{ GATE_MODE = 'warn' }
        $warn.ExitCode | Should -Be 0
        $warn.Output | Should -Match 'type=warning\].*file generato diverso'
        (Invoke-Gate $pullRequest @{ GATE_MODE = 'off' }).Output | Should -Match 'Verifica delle sorgenti del documento disattivata'
    }
}

Describe 'Passi del documento senza PR propria (ADR-2232)' {
    It 'Nessun passo che scrive il documento apre una PR o un ramo' {
        foreach ($template in 'adr-register.yaml', 'documentation-update.yaml', 'documentation-promote.yaml', 'documentation-sources.yaml') {
            $text = @([IO.File]::ReadAllLines((Join-Path $Templates $template)) | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
            $text | Should -Not -Match 'azureRepos-pull-request\.yaml|Publish-PullRequest' -Because "$template non apre PR"
            $text | Should -Not -Match '(?m)^\s+- name: (branch|title)\s*$' -Because "$template non ha un ramo o un titolo di PR"
        }
        foreach ($script in 'Documentation/DocumentSources.ps1', 'Documentation/DocumentationUpdate.ps1', 'Adr/DecisionRegistration.ps1') {
            [IO.File]::ReadAllText("$Scripts/$script") | Should -Not -Match "Publish-PullRequest|pullrequests[^\n]*'POST'|'POST'[^\n]*pullrequests|\bpush\b[^\n]*origin|Merge-PendingRegistration" -Because "$script non apre PR e non pubblica rami"
        }
    }

    It 'I passi della run hanno baseBranch, il gate si usa senza parametri' {
        foreach ($template in 'adr-register.yaml', 'documentation-update.yaml', 'documentation-promote.yaml', 'documentation-style.yaml') {
            [IO.File]::ReadAllText((Join-Path $Templates $template)) | Should -Match '(?m)^\s+- name: baseBranch\s*$' -Because $template
        }
        foreach ($template in 'document-sources-verify.yaml') {
            $parameters = [IO.File]::ReadAllText((Join-Path $Templates $template)) -split '(?m)^steps:' | Select-Object -First 1
            $names = [regex]::Matches($parameters, '(?m)^  - name: ').Count
            $defaults = [regex]::Matches($parameters, '(?m)^    default:').Count
            $defaults | Should -Be $names -Because "$template si usa senza parametri"
        }
    }

    It 'La bozza non ha piu'' un passo di riallineamento' {
        Test-Path (Join-Path $Templates 'documentation-draft-sync.yaml') | Should -BeFalse
        Test-Path "$Scripts/Documentation/Sync-DocumentationDraft.ps1" | Should -BeFalse
    }
}

# Lo scenario del Bug 2415 «La documentazione non apre work item» che riguarda tutti i passi, con il testo dei criteri
# di accettazione. Una chiamata che crea, aggiorna o chiude un work item passa dal contenuto json-patch, dalla
# creazione per tipo (wit/workitems/$<tipo>), dal campo dello stato o dalla Azure CLI.
Describe 'Funzionalità: La documentazione non apre work item e un passo che non riesce fa fallire la run' {

    Context 'Scenario: Una run fallita non apre work item' {
        BeforeAll {
            $root = Resolve-Path "$Scripts/../../.."
            $steps = @(git -C $root ls-files -- 'V3/CI/Scripts' 'V3/CI/Common' | Where-Object { $_ -match '\.(ps1|psm1|mjs|cs|ya?ml)$' } | ForEach-Object { Get-Item -LiteralPath (Join-Path $root $_) })
            $writePattern = "(?i)json-patch|wit/workitems/``\$|'[^']*wit/workitems/\$|/fields/System\.State|az boards work-item (create|update|delete)"
            $calls = @(foreach ($file in $steps) {
                    $lines = [IO.File]::ReadAllLines($file.FullName)
                    for ($index = 0; $index -lt $lines.Count; $index++) {
                        $line = $lines[$index]
                        $write = $line -match $writePattern -or ($line -match '(?i)wit/workitems' -and $line -match "(?i)'(POST|PATCH|DELETE)'")
                        if ($write) { "$([IO.Path]::GetRelativePath($root, $file.FullName)):$($index + 1): $($line.Trim())" }
                    }
                })
        }

        It "Allora non ce n'è nessuna" {
            $steps.Count | Should -BeGreaterThan 0
            $calls | Should -BeNullOrEmpty
            Test-Path (Join-Path $Templates 'azureBoards-failure-report.yaml') | Should -BeFalse
        }
    }
}
