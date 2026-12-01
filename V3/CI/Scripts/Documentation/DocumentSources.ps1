# SPDX-License-Identifier: Apache-2.0

# Le sorgenti del documento (Write-DocumentSources.ps1, Promote-Documentation.ps1, Test-DocumentSources.ps1).
# Ogni run che scrive il documento registra nel checkout, per ogni repository sorgente, il ramo letto, il commit e il
# suo albero git, lo stesso per il repository dei passi che lo scrivono, e l'impronta SHA-256 di ogni file generato.
# La run del ramo principale che trova nella bozza gli stessi alberi ne copia il documento, gia' verificato, invece
# di riscriverlo; il controllo di qualita' confronta ogni file generato con la sua impronta invece di rigenerarlo.

function Split-DocumentList([string]$Value) {
    return @("$Value" -split ';' | ForEach-Object { ($_.Trim() -replace '\\', '/').TrimEnd('/') } | Where-Object { $_ })
}

# Una variabile della pipeline non definita arriva come la sua macro, $(nome), non come stringa vuota.
function Get-DocumentSetting([string]$Value, [string]$Default) {
    $text = "$Value".Trim() -replace '^\$\(.*\)$', ''
    if ($text) { return $text }
    return $Default
}

function Get-DocumentBranchSetting([string]$Value, [string]$Default) {
    return (Get-DocumentSetting $Value $Default) -replace '^refs/heads/', ''
}

function Get-DocumentListSetting([string]$Value, [string[]]$Default) {
    $list = Split-DocumentList (Get-DocumentSetting $Value '')
    if ($list) { return $list }
    return $Default
}

function Get-DocumentSourcesSettings {
    $target = Get-DocumentBranchSetting $env:TARGET_BRANCH 'main'
    return @{
        DraftBranch        = Get-DocumentBranchSetting $env:DRAFT_BRANCH 'staging'
        TargetBranch       = $target
        SourceBranch       = Get-DocumentBranchSetting $env:SOURCE_BRANCH $target
        SourcesFile        = Get-DocumentSetting $env:DOCUMENT_SOURCES_FILE '.document-sources'
        SourcesDirectory   = Get-DocumentSetting $env:DOCUMENT_SOURCES_DIRECTORY ''
        Repositories       = Split-DocumentList (Get-DocumentSetting $env:DOCUMENT_SOURCE_REPOSITORIES '')
        TemplatesDirectory = Get-DocumentSetting $env:DOCUMENT_TEMPLATES_DIRECTORY ''
        GeneratedPaths     = Get-DocumentListSetting $env:DOCUMENT_GENERATED_PATHS @('docs/architecture/c4/generated')
        DocumentPaths      = Get-DocumentListSetting $env:DOCUMENT_PATHS @('docs/architecture', 'docs/decisions')
    }
}

function Get-DocumentGitAuthorization {
    if ($env:SYSTEM_ACCESSTOKEN) { return @('-c', "http.extraheader=AUTHORIZATION: bearer $env:SYSTEM_ACCESSTOKEN") }
    return @()
}

function Invoke-DocumentGit([string]$Directory) {
    $authorization = Get-DocumentGitAuthorization
    $output = git -C $Directory @authorization @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' '): $output" }
    return @($output | ForEach-Object { "$_" })
}

function Test-DocumentRemoteBranch([string]$Directory, [string]$Branch) {
    return [bool]"$(Invoke-DocumentGit $Directory ls-remote origin "refs/heads/$Branch")".Trim()
}

function Get-SourceCheckout($Settings, [string]$Repository) {
    if (-not $Settings.SourcesDirectory) { throw 'DOCUMENT_SOURCES_DIRECTORY e'' obbligatoria: la cartella con il checkout di ogni repository sorgente' }
    return Join-Path $Settings.SourcesDirectory $Repository
}

# Il ramo letto e' il ramo sorgente della run; un repository che non lo ha si legge su main.
function Get-SourceRecord($Settings, [string]$Repository) {
    $directory = Get-SourceCheckout $Settings $Repository
    if (-not (Test-Path (Join-Path $directory '.git'))) { throw "checkout di $Repository assente in $directory" }
    $branch = if (Test-DocumentRemoteBranch $directory $Settings.SourceBranch) { $Settings.SourceBranch } else { 'main' }
    return [ordered]@{
        repository = $Repository
        branch     = $branch
        commit     = "$(Invoke-DocumentGit $directory rev-parse HEAD)".Trim()
        tree       = "$(Invoke-DocumentGit $directory rev-parse 'HEAD^{tree}')".Trim()
    }
}

function Get-DocumentRepositoryName([string]$Origin) {
    return ($Origin.Trim().TrimEnd('/') -split '[\\/]')[-1] -replace '\.git$', ''
}

function Get-TemplatesCheckout($Settings) {
    if (-not $Settings.TemplatesDirectory) { throw 'DOCUMENT_TEMPLATES_DIRECTORY e'' obbligatoria: il checkout del repository dei passi che scrivono la documentazione' }
    if (-not (Test-Path (Join-Path $Settings.TemplatesDirectory '.git'))) { return $null }
    return $Settings.TemplatesDirectory
}

function Get-TemplatesRecord($Settings) {
    $directory = Get-TemplatesCheckout $Settings
    if (-not $directory) { throw "checkout dei passi della documentazione assente in $($Settings.TemplatesDirectory)" }
    return [ordered]@{
        repository = Get-DocumentRepositoryName "$(Invoke-DocumentGit $directory remote get-url origin)"
        commit     = "$(Invoke-DocumentGit $directory rev-parse HEAD)".Trim()
        tree       = "$(Invoke-DocumentGit $directory rev-parse 'HEAD^{tree}')".Trim()
    }
}

# Gli a capo non contano: lo stesso testo scritto su Linux o portato su Windows con CRLF ha la stessa impronta.
function Get-ContentFingerprint([byte[]]$Bytes) {
    $normalized = [Collections.Generic.List[byte]]::new($Bytes.Length)
    for ($index = 0; $index -lt $Bytes.Length; $index++) {
        if ($Bytes[$index] -eq 13 -and $index + 1 -lt $Bytes.Length -and $Bytes[$index + 1] -eq 10) { continue }
        $normalized.Add($Bytes[$index])
    }
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($normalized.ToArray())).ToLowerInvariant()
}

function Get-FileFingerprint([string]$Path) {
    return Get-ContentFingerprint ([IO.File]::ReadAllBytes([IO.Path]::GetFullPath($Path, (Get-Location).Path)))
}

function ConvertTo-DocumentPath([string]$Path) {
    return [IO.Path]::GetRelativePath((Get-Location).Path, $Path) -replace '\\', '/'
}

function Get-GeneratedFiles($Settings) {
    $files = foreach ($path in $Settings.GeneratedPaths) {
        $full = [IO.Path]::GetFullPath($path, (Get-Location).Path)
        if (Test-Path $full -PathType Container) { Get-ChildItem -Path $full -Recurse -File | ForEach-Object { ConvertTo-DocumentPath $_.FullName } }
        elseif (Test-Path $full -PathType Leaf) { ConvertTo-DocumentPath $full }
    }
    return @($files | Sort-Object -Unique -CaseSensitive)
}

function Get-GeneratedFingerprints($Settings) {
    $fingerprints = [ordered]@{}
    foreach ($file in Get-GeneratedFiles $Settings) { $fingerprints[$file] = Get-FileFingerprint $file }
    return $fingerprints
}

function Write-DocumentSources($Settings) {
    if (-not $Settings.Repositories) { throw 'DOCUMENT_SOURCE_REPOSITORIES e'' obbligatoria: i repository sorgente del documento' }
    $sources = [ordered]@{
        sources   = @($Settings.Repositories | ForEach-Object { Get-SourceRecord $Settings $_ })
        templates = Get-TemplatesRecord $Settings
        generated = Get-GeneratedFingerprints $Settings
    }
    $path = [IO.Path]::GetFullPath($Settings.SourcesFile, (Get-Location).Path)
    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    [IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $sources -Depth 5) + "`n")
    return $sources
}

function Update-DocumentRemoteBranch([string]$Branch) {
    Invoke-DocumentGit . fetch -q origin "+refs/heads/${Branch}:refs/remotes/origin/$Branch" | Out-Null
}

function Get-RepositoryObject([string]$Branch, [string]$Path) {
    return "refs/remotes/origin/${Branch}:$($Path -replace '\\', '/' -replace '^\./', '')"
}

function Test-RepositoryObject([string]$Object) {
    git cat-file -e $Object 2>$null
    $found = $LASTEXITCODE -eq 0
    $global:LASTEXITCODE = 0
    return $found
}

function Read-DraftSources($Settings) {
    if (-not (Test-DocumentRemoteBranch . $Settings.DraftBranch)) { return $null }
    Update-DocumentRemoteBranch $Settings.DraftBranch
    $object = Get-RepositoryObject $Settings.DraftBranch $Settings.SourcesFile
    if (-not (Test-RepositoryObject $object)) { return $null }
    return (Invoke-DocumentGit . show $object) -join "`n" | ConvertFrom-Json
}

function Get-SourceTree($Settings, [string]$Repository) {
    $directory = Get-SourceCheckout $Settings $Repository
    if (-not (Test-Path (Join-Path $directory '.git'))) { return $null }
    return "$(Invoke-DocumentGit $directory rev-parse 'HEAD^{tree}')".Trim()
}

function Get-TemplatesTree($Settings) {
    $directory = Get-TemplatesCheckout $Settings
    if (-not $directory) { return $null }
    return "$(Invoke-DocumentGit $directory rev-parse 'HEAD^{tree}')".Trim()
}

# La bozza vale come documento ufficiale solo se ogni repository che documenta arriva nel ramo principale con
# lo stesso albero: un commit in piu', anche se non tocca la documentazione, chiede una nuova stesura. Vale anche
# per i passi che l'hanno scritta: passi diversi scriverebbero un altro documento.
function Get-PromotionObstacle($Settings, $Draft) {
    if ($null -eq $Draft) { return "nessun $($Settings.SourcesFile) nel ramo $($Settings.DraftBranch)" }
    $sources = @($Draft.sources | Where-Object { $_ })
    if (-not $sources.Count) { return "$($Settings.SourcesFile) del ramo $($Settings.DraftBranch) non elenca repository sorgente" }
    foreach ($source in $sources) {
        $tree = Get-SourceTree $Settings $source.repository
        if (-not $tree) { return "checkout di $($source.repository) assente" }
        if ($tree -ne $source.tree) { return "$($source.repository) arriva in $($Settings.TargetBranch) con un albero diverso da quello della bozza" }
    }
    if (-not $Draft.templates) { return "$($Settings.SourcesFile) del ramo $($Settings.DraftBranch) non registra i passi che hanno scritto la bozza" }
    $templatesTree = Get-TemplatesTree $Settings
    if (-not $templatesTree) { return 'checkout dei passi della documentazione assente' }
    if ($templatesTree -ne $Draft.templates.tree) { return "$($Draft.templates.repository), i passi che scrivono la documentazione, arriva con un albero diverso da quello della bozza" }
    return $null
}

# Ogni cartella del documento diventa quella della bozza, file tolti compresi: la PR della run porta la bozza.
function Copy-DraftDocument($Settings) {
    $source = "refs/remotes/origin/$($Settings.DraftBranch)"
    foreach ($path in $Settings.DocumentPaths) {
        Remove-Item -Recurse -Force ([IO.Path]::GetFullPath($path, (Get-Location).Path)) -ErrorAction SilentlyContinue
        if (Test-RepositoryObject (Get-RepositoryObject $Settings.DraftBranch $path)) { Invoke-DocumentGit . restore "--source=$source" --worktree -- $path | Out-Null }
    }
}

function Invoke-DocumentationPromotion($Settings) {
    $draft = Read-DraftSources $Settings
    $obstacle = Get-PromotionObstacle $Settings $draft
    if ($obstacle) { return @{ Promoted = $false; Message = "Nessuna promozione della bozza, la documentazione si riscrive: $obstacle" } }
    Copy-DraftDocument $Settings
    return @{ Promoted = $true; Message = "Documento della bozza di $($Settings.DraftBranch) copiato nel checkout ($($Settings.DocumentPaths -join ', ')): stesse sorgenti e stessi passi, nessuna nuova stesura" }
}

function Read-DocumentSources($Settings) {
    $path = [IO.Path]::GetFullPath($Settings.SourcesFile, (Get-Location).Path)
    if (-not (Test-Path $path -PathType Leaf)) { return $null }
    return [IO.File]::ReadAllText($path) | ConvertFrom-Json -AsHashtable
}

# Senza il file delle sorgenti si guarda se la PR cambia file generati: una PR che non ne tocca nessuno passa.
function Get-UnrecordedChanges($Settings) {
    if (-not $Settings.TargetBranch) { return @() }
    git rev-parse --verify --quiet "origin/$($Settings.TargetBranch)^{commit}" > $null
    if ($LASTEXITCODE -ne 0) { $global:LASTEXITCODE = 0; return @() }
    return @(git -c core.quotePath=false diff --name-only "origin/$($Settings.TargetBranch)...HEAD" -- @($Settings.GeneratedPaths) | Where-Object { $_ })
}

function Get-DocumentSourcesIssues($Settings) {
    $sources = Read-DocumentSources $Settings
    if ($null -eq $sources) {
        return @(Get-UnrecordedChanges $Settings | ForEach-Object { "file generato cambiato senza $($Settings.SourcesFile): $_" })
    }
    $recorded = if ($sources.generated) { $sources.generated } else { @{} }
    $issues = [Collections.Generic.List[string]]::new()
    foreach ($file in Get-GeneratedFiles $Settings) {
        if (-not $recorded.Contains($file)) { $issues.Add("file generato non registrato in $($Settings.SourcesFile): $file"); continue }
        if ((Get-FileFingerprint $file) -ne $recorded[$file]) { $issues.Add("file generato diverso dalla sua impronta in $($Settings.SourcesFile): $file") }
    }
    foreach ($file in @($recorded.Keys | Sort-Object)) {
        if (-not (Test-Path ([IO.Path]::GetFullPath($file, (Get-Location).Path)) -PathType Leaf)) { $issues.Add("file generato registrato in $($Settings.SourcesFile) e assente: $file") }
    }
    return @($issues)
}
