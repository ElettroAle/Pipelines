# SPDX-License-Identifier: Apache-2.0

#Requires -Modules Pester

<#
.SYNOPSIS
    Test Pester per V3/CI/Scripts/AzureRepos/Publish-PullRequest.ps1

.DESCRIPTION
    Ogni scenario usa un repository bare locale come origin e un clone come checkout della pipeline,
    con la cartella generata scritta nel clone. L'API delle PR e' un endpoint locale
    (Fixtures/AzureReposStub.ps1) che registra le richieste; le prove verificano cosa arriva sul ramo
    di origin e cosa si chiede all'API.
#>

BeforeAll {
    $script:Script = Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Scripts/AzureRepos/Publish-PullRequest.ps1"
    $script:StubState = Join-Path ([IO.Path]::GetTempPath()) "pester-pr-$(New-Guid)"
    New-Item -ItemType Directory -Path $StubState | Out-Null
    $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
    $script:StubEndpoint = "http://127.0.0.1:$port"
    $stubScript = Resolve-Path "$PSScriptRoot/Fixtures/AzureReposStub.ps1"
    $script:Stub = Start-ThreadJob -ArgumentList $StubEndpoint, $StubState, "$stubScript" -ScriptBlock {
        param($Endpoint, $State, $Script)
        & $Script $Endpoint $State
    }
    $script:Branch = 'c4/contoso.shop.ai'
    $script:Generated = 'docs/architecture/c4/generated'
    $script:Workspaces = [System.Collections.Generic.List[string]]::new()

    function Reset-Stub([object[]]$Active = @(), [int]$Status = 200, [string[]]$Statuses = @(), [object[]]$Evaluations = @()) {
        Get-ChildItem $StubState -File | Remove-Item -Force
        if ($Active.Count) { [IO.File]::WriteAllText((Join-Path $StubState 'active.json'), (ConvertTo-Json @($Active) -Depth 6)) }
        if ($Status -ne 200) { [IO.File]::WriteAllText((Join-Path $StubState 'status'), "$Status") }
        if ($Statuses.Count) { [IO.File]::WriteAllLines((Join-Path $StubState 'statuses'), $Statuses) }
        if ($Evaluations.Count) { [IO.File]::WriteAllText((Join-Path $StubState 'evaluations.json'), (ConvertTo-Json @($Evaluations) -Depth 8)) }
    }

    function Get-PullRequestReads([string]$Id) {
        return @(Get-StubRequests | Where-Object { $_.method -eq 'GET' -and $_.url -match "/pullrequests/$Id\?" })
    }

    function New-PolicyEvaluation([string]$Name, [string]$Status, [bool]$Blocking = $true) {
        return @{ evaluationId = "$(New-Guid)"; status = $Status; configuration = @{ isBlocking = $Blocking; isEnabled = $true; type = @{ displayName = 'Build' }; settings = @{ displayName = $Name } } }
    }

    function Get-StubRequests {
        return @(Get-ChildItem $StubState -Filter 'request-*.json' | Sort-Object { [int]($_.BaseName -replace '\D', '') } | ForEach-Object { Get-Content -Raw $_.FullName | ConvertFrom-Json })
    }

    function Invoke-Git([string]$Directory) {
        $out = git -C $Directory @args 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' '): $out" }
        return $out
    }

    function New-Directory([string]$Name) {
        $path = Join-Path ([IO.Path]::GetTempPath()) "pester-pr-$Name-$(New-Guid)"
        New-Item -ItemType Directory -Path $path | Out-Null
        $Workspaces.Add($path)
        return $path
    }

    function Write-Files([string]$Root, [System.Collections.IDictionary]$Files) {
        foreach ($name in $Files.Keys) {
            $path = Join-Path $Root $name
            New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
            [IO.File]::WriteAllText($path, $Files[$name])
        }
    }

    function Save-Commit([string]$Root, [string]$Message) {
        Invoke-Git $Root add -A | Out-Null
        Invoke-Git $Root -c user.name=Prova -c user.email=prova@example.com commit -q --allow-empty -m $Message | Out-Null
    }

    # Origin con main che porta i file dati, e un clone come checkout della pipeline.
    function New-Checkout([System.Collections.IDictionary]$MainFiles) {
        $origin = Join-Path (New-Directory 'origin') 'Docs.Repo.git'
        Invoke-Git ([IO.Path]::GetTempPath()) init -q --bare -b main $origin | Out-Null
        $clone = Join-Path (New-Directory 'clone') 'docs'
        Invoke-Git ([IO.Path]::GetTempPath()) clone -q $origin $clone 2>$null | Out-Null
        Write-Files $clone $MainFiles
        Save-Commit $clone 'main'
        Invoke-Git $clone push -q origin HEAD:main | Out-Null
        return [pscustomobject]@{ Origin = $origin; Clone = $clone }
    }

    function Push-Branch($Checkout, [System.Collections.IDictionary]$Files, [string]$Message) {
        $other = Join-Path (New-Directory 'other') 'docs'
        Invoke-Git ([IO.Path]::GetTempPath()) clone -q $Checkout.Origin $other 2>$null | Out-Null
        Write-Files $other $Files
        Save-Commit $other $Message
        Invoke-Git $other push -q origin "HEAD:refs/heads/$Branch" | Out-Null
    }

    function Push-Main($Checkout, [System.Collections.IDictionary]$Files, [string[]]$Removed = @(), [string]$Message) {
        $other = Join-Path (New-Directory 'main') 'docs'
        Invoke-Git ([IO.Path]::GetTempPath()) clone -q $Checkout.Origin $other 2>$null | Out-Null
        Write-Files $other $Files
        $Removed | ForEach-Object { Remove-Item (Join-Path $other $_) }
        Save-Commit $other $Message
        Invoke-Git $other push -q origin HEAD:main | Out-Null
    }

    function Test-MergesCleanly($Checkout) {
        git -C $Checkout.Origin merge-tree --write-tree main "refs/heads/$Branch" 2>&1 | Out-Null
        $clean = $LASTEXITCODE -eq 0
        $global:LASTEXITCODE = 0
        return $clean
    }

    function Test-ContainsTarget($Checkout) {
        git -C $Checkout.Origin merge-base --is-ancestor main "refs/heads/$Branch"
        $contains = $LASTEXITCODE -eq 0
        $global:LASTEXITCODE = 0
        return $contains
    }

    function New-OriginRepository([string]$Repository) {
        $source = Join-Path (New-Directory 'source') $Repository
        Invoke-Git ([IO.Path]::GetTempPath()) init -q -b main $source | Out-Null
        Invoke-Git $source remote add origin "https://dev.azure.com/org/project/_git/$Repository" | Out-Null
        Save-Commit $source 'Merged PR 42: nuovo endpoint delle conversazioni'
        return $source
    }

    function Invoke-PullRequest($Checkout, [hashtable]$Environment = @{}) {
        $variables = @{
            PULL_REQUEST_PATHS = $Generated; PULL_REQUEST_BRANCH = $Branch; PULL_REQUEST_TARGET = 'main'
            PULL_REQUEST_TITLE = 'docs: C4 model of Contoso.Shop.AI'; PULL_REQUEST_DESCRIPTION = 'Parte rigenerata.'; PULL_REQUEST_DESCRIPTION_FILE = ''
            PULL_REQUEST_ORIGIN_DIRECTORY = ''; PULL_REQUEST_ORIGIN_LABEL = ''; PULL_REQUEST_MERGE_STRATEGY = ''
            PULL_REQUEST_AUTO_COMPLETE = ''; PULL_REQUEST_DELETE_SOURCE_BRANCH = ''; PULL_REQUEST_DRAFT = ''
            SYSTEM_COLLECTIONURI = "$StubEndpoint/org/"; SYSTEM_TEAMPROJECT = 'Contoso Shop'; SYSTEM_ACCESSTOKEN = ''
            BUILD_REQUESTEDFOR = ''; BUILD_REQUESTEDFOREMAIL = ''
            PULL_REQUEST_WAIT_MINUTES = ''; PULL_REQUEST_WAIT_INTERVAL_SECONDS = ''
        }
        $Environment.Keys | ForEach-Object { $variables[$_] = $Environment[$_] }
        $previous = @{}
        foreach ($name in $variables.Keys) { $previous[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $variables[$name]) }
        try {
            Push-Location $Checkout.Clone
            $output = & pwsh -NoProfile -File $Script 2>&1 | Out-String
            return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
        }
        finally {
            Pop-Location
            foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name]) }
        }
    }

    function Get-OriginFile($Checkout, [string]$Ref, [string]$Path) {
        $content = git -C $Checkout.Origin show "${Ref}:$Path" 2>$null
        if ($LASTEXITCODE -ne 0) { $global:LASTEXITCODE = 0; return $null }
        return $content -join "`n"
    }

    function Test-OriginBranch($Checkout) {
        return [bool]"$(git -C $Checkout.Origin branch --list $Branch)".Trim()
    }

    function Get-BranchMessages($Checkout) {
        return @(git -C $Checkout.Origin log --format=%s "refs/heads/$Branch")
    }
}

AfterAll {
    New-Item -ItemType File -Path (Join-Path $StubState 'stop') -Force | Out-Null
    $Stub | Wait-Job -Timeout 10 | Out-Null
    $Stub | Remove-Job -Force
    Remove-Item -Recurse -Force $StubState -ErrorAction SilentlyContinue
    $Workspaces | ForEach-Object { Remove-Item -Recurse -Force $_ -ErrorAction SilentlyContinue }
}

Describe 'Publish-PullRequest' {
    Context 'con una parte cambiata e nessun ramo' {
        BeforeAll {
            Reset-Stub
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia'; 'README.md' = 'leggimi' }
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova'; 'README.md' = 'modificato a parte' }
            $origin = New-OriginRepository 'Contoso.Shop.AI'
            $result = Invoke-PullRequest $checkout @{ PULL_REQUEST_ORIGIN_DIRECTORY = $origin }
            $requests = Get-StubRequests
            $created = $requests | Where-Object method -EQ 'POST'
            $completion = $requests | Where-Object method -EQ 'PATCH'
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'porta la parte nuova sul ramo' {
            Get-OriginFile $checkout "refs/heads/$Branch" "$Generated/contoso.shop.ai.dsl" | Should -Be 'nuova'
        }

        It 'non porta sul ramo i file fuori dalle cartelle indicate' {
            Get-OriginFile $checkout "refs/heads/$Branch" 'README.md' | Should -Be 'leggimi'
        }

        It 'usa il titolo come messaggio del commit' {
            (Get-BranchMessages $checkout)[0] | Should -Be 'docs: C4 model of Contoso.Shop.AI'
        }

        It 'chiama l''API del repository di origin nel progetto della pipeline' {
            $created.url | Should -Match '^/org/Contoso%20Shop/_apis/git/repositories/Docs\.Repo/pullrequests\?api-version='
        }

        It 'apre la PR dal ramo verso la destinazione' {
            $created.body.sourceRefName | Should -Be "refs/heads/$Branch"
            $created.body.targetRefName | Should -Be 'refs/heads/main'
        }

        It 'da'' alla PR il titolo indicato' { $created.body.title | Should -Be 'docs: C4 model of Contoso.Shop.AI' }

        It 'cita nella descrizione l''ultimo commit del repository d''origine' {
            $created.body.description | Should -Match '^Parte rigenerata\.\n\nOrigin: Merged PR 42: nuovo endpoint delle conversazioni \(Contoso\.Shop\.AI@[0-9a-f]{8}\)$'
        }

        It 'attiva il completamento automatico a nome dell''identita'' che ha creato la PR' {
            $completion.url | Should -Match '/pullrequests/101\?'
            $completion.body.autoCompleteSetBy.id | Should -Be 'build-identity'
        }

        It 'completa con la strategia di default e cancella il ramo' {
            $completion.body.completionOptions.mergeStrategy | Should -Be 'noFastForward'
            $completion.body.completionOptions.deleteSourceBranch | Should -BeTrue
        }

        It 'non apre la PR come bozza' { $created.body.isDraft | Should -BeFalse }
    }

    Context 'con la parte uguale a quella della destinazione' {
        BeforeAll {
            Reset-Stub
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'uguale' }
            $result = Invoke-PullRequest $checkout
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'non crea il ramo' { Test-OriginBranch $checkout | Should -BeFalse }

        It 'non apre la PR' { @(Get-StubRequests | Where-Object method -EQ 'POST').Count | Should -Be 0 }
    }

    Context 'con un ramo rimasto senza differenze e senza PR' {
        BeforeAll {
            Reset-Stub
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'uguale' }
            Push-Branch $checkout @{ 'altro.md' = 'avanzo' } 'avanzo di una pipeline precedente'
            $result = Invoke-PullRequest $checkout
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'cancella il ramo' { Test-OriginBranch $checkout | Should -BeFalse }
    }

    Context 'con il ramo che porta gia'' il testo salvato da un passo precedente' {
        BeforeAll {
            Reset-Stub
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
            Push-Branch $checkout @{ "$Generated/contoso.shop.ai.text.json" = '{"testo":1}' } 'docs: text of api in the C4 model of Contoso.Shop.AI'
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova'; "$Generated/contoso.shop.ai.text.json" = '{"testo":1}' }
            $result = Invoke-PullRequest $checkout
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'aggiunge il commit sopra quelli del ramo' {
            Get-BranchMessages $checkout | Select-Object -First 2 | Should -Be @('docs: C4 model of Contoso.Shop.AI', 'docs: text of api in the C4 model of Contoso.Shop.AI')
        }

        It 'porta sul ramo sia il testo sia la parte' {
            Get-OriginFile $checkout "refs/heads/$Branch" "$Generated/contoso.shop.ai.text.json" | Should -Be '{"testo":1}'
            Get-OriginFile $checkout "refs/heads/$Branch" "$Generated/contoso.shop.ai.dsl" | Should -Be 'nuova'
        }
    }

    Context 'con il ramo rimasto indietro rispetto alla destinazione' {
        BeforeAll {
            Reset-Stub -Active @(@{ pullRequestId = 77; createdBy = @{ id = 'build-identity' } })
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'base'; 'README.md' = 'leggimi' }
            Push-Branch $checkout @{ "$Generated/contoso.shop.ai.dsl" = 'del ramo' } 'docs: C4 model of Contoso.Shop.AI'
            Push-Main $checkout @{ "$Generated/contoso.shop.ai.dsl" = 'cambiata in main'; 'README.md' = 'leggimi aggiornato' } -Message 'Merged PR 7: decisioni riviste'
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
            $result = Invoke-PullRequest $checkout
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'porta sul ramo l''ultimo commit della destinazione' { Test-ContainsTarget $checkout | Should -BeTrue }

        It 'porta sul ramo le cartelle come le ha scritte la pipeline' {
            Get-OriginFile $checkout "refs/heads/$Branch" "$Generated/contoso.shop.ai.dsl" | Should -Be 'nuova'
        }

        It 'porta sul ramo i file fuori dalle cartelle come nella destinazione' {
            Get-OriginFile $checkout "refs/heads/$Branch" 'README.md' | Should -Be 'leggimi aggiornato'
        }

        It 'lascia la PR integrabile nella destinazione senza conflitti' { Test-MergesCleanly $checkout | Should -BeTrue }
    }

    Context 'con il ramo indietro e un file fuori dalle cartelle cambiato da entrambi' {
        BeforeAll {
            Reset-Stub
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'base'; 'altro.md' = 'base'; 'tolto.md' = 'base' }
            Push-Branch $checkout @{ "$Generated/contoso.shop.ai.dsl" = 'del ramo'; 'altro.md' = 'del ramo'; 'tolto.md' = 'del ramo' } 'avanzo di una pipeline precedente'
            Push-Main $checkout @{ 'altro.md' = 'di main' } -Removed @('tolto.md') -Message 'Merged PR 8: pulizia'
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
            $result = Invoke-PullRequest $checkout
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'tiene il file cambiato come nella destinazione' { Get-OriginFile $checkout "refs/heads/$Branch" 'altro.md' | Should -Be 'di main' }

        It 'toglie il file che la destinazione ha tolto' { Get-OriginFile $checkout "refs/heads/$Branch" 'tolto.md' | Should -BeNullOrEmpty }

        It 'lascia la PR integrabile nella destinazione senza conflitti' { Test-MergesCleanly $checkout | Should -BeTrue }
    }

    Context 'con il ramo indietro e le cartelle gia'' uguali a quelle scritte' {
        BeforeAll {
            Reset-Stub -Active @(@{ pullRequestId = 77; createdBy = @{ id = 'build-identity' } })
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'base'; 'README.md' = 'leggimi' }
            Push-Branch $checkout @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' } 'docs: C4 model of Contoso.Shop.AI'
            Push-Main $checkout @{ 'README.md' = 'leggimi aggiornato' } -Message 'Merged PR 9: leggimi'
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
            $result = Invoke-PullRequest $checkout
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'porta comunque sul ramo l''ultimo commit della destinazione' { Test-ContainsTarget $checkout | Should -BeTrue }

        It 'non apre una seconda PR' { @(Get-StubRequests | Where-Object method -EQ 'POST').Count | Should -Be 0 }
    }

    Context 'con un file che la pipeline non scrive piu''' {
        BeforeAll {
            Reset-Stub
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'parte'; "$Generated/vecchio.dsl" = 'da togliere' }
            Remove-Item (Join-Path $checkout.Clone "$Generated/vecchio.dsl")
            $result = Invoke-PullRequest $checkout
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'toglie il file dal ramo' { Get-OriginFile $checkout "refs/heads/$Branch" "$Generated/vecchio.dsl" | Should -BeNullOrEmpty }

        It 'apre la PR' { @(Get-StubRequests | Where-Object method -EQ 'POST').Count | Should -Be 1 }
    }

    Context 'con un percorso che non esiste ne'' nel checkout ne'' nella destinazione' {
        BeforeAll {
            Reset-Stub
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'uguale' }
            $result = Invoke-PullRequest $checkout @{ PULL_REQUEST_PATHS = "$Generated;.documentation-change" }
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'non crea il ramo' { Test-OriginBranch $checkout | Should -BeFalse }

        It 'non apre la PR' { @(Get-StubRequests | Where-Object method -EQ 'POST').Count | Should -Be 0 }
    }

    Context 'con un percorso assente nel checkout accanto a una parte cambiata' {
        BeforeAll {
            Reset-Stub
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
            $result = Invoke-PullRequest $checkout @{ PULL_REQUEST_PATHS = ".documentation-change;$Generated" }
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'porta la parte cambiata sul ramo' { Get-OriginFile $checkout "refs/heads/$Branch" "$Generated/contoso.shop.ai.dsl" | Should -Be 'nuova' }

        It 'apre la PR' { @(Get-StubRequests | Where-Object method -EQ 'POST').Count | Should -Be 1 }
    }

    Context 'con un file della destinazione che il checkout non ha piu''' {
        BeforeAll {
            Reset-Stub
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'parte'; '.documentation-change' = 'impronta' }
            Remove-Item -Force (Join-Path $checkout.Clone '.documentation-change')
            $result = Invoke-PullRequest $checkout @{ PULL_REQUEST_PATHS = "$Generated;.documentation-change" }
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'toglie il file dal ramo' { Get-OriginFile $checkout "refs/heads/$Branch" '.documentation-change' | Should -BeNullOrEmpty }

        It 'apre la PR' { @(Get-StubRequests | Where-Object method -EQ 'POST').Count | Should -Be 1 }
    }

    Context 'con il ramo di base diverso dalla destinazione, come la bozza che riparte dal documento ufficiale' {
        BeforeAll {
            Reset-Stub
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'ufficiale'; 'quality.yml' = 'nuova' }
            $other = Join-Path (New-Directory 'staging') 'docs'
            Invoke-Git ([IO.Path]::GetTempPath()) clone -q $checkout.Origin $other 2>$null | Out-Null
            Write-Files $other @{ 'quality.yml' = 'vecchia'; 'solo-staging.md' = 'avanzo'; "$Generated/contoso.shop.ai.dsl" = 'bozza vecchia' }
            Save-Commit $other 'staging'
            Invoke-Git $other push -q origin HEAD:refs/heads/staging | Out-Null
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'bozza nuova' }
            $result = Invoke-PullRequest $checkout @{ PULL_REQUEST_TARGET = 'staging'; PULL_REQUEST_BASE_BRANCH = 'main' }
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'porta sul ramo la parte scritta dalla pipeline' {
            Get-OriginFile $checkout "refs/heads/$Branch" "$Generated/contoso.shop.ai.dsl" | Should -Be 'bozza nuova'
        }

        It 'porta sul ramo i file fuori dalle cartelle come nel ramo di base, non come nella destinazione' {
            Get-OriginFile $checkout "refs/heads/$Branch" 'quality.yml' | Should -Be 'nuova'
            Get-OriginFile $checkout "refs/heads/$Branch" 'solo-staging.md' | Should -BeNullOrEmpty
        }

        It 'lascia la PR integrabile nella destinazione' {
            git -C $checkout.Origin merge-base --is-ancestor staging "refs/heads/$Branch"
            $LASTEXITCODE | Should -Be 0
        }

        It 'apre la PR verso la destinazione' {
            (@(Get-StubRequests | Where-Object method -EQ 'POST')[0].body).targetRefName | Should -Be 'refs/heads/staging'
        }
    }

    Context 'con il ramo di base uguale alla destinazione' {
        BeforeAll {
            Reset-Stub
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia'; 'altro.md' = 'di main' }
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova'; 'altro.md' = 'del checkout' }
            $result = Invoke-PullRequest $checkout @{ PULL_REQUEST_BASE_BRANCH = 'main' }
        }

        It 'fuori dalle cartelle prevale la destinazione, come senza ramo di base' {
            $result.ExitCode | Should -Be 0 -Because $result.Output
            Get-OriginFile $checkout "refs/heads/$Branch" "$Generated/contoso.shop.ai.dsl" | Should -Be 'nuova'
            Get-OriginFile $checkout "refs/heads/$Branch" 'altro.md' | Should -Be 'di main'
        }
    }

    It 'azureRepos-pull-request.yaml riceve baseBranch, vuoto per default' {
        $template = [IO.File]::ReadAllText((Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Common/Steps/azureRepos-pull-request.yaml")) -replace "`r`n", "`n"
        $template | Should -Match "(?m)^  - name: baseBranch\n    type: string\n    default: ''$"
        $template | Should -Match '(?m)^      PULL_REQUEST_BASE_BRANCH: \$\{\{ parameters\.baseBranch \}\}$'
    }

    Context 'con una PR gia'' attiva sul ramo' {
        BeforeAll {
            Reset-Stub -Active @(@{ pullRequestId = 77; createdBy = @{ id = 'build-identity' } })
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
            $result = Invoke-PullRequest $checkout
            $requests = Get-StubRequests
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'cerca la PR attiva dal ramo verso la destinazione' {
            ($requests | Where-Object method -EQ 'GET' | Select-Object -First 1).url | Should -Match ([regex]::Escape("searchCriteria.sourceRefName=refs/heads/$Branch&searchCriteria.targetRefName=refs/heads/main&searchCriteria.status=active"))
        }

        It 'non apre una seconda PR' { @($requests | Where-Object method -EQ 'POST').Count | Should -Be 0 }

        It 'aggiorna la descrizione della PR attiva' {
            $update = $requests | Where-Object method -EQ 'PATCH'
            $update.url | Should -Match '/pullrequests/77\?'
            $update.body.description | Should -Be 'Parte rigenerata.'
        }
    }

    It 'tronca la descrizione al limite di Azure Repos' {
        Reset-Stub
        $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
        Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
        Invoke-PullRequest $checkout @{ PULL_REQUEST_DESCRIPTION = 'x' * 5000 } | Out-Null
        (Get-StubRequests | Where-Object method -EQ 'POST').body.description.Length | Should -Be 4000
    }

    It 'aggiunge alla descrizione il file scritto da un passo precedente' {
        Reset-Stub
        $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
        Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
        $notes = Join-Path (New-Directory 'notes') 'correzioni.md'
        [IO.File]::WriteAllText($notes, "Correzioni:`n- tolto un sistema esterno`n")
        Invoke-PullRequest $checkout @{ PULL_REQUEST_DESCRIPTION_FILE = $notes } | Out-Null
        (Get-StubRequests | Where-Object method -EQ 'POST').body.description | Should -Be "Parte rigenerata.`n`nCorrezioni:`n- tolto un sistema esterno"
    }

    It 'aggiunge alla descrizione i file di piu'' passi, nell''ordine e solo quelli che esistono' {
        Reset-Stub
        $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
        Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
        $notes = New-Directory 'notes'
        [IO.File]::WriteAllText((Join-Path $notes 'decisioni.md'), "Decisioni registrate.`n")
        [IO.File]::WriteAllText((Join-Path $notes 'stile.md'), "Rilievi di stile residui.`n")
        $files = @((Join-Path $notes 'decisioni.md'), (Join-Path $notes 'assente.md'), (Join-Path $notes 'stile.md')) -join ';'
        Invoke-PullRequest $checkout @{ PULL_REQUEST_DESCRIPTION_FILE = $files } | Out-Null
        (Get-StubRequests | Where-Object method -EQ 'POST').body.description | Should -Be "Parte rigenerata.`n`nDecisioni registrate.`n`nRilievi di stile residui."
    }

    It 'non cambia la descrizione se il file non esiste' {
        Reset-Stub
        $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
        Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
        Invoke-PullRequest $checkout @{ PULL_REQUEST_DESCRIPTION_FILE = (Join-Path ([IO.Path]::GetTempPath()) "assente-$(New-Guid).md") } | Out-Null
        (Get-StubRequests | Where-Object method -EQ 'POST').body.description | Should -Be 'Parte rigenerata.'
    }

    It 'cita il commit d''origine con l''etichetta indicata' {
        Reset-Stub
        $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
        Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
        $origin = New-OriginRepository 'Contoso.Shop.AI'
        Invoke-PullRequest $checkout @{ PULL_REQUEST_ORIGIN_DIRECTORY = $origin; PULL_REQUEST_ORIGIN_LABEL = 'Origine' } | Out-Null
        (Get-StubRequests | Where-Object method -EQ 'POST').body.description | Should -Match '\n\nOrigine: Merged PR 42: '
    }

    Context 'senza completamento automatico, senza cancellare il ramo e come bozza' {
        BeforeAll {
            Reset-Stub
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
            $result = Invoke-PullRequest $checkout @{ PULL_REQUEST_AUTO_COMPLETE = 'False'; PULL_REQUEST_DELETE_SOURCE_BRANCH = 'False'; PULL_REQUEST_DRAFT = 'True' }
            $requests = Get-StubRequests
            $created = $requests | Where-Object method -EQ 'POST'
            $completion = $requests | Where-Object method -EQ 'PATCH'
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'apre la PR come bozza' { $created.body.isDraft | Should -BeTrue }

        It 'non attiva il completamento automatico' { $completion.body.autoCompleteSetBy | Should -BeNullOrEmpty }

        It 'non cancella il ramo al completamento' { $completion.body.completionOptions.deleteSourceBranch | Should -BeFalse }
    }

    It 'usa la strategia di completamento indicata' {
        Reset-Stub
        $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
        Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
        Invoke-PullRequest $checkout @{ PULL_REQUEST_MERGE_STRATEGY = 'squash' } | Out-Null
        (Get-StubRequests | Where-Object method -EQ 'PATCH').body.completionOptions.mergeStrategy | Should -Be 'squash'
    }

    Context 'con l''API che risponde con un errore' {
        BeforeAll {
            Reset-Stub -Status 500
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
            $result = Invoke-PullRequest $checkout
        }

        It 'fallisce' { $result.ExitCode | Should -Be 1 }

        It 'segnala l''errore della PR' { $result.Output | Should -Match '##vso\[task\.logissue type=error\]pull request: ' }
    }

    Context 'con l''attesa del completamento e la PR che entra nella destinazione' {
        BeforeAll {
            Reset-Stub -Statuses @('active', 'active', 'completed')
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
            $result = Invoke-PullRequest $checkout @{ PULL_REQUEST_WAIT_MINUTES = '1'; PULL_REQUEST_WAIT_INTERVAL_SECONDS = '0.05' }
            $requests = Get-StubRequests
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'legge la PR finche'' non e'' completata' { (Get-PullRequestReads 101).Count | Should -Be 3 }

        It 'cerca le valutazioni delle policy della PR nel suo progetto' {
            $evaluations = @($requests | Where-Object { $_.method -eq 'GET' -and $_.url -match '/policy/evaluations\?' })
            $evaluations.Count | Should -Be 2
            [uri]::UnescapeDataString($evaluations[0].url) | Should -Match '^/org/Contoso Shop/_apis/policy/evaluations\?artifactId=vstfs:///CodeReview/CodeReviewId/project-id/101&'
        }

        It 'dice che la PR e'' entrata nella destinazione' { $result.Output | Should -Match 'PR 101 completata in main' }
    }

    Context 'con l''attesa del completamento e la PR abbandonata' {
        BeforeAll {
            Reset-Stub -Statuses @('active', 'abandoned')
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
            $result = Invoke-PullRequest $checkout @{ PULL_REQUEST_WAIT_MINUTES = '1'; PULL_REQUEST_WAIT_INTERVAL_SECONDS = '0.05' }
        }

        It 'fallisce' { $result.ExitCode | Should -Be 1 }

        It 'nomina la PR abbandonata' { $result.Output | Should -Match '##vso\[task\.logissue type=error\]pull request: PR 101 abbandonata' }
    }

    Context 'con l''attesa del completamento e una policy bloccante che rifiuta la PR' {
        BeforeAll {
            Reset-Stub -Evaluations @(
                (New-PolicyEvaluation 'Quality del documento' 'rejected'),
                (New-PolicyEvaluation 'Controllo facoltativo' 'rejected' $false),
                (New-PolicyEvaluation 'Revisori' 'approved')
            )
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
            $result = Invoke-PullRequest $checkout @{ PULL_REQUEST_WAIT_MINUTES = '1'; PULL_REQUEST_WAIT_INTERVAL_SECONDS = '0.05' }
        }

        It 'fallisce' { $result.ExitCode | Should -Be 1 }

        It 'nomina la PR e la policy bloccante, non quella facoltativa' {
            $result.Output | Should -Match '##vso\[task\.logissue type=error\]pull request: PR 101 rifiutata dalla policy bloccante Quality del documento'
            $result.Output | Should -Not -Match 'Controllo facoltativo'
        }
    }

    Context 'con l''attesa del completamento e la PR ancora attiva allo scadere del tempo' {
        BeforeAll {
            Reset-Stub
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
            $result = Invoke-PullRequest $checkout @{ PULL_REQUEST_WAIT_MINUTES = '0.005'; PULL_REQUEST_WAIT_INTERVAL_SECONDS = '0.05' }
        }

        It 'fallisce' { $result.ExitCode | Should -Be 1 }

        It 'dice che la PR non e'' completata nel tempo indicato' { $result.Output | Should -Match '##vso\[task\.logissue type=error\]pull request: PR 101 non completata entro 0[.,]005 minuti' }

        It 'ha letto la PR piu'' di una volta prima di arrendersi' { (Get-PullRequestReads 101).Count | Should -BeGreaterThan 1 }
    }

    Context 'con l''attesa del completamento e la parte uguale a quella della destinazione' {
        BeforeAll {
            Reset-Stub
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'uguale' }
            $result = Invoke-PullRequest $checkout @{ PULL_REQUEST_WAIT_MINUTES = '1'; PULL_REQUEST_WAIT_INTERVAL_SECONDS = '0.05' }
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'non aspetta nessuna PR' {
            @(Get-StubRequests | Where-Object { $_.url -match '/pullrequests/\d+\?|/policy/evaluations' }).Count | Should -Be 0
            $result.Output | Should -Not -Match 'Attesa'
        }
    }

    Context 'con l''attesa del completamento e la PR <Kind>' -ForEach @(
        @{ Kind = 'in bozza'; Environment = @{ PULL_REQUEST_DRAFT = 'True' } },
        @{ Kind = 'senza completamento automatico'; Environment = @{ PULL_REQUEST_AUTO_COMPLETE = 'False' } }
    ) {
        BeforeAll {
            Reset-Stub
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
            $result = Invoke-PullRequest $checkout (@{ PULL_REQUEST_WAIT_MINUTES = '1'; PULL_REQUEST_WAIT_INTERVAL_SECONDS = '0.05' } + $Environment)
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'non legge la PR' { (Get-PullRequestReads 101).Count | Should -Be 0 }

        It 'avvisa che non aspetta' { $result.Output | Should -Match '##vso\[task\.logissue type=warning\]pull request: PR 101 in bozza o senza completamento automatico: nessuna attesa' }
    }

    Context 'senza attesa del completamento' {
        BeforeAll {
            Reset-Stub -Statuses @('completed')
            $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
            Write-Files $checkout.Clone @{ "$Generated/contoso.shop.ai.dsl" = 'nuova' }
            $result = Invoke-PullRequest $checkout @{ PULL_REQUEST_WAIT_MINUTES = '0' }
        }

        It 'termina senza errori' { $result.ExitCode | Should -Be 0 -Because $result.Output }

        It 'apre la PR' { @(Get-StubRequests | Where-Object method -EQ 'POST').Count | Should -Be 1 }

        It 'non legge la PR ne'' le sue policy' {
            @(Get-StubRequests | Where-Object { $_.method -eq 'GET' -and $_.url -match '/pullrequests/\d+\?|/policy/evaluations' }).Count | Should -Be 0
        }

        It 'non avvisa' { $result.Output | Should -Not -Match 'type=warning' }
    }

    It 'azureRepos-pull-request.yaml riceve il tempo massimo di attesa, zero per default, e l''intervallo delle letture' {
        $template = [IO.File]::ReadAllText((Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Common/Steps/azureRepos-pull-request.yaml")) -replace "`r`n", "`n"
        $template | Should -Match '(?m)^  - name: waitMinutes\n    type: number\n    default: 0$'
        $template | Should -Match '(?m)^  - name: waitIntervalSeconds\n    type: number\n    default: 20$'
        $template | Should -Match '(?m)^      PULL_REQUEST_WAIT_MINUTES: \$\{\{ parameters\.waitMinutes \}\}$'
        $template | Should -Match '(?m)^      PULL_REQUEST_WAIT_INTERVAL_SECONDS: \$\{\{ parameters\.waitIntervalSeconds \}\}$'
    }

    It 'fallisce senza il ramo' {
        Reset-Stub
        $checkout = New-Checkout @{ "$Generated/contoso.shop.ai.dsl" = 'vecchia' }
        $result = Invoke-PullRequest $checkout @{ PULL_REQUEST_BRANCH = '' }
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'PULL_REQUEST_PATHS, PULL_REQUEST_BRANCH e PULL_REQUEST_TITLE sono obbligatori'
    }
}
