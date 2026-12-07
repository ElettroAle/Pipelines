# SPDX-License-Identifier: Apache-2.0

#Requires -Modules Pester

<#
.SYNOPSIS
    Test Pester per V3/CI/Scripts/Adr/TaskDecision.ps1

.DESCRIPTION
    La decisione di un Task si verifica con le funzioni condivise dalla verifica delle fonti della PR e dalla
    registrazione. La conversione dell'HTML usa pandoc vero: PANDOC_PATH evita lo scaricamento.
#>

BeforeAll {
    . (Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Scripts/Adr/TaskDecision.ps1")

    function New-Markdown([string[]]$Sections = @('Contesto e problema', 'Fattori decisionali', 'Opzioni considerate', 'Esito della decisione'), [string]$Title = 'Una scelta', [string]$Extra = '') {
        $heading = if ($Title) { @("# $Title", '') } else { @() }
        return (($heading + @($Sections | ForEach-Object { "## $_"; ''; 'Testo.'; '' })) -join "`n") + $Extra
    }

    $script:Accepted = { param($Statuses, [string]$Id) $Statuses[$Id] }
}

Describe 'ConvertTo-DecisionMarkdown' {
    It 'lascia il Markdown com''e''' {
        $markdown = New-Markdown
        ConvertTo-DecisionMarkdown $markdown $true | Should -BeExactly $markdown
    }

    It 'porta l''HTML in Markdown con intestazioni, enfasi, elenchi e link, senza i contenitori dell''editor' {
        $html = '<div><b>Stato:</b> accettata.</div><h1>Il <b>titolo</b></h1><div><h2>Contesto e problema</h2><p>x &amp; y <span style="color:red">rosso</span></p><h2>Esito della decisione</h2><ul><li>Uno</li></ul><p>Sostituisce <a href="0003-regole.md">0003-regole</a>.</p></div>'

        $markdown = ConvertTo-DecisionMarkdown $html $false

        $markdown | Should -Match '(?m)^# Il \*\*titolo\*\*$'
        $markdown | Should -Match '(?m)^## Contesto e problema$'
        $markdown | Should -Match '(?m)^x & y rosso$'
        $markdown | Should -Match '(?m)^- Uno$'
        $markdown | Should -Match '(?m)^Sostituisce \[0003-regole\]\(0003-regole\.md\)\.$'
        $markdown | Should -Not -Match '<div|<span'
    }

    It 'restituisce il testo vuoto per un HTML senza testo, senza chiamare pandoc' -ForEach @(@{ Html = '' }, @{ Html = '<div><br></div>' }, @{ Html = '<p>&nbsp;</p>' }) {
        $previous = $env:PANDOC_PATH
        $env:PANDOC_PATH = Join-Path ([IO.Path]::GetTempPath()) "pandoc-assente-$(New-Guid)"
        try { ConvertTo-DecisionMarkdown $Html $false | Should -BeExactly '' }
        finally { $env:PANDOC_PATH = $previous }
    }
}

Describe 'Get-TaskDecisionIssues' {
    It 'una decisione con le quattro sezioni in ordine non ha rilievi' {
        Get-TaskDecisionIssues (New-Markdown) | Should -BeNullOrEmpty
    }

    It 'ammette altre sezioni fra quelle obbligatorie' {
        Get-TaskDecisionIssues (New-Markdown @('Contesto e problema', 'Fattori decisionali', 'Opzioni considerate', 'Esito della decisione', 'Ulteriori informazioni')) | Should -BeNullOrEmpty
        Get-TaskDecisionIssues (New-Markdown @('Contesto e problema', 'Vincoli', 'Fattori decisionali', 'Opzioni considerate', 'Esito della decisione')) | Should -BeNullOrEmpty
    }

    It 'una decisione vuota manca' -ForEach @(@{ Text = '' }, @{ Text = "  `n " }, @{ Text = $null }) {
        Get-TaskDecisionIssues $Text | Should -Be @('decisione tecnica mancante')
    }

    It 'nomina ogni sezione mancante' {
        Get-TaskDecisionIssues (New-Markdown @('Contesto e problema', 'Esito della decisione')) | Should -Be @("sezione mancante 'Fattori decisionali'", "sezione mancante 'Opzioni considerate'")
    }

    It 'nomina le sezioni fuori ordine' {
        Get-TaskDecisionIssues (New-Markdown @('Contesto e problema', 'Opzioni considerate', 'Fattori decisionali', 'Esito della decisione')) | Should -Be @("sezioni fuori ordine: 'Opzioni considerate' prima di 'Fattori decisionali'")
    }

    It 'una sezione vale solo come intestazione di secondo livello, fuori dai blocchi di codice' {
        $markdown = "# Scelta`n`n### Contesto e problema`n`n## Fattori decisionali`n`n``````text`n## Opzioni considerate`n```````n`n## Esito della decisione`n"

        Get-TaskDecisionIssues $markdown | Should -Be @("sezione mancante 'Contesto e problema'", "sezione mancante 'Opzioni considerate'")
    }

    It 'riconosce l''intestazione con enfasi, spazi e cancelletti di chiusura' {
        $markdown = "## Contesto e problema ##`n`n## **Fattori**  decisionali`n`n## Opzioni considerate`n`n## Esito della decisione`n"

        Get-TaskDecisionIssues $markdown | Should -BeNullOrEmpty
    }

    It 'prende le sezioni dalla lingua del documento' {
        $DocumentLanguage = Get-DocumentLanguage 'EN'

        Get-TaskDecisionIssues (New-Markdown @('Context and Problem Statement', 'Decision Drivers', 'Considered Options', 'Decision Outcome')) | Should -BeNullOrEmpty
        Get-TaskDecisionIssues (New-Markdown @('Context and Problem Statement', 'Considered Options', 'Decision Outcome')) | Should -Be @("missing section 'Decision Drivers'")
    }

    It 'una sostituzione verso una decisione accettata del corpus passa' {
        $markdown = New-Markdown -Extra "`nSostituisce [0003-regole-di-rete](0003-regole-di-rete.md).`n"

        Get-TaskDecisionIssues $markdown $Accepted @{ '0003-regole-di-rete' = 'accepted' } | Should -BeNullOrEmpty
    }

    It 'una sostituzione verso una decisione <caso> nomina la decisione sostituita' -ForEach @(
        @{ caso = 'assente dal corpus'; Statuses = @{} }
        @{ caso = 'sostituita'; Statuses = @{ '0003-regole-di-rete' = 'superseded' } }
    ) {
        $markdown = New-Markdown -Extra "`nSostituisce 0003-regole-di-rete.`n"

        Get-TaskDecisionIssues $markdown $Accepted $Statuses | Should -Be @("la decisione sostituita '0003-regole-di-rete' non e' una decisione accettata del corpus")
    }

    It 'senza la lettura del corpus la sostituzione non si verifica' {
        Get-TaskDecisionIssues (New-Markdown -Extra "`nSostituisce 0042-inesistente.`n") | Should -BeNullOrEmpty
    }

    It 'senza una sostituzione non legge il corpus' {
        $reads = @{ Count = 0 }
        Get-TaskDecisionIssues (New-Markdown) { param($Reads) $Reads.Count++ } $reads | Should -BeNullOrEmpty
        $reads.Count | Should -Be 0
    }
}

Describe 'Get-TaskDecisionTitle' {
    It 'e'' l''intestazione di primo livello, senza enfasi' {
        Get-TaskDecisionTitle "# Il **titolo** dell'ADR`n`n## Contesto e problema`n" 'Titolo del Task' | Should -Be "Il titolo dell'ADR"
    }

    It 'senza intestazione di primo livello e'' il titolo del Task' {
        Get-TaskDecisionTitle (New-Markdown -Title '') 'Titolo del Task' | Should -Be 'Titolo del Task'
    }
}

Describe 'Get-DecisionFrontmatterStatus' {
    It 'legge lo stato dal frontmatter' {
        Get-DecisionFrontmatterStatus "---`nstatus: accepted`ndate: 2026-01-01`n---`n`n# Titolo`n" | Should -Be 'accepted'
        Get-DecisionFrontmatterStatus "---`r`nstatus: superseded`r`n---`r`n" | Should -Be 'superseded'
    }

    It 'senza frontmatter non ha stato' {
        Get-DecisionFrontmatterStatus "# Titolo`n`nstatus: accepted`n" | Should -BeNullOrEmpty
    }
}

Describe 'Get-SupersededDecision' {
    It 'trova la decisione che l''etichetta della lingua nomina, anche in un link' {
        Get-SupersededDecision "Testo.`n`n- Sostituisce [0003-regole-di-rete](0003-regole-di-rete.md)." | Should -Be '0003-regole-di-rete'
    }

    It 'senza etichetta non c''e'' sostituzione' {
        Get-SupersededDecision 'Riprende 0003-regole-di-rete.' | Should -BeNullOrEmpty
    }
}
