# SPDX-License-Identifier: Apache-2.0

# La decisione di un Task in forma MADR, con una sola regola per la verifica delle fonti della PR
# (PullRequestSources.ps1) e per la registrazione nel corpus (DecisionRegistration.ps1). Il Task si scrive in HTML,
# dall'editor della board, o in Markdown: l'HTML diventa Markdown con pandoc e la regola guarda solo il Markdown.

. "$PSScriptRoot/../Common/DocumentLanguage.ps1"
. "$PSScriptRoot/../Pandoc/Pandoc.ps1"

$TaskDecisionIdPattern = '\d{4}-[a-z0-9-]+'
# I contenitori e gli stili dell'editor della board non sono testo: senza div e span nativi pandoc li scioglie, e
# senza HTML grezzo non li riscrive nel Markdown.
$TaskDecisionPandocArguments = @('-f', 'html-native_divs-native_spans', '-t', 'gfm-raw_html', '--wrap=none')

function Test-DecisionHtmlHasText([string]$Html) {
    $text = [Net.WebUtility]::HtmlDecode(($Html -replace '<[^>]*>', ' '))
    return [bool]($text -replace '\s+', '').Length
}

function ConvertTo-DecisionMarkdown([string]$Text, [bool]$IsMarkdown) {
    if ($IsMarkdown) { return $Text }
    if (-not (Test-DecisionHtmlHasText $Text)) { return '' }
    $html = Join-Path ([IO.Path]::GetTempPath()) "task-decision-$(New-Guid).html"
    $markdown = [IO.Path]::ChangeExtension($html, '.md')
    try {
        [IO.File]::WriteAllText($html, $Text)
        Invoke-Pandoc $html $markdown $TaskDecisionPandocArguments 0
        return ([IO.File]::ReadAllText($markdown) -replace "`r`n", "`n").TrimEnd() + "`n"
    }
    finally { Remove-Item -LiteralPath $html, $markdown -ErrorAction SilentlyContinue }
}

function ConvertTo-HeadingText([string]$Heading) {
    return (($Heading -replace '[*_`]', '') -replace '\s+', ' ').Trim()
}

function Get-DecisionHeadings([string]$Markdown, [int]$Level) {
    $marker = '#' * $Level
    $fenced = $false
    foreach ($line in "$Markdown" -split "`r?`n") {
        if ($line -match '^\s*(```|~~~)') { $fenced = -not $fenced; continue }
        if (-not $fenced -and $line -match "^$marker\s+(.+?)(\s+#+)?\s*$") { ConvertTo-HeadingText $Matches[1] }
    }
}

function Get-TaskDecisionTitle([string]$Markdown, [string]$TaskTitle) {
    $heading = @(Get-DecisionHeadings $Markdown 1) | Select-Object -First 1
    if ($heading) { return $heading }
    return $TaskTitle
}

function Get-SupersededDecision([string]$Text) {
    $label = [regex]::Escape($DocumentLanguage.AdrSupersedesLabel)
    if ($Text -match "(?im)^\W*$label\b[^\r\n]*?($TaskDecisionIdPattern)") { return $Matches[1] }
    return $null
}

function Get-DecisionFrontmatterStatus([string]$Content) {
    $match = [regex]::Match($Content, '\A---\r?\n(.*?)\r?\n---(\r?\n|$)', 'Singleline')
    if (-not $match.Success) { return $null }
    $status = [regex]::Match($match.Groups[1].Value, '(?m)^status:\s*(\S+)\s*$')
    if ($status.Success) { return $status.Groups[1].Value }
    return $null
}

function Get-SectionIssues([string[]]$Headings) {
    $labels = $DocumentLanguage.TaskDecision
    $present = [Collections.Generic.List[object]]::new()
    foreach ($section in @($DocumentLanguage.AdrTaskSections)) {
        $index = [Array]::IndexOf($Headings, $section)
        if ($index -lt 0) { $labels.MissingSection -f $section; continue }
        $present.Add(@{ Name = $section; Index = $index })
    }
    for ($next = 1; $next -lt $present.Count; $next++) {
        $previous = $present[$next - 1]
        if ($present[$next].Index -lt $previous.Index) { $labels.SectionOrder -f $present[$next].Name, $previous.Name }
    }
}

# ReadStatus riceve Context e l'identificativo di una decisione del corpus e ne restituisce lo stato, o niente se la
# decisione non c'e'. Senza ReadStatus la regola della sostituzione non si verifica.
function Get-TaskDecisionIssues([string]$Markdown, [scriptblock]$ReadStatus, $Context) {
    if (-not "$Markdown".Trim()) { return @($DocumentLanguage.TaskDecision.Missing) }
    $issues = @(Get-SectionIssues ([string[]]@(Get-DecisionHeadings $Markdown 2)))
    $superseded = Get-SupersededDecision $Markdown
    if ($superseded -and $ReadStatus -and (& $ReadStatus $Context $superseded) -ne 'accepted') {
        $issues += $DocumentLanguage.TaskDecision.Superseded -f $superseded
    }
    return $issues
}
