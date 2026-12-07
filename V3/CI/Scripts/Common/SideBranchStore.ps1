# SPDX-License-Identifier: Apache-2.0

# Un ramo dell'origin come archivio del lavoro pagato, condiviso da tutte le run di tutti i rami: chi salva una voce
# toglie quella che la sostituisce, cosi' il ramo tiene solo il lavoro in corso. Chi scrive costruisce il commit sopra
# l'ultimo stato letto; se un'altra run ha scritto nel frattempo il push viene respinto, si rilegge il ramo e si
# riprova, cosi' nessuna voce delle altre run si perde.

$SideStoreAttempts = 5

function Invoke-SideStoreGit {
    $authorization = if ($env:SYSTEM_ACCESSTOKEN) { @('-c', "http.extraheader=AUTHORIZATION: bearer $env:SYSTEM_ACCESSTOKEN") } else { @() }
    $output = git @authorization @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' '): $output" }
    return @($output | ForEach-Object { "$_" })
}

function Get-SideStoreReference([string]$Branch) {
    return "refs/remotes/origin/$Branch"
}

# Legge il ramo dall'origin: restituisce il riferimento locale, o niente se nessuna run ha ancora scritto.
function Update-SideStore([string]$Branch) {
    if (-not "$(Invoke-SideStoreGit ls-remote origin "refs/heads/$Branch")".Trim()) { return $null }
    Invoke-SideStoreGit fetch -q origin "+refs/heads/${Branch}:$(Get-SideStoreReference $Branch)" | Out-Null
    return Get-SideStoreReference $Branch
}

function Test-SideStoreFile([string]$Reference, [string]$Path) {
    if (-not $Reference) { return $false }
    git cat-file -e "${Reference}:$Path" 2>$null
    $found = $LASTEXITCODE -eq 0
    $global:LASTEXITCODE = 0
    return $found
}

function Read-SideStoreJson([string]$Reference, [string]$Path) {
    if (-not (Test-SideStoreFile $Reference $Path)) { return $null }
    return (Invoke-SideStoreGit cat-file blob "${Reference}:$Path") -join "`n" | ConvertFrom-Json -AsHashtable
}

# Il file salvato sotto Folder torna nel percorso Path del checkout byte per byte.
function Restore-SideStoreFile([string]$Reference, [string]$Folder, [string]$Path) {
    Invoke-SideStoreGit restore "--source=${Reference}:$Folder" --worktree -- $Path | Out-Null
}

function Get-SideStorePaths([string]$Reference) {
    if (-not $Reference) { return @() }
    return @(Invoke-SideStoreGit -c core.quotePath=false ls-tree -r --name-only $Reference)
}

# Files associa a ogni percorso del ramo un testo o un file del checkout da copiare com'e'; i percorsi gia' nel ramo
# che corrispondono a un'espressione di Removed si tolgono prima.
function New-SideStoreCommit([string]$Parent, [System.Collections.IDictionary]$Files, [string[]]$Message, [string[]]$Removed = @()) {
    $index = Join-Path ([IO.Path]::GetTempPath()) "side-store-index-$(New-Guid)"
    $previous = $env:GIT_INDEX_FILE
    $written = [Collections.Generic.List[string]]::new()
    try {
        $env:GIT_INDEX_FILE = $index
        if ($Parent) { Invoke-SideStoreGit read-tree $Parent | Out-Null } else { Invoke-SideStoreGit read-tree --empty | Out-Null }
        $obsolete = @(Invoke-SideStoreGit -c core.quotePath=false ls-files | Where-Object { $path = $_; $Removed | Where-Object { $path -match $_ } })
        # A gruppi, per restare sotto il limite della riga di comando.
        for ($start = 0; $start -lt $obsolete.Count; $start += 100) {
            Invoke-SideStoreGit update-index --force-remove -- @($obsolete[$start..([math]::Min($start + 99, $obsolete.Count - 1))]) | Out-Null
        }
        foreach ($path in $Files.Keys) {
            $content = $Files[$path]
            $source = if ($content -is [IO.FileInfo]) { $content.FullName } else {
                $temporary = [IO.Path]::GetTempFileName()
                $written.Add($temporary)
                [IO.File]::WriteAllText($temporary, "$content")
                $temporary
            }
            $blob = "$(Invoke-SideStoreGit hash-object -w --no-filters -- $source)".Trim()
            Invoke-SideStoreGit update-index --add --cacheinfo "100644,$blob,$path" | Out-Null
        }
        $tree = "$(Invoke-SideStoreGit write-tree)".Trim()
        $name = if ($env:BUILD_REQUESTEDFOR) { $env:BUILD_REQUESTEDFOR } else { 'Pipeline' }
        $email = if ($env:BUILD_REQUESTEDFOREMAIL) { $env:BUILD_REQUESTEDFOREMAIL } else { 'pipeline@noreply.local' }
        $arguments = @('-c', "user.name=$name", '-c', "user.email=$email", 'commit-tree', $tree)
        if ($Parent) { $arguments += @('-p', $Parent) }
        foreach ($paragraph in $Message) { $arguments += @('-m', $paragraph) }
        return "$(@(Invoke-SideStoreGit @arguments)[-1])".Trim()
    }
    finally {
        $env:GIT_INDEX_FILE = $previous
        Remove-Item $index -ErrorAction SilentlyContinue
        $written | ForEach-Object { Remove-Item $_ -ErrorAction SilentlyContinue }
    }
}

function Save-SideStoreFiles([string]$Branch, [System.Collections.IDictionary]$Files, [string[]]$Message, [string[]]$Removed = @()) {
    $reference = Get-SideStoreReference $Branch
    for ($attempt = 1; ; $attempt++) {
        $parent = "$(git rev-parse -q --verify "$reference^{commit}" 2>$null)".Trim()
        $global:LASTEXITCODE = 0
        $commit = New-SideStoreCommit $parent $Files $Message $Removed
        try {
            Invoke-SideStoreGit push -q origin "${commit}:refs/heads/$Branch" | Out-Null
            Invoke-SideStoreGit update-ref $reference $commit | Out-Null
            return
        }
        catch {
            if ($attempt -ge $SideStoreAttempts) { throw }
            Update-SideStore $Branch | Out-Null
        }
    }
}
