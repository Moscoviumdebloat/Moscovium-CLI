# =============================================================================
# Applying, reverting and reporting on tweaks.
#
# Most tweaks are a list of values: registry values, or the system values in
# 15-System.ps1. Three are actions rather than state ("kind" in the catalog) and
# cannot be undone: RestorePoint, CleanDisk, CleanTemp.
# =============================================================================

function Test-TweakNeedsAdmin {
    param([Parameter(Mandatory)]$Tweak)

    if ($Tweak.kind -ne 'Registry') { return $true }

    foreach ($value in @($Tweak.registry)) {
        if ($value.type -eq 'DirectX') { continue }
        if (Test-SystemValueType $value.type) { return $true }
        if ((Resolve-RegistryPath -FullPath $value.path).NeedsAdmin) { return $true }
    }
    return $false
}

function Get-TweakStatus {
    param([Parameter(Mandatory)]$Tweak)

    if ($Tweak.kind -ne 'Registry') { return 'Action' }

    # A service or task this PC does not have cannot be applied or missing.
    $values = @($Tweak.registry | Where-Object {
        -not (Test-SystemValueType $_.type) -or (Get-TweakValueSnapshot -Item $_)
    })
    if ($values.Count -eq 0) { return 'Unknown' }

    $applied = 0
    foreach ($value in $values) {
        try { if (Test-RegistryValueApplied -Desired $value) { $applied++ } }
        catch { Write-Log "Status check failed for $($value.path)\$($value.name): $($_.Exception.Message)" 'WARN' }
    }

    if ($applied -eq 0)             { return 'NotApplied' }
    if ($applied -eq $values.Count) { return 'Applied' }
    return 'Partial'
}

function Get-ActivePowerScheme {
    try {
        $output = & powercfg.exe /getactivescheme 2>&1
        $match = [regex]::Match(($output -join ' '), '([0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12})')
        if ($match.Success) { return $match.Groups[1].Value }
    }
    catch { Write-Log "Could not read active power scheme: $($_.Exception.Message)" 'WARN' }
    return $null
}

function Invoke-TweakAction {
    param([Parameter(Mandatory)]$Tweak)

    switch ($Tweak.kind) {

        'RestorePoint' {
            Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction Stop
            Checkpoint-Computer -Description 'Moscovium CLI' -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop
            return
        }

        'CleanDisk' {
            # /verylowdisk runs every handler silently and exits on its own.
            $process = Start-Process -FilePath 'cleanmgr.exe' -ArgumentList '/verylowdisk' -PassThru -Wait -ErrorAction Stop
            if ($process.ExitCode -ne 0) {
                Write-Log "cleanmgr exited with code $($process.ExitCode)" 'WARN'
            }
            return
        }

        'CleanTemp' {
            $roots = @($env:TEMP, (Join-Path $env:SystemRoot 'Temp')) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
            $removed = 0

            foreach ($root in $roots) {
                # Files in use will fail; that is expected and not an error.
                Get-ChildItem -LiteralPath $root -Force -ErrorAction SilentlyContinue | ForEach-Object {
                    try {
                        Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction Stop
                        $removed++
                    }
                    catch { }
                }
            }

            Write-Info "Removed $removed item(s) from $($roots.Count) temp folder(s)."
            return
        }

        default { throw "Unknown tweak kind '$($Tweak.kind)'." }
    }
}

function Invoke-TweakApply {
    param(
        [Parameter(Mandatory)]$Tweak,
        [Parameter(Mandatory)]$BackupRecord
    )

    $needsAdmin = Test-TweakNeedsAdmin -Tweak $Tweak

    # Dry run is checked before elevation so an unelevated preview still shows
    # the whole plan, including the parts that would need admin to carry out.
    if ($Ctx.DryRun) {
        Write-Status -Glyph (Get-Glyph 'Info') -Color (Get-Color 'Warn') -Message $Tweak.name -MessageColor (Get-Color 'Warn')

        if ($needsAdmin -and -not $Ctx.IsAdmin) {
            Write-Info 'needs administrator - would be skipped at this elevation'
        }

        if ($Tweak.kind -ne 'Registry') {
            Write-Info "would run action: $($Tweak.kind)"
        }
        else {
            foreach ($value in @($Tweak.registry)) {
                $label = if ($value.name) { $value.name } else { '(Default)' }
                Write-Info ("would set {0}\{1} = {2} ({3})" -f $value.path, $label, $value.value, $value.type)
            }
        }

        $Ctx.Skipped++
        return
    }

    if ($needsAdmin -and -not $Ctx.IsAdmin) {
        Write-Warn "$($Tweak.name) - skipped, needs administrator."
        $Ctx.Skipped++
        return
    }

    $entry = [pscustomobject]@{
        kind   = $Tweak.kind
        values = @()
        extra  = $null
    }

    try {
        if ($Tweak.kind -ne 'Registry') {
            Invoke-TweakAction -Tweak $Tweak
            $BackupRecord.entries[$Tweak.name] = $entry
            Save-BackupRecord -Record $BackupRecord | Out-Null
        }
        else {
            # Snapshot everything and get it on disk before the first write, so a
            # failure part-way through, or a closed window, can still be undone.
            $present = [System.Collections.Generic.List[object]]::new()
            $entry.values = @(foreach ($value in @($Tweak.registry)) {
                $snapshot = Get-TweakValueSnapshot -Item $value
                if ($snapshot) { $present.Add($value); $snapshot }
                else { Write-Log "$($Tweak.name): this PC has no $($value.type) '$($value.path)'" }
            })
            if ($present.Count -eq 0) {
                Write-Warn "$($Tweak.name) - skipped, this PC does not have it."
                $Ctx.Skipped++
                return
            }
            $BackupRecord.entries[$Tweak.name] = $entry
            Save-BackupRecord -Record $BackupRecord | Out-Null

            foreach ($value in $present) { Set-TweakValue -Item $value }
        }

        Write-Ok $Tweak.name
        $Ctx.Applied++
    }
    catch {
        Write-Err "$($Tweak.name) - $($_.Exception.Message)"
        $Ctx.Failed++
    }
}

function Invoke-TweakRevert {
    param([Parameter(Mandatory)]$Tweak)

    $backup = Find-TweakBackup -TweakName $Tweak.name
    if (-not $backup) {
        Write-Warn "$($Tweak.name) - no backup found, nothing to revert."
        $Ctx.Skipped++
        return
    }

    $entry = $backup.Entry

    if ($Ctx.DryRun) {
        Write-Status -Glyph (Get-Glyph 'Info') -Color (Get-Color 'Warn') -Message $Tweak.name -MessageColor (Get-Color 'Warn')
        Write-Info "would restore from $(Split-Path -Leaf $backup.File)"
        $Ctx.Skipped++
        return
    }

    # The entry's kind, not the tweak's: 2.1.0 and older saved the power plan as
    # an action.
    if ($entry.kind -ne 'Registry') {
        if ($entry.kind -eq 'PowerPlan' -and $entry.extra -and $entry.extra.previousScheme) {
            try {
                & powercfg.exe -setactive $entry.extra.previousScheme | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "powercfg exited with code $LASTEXITCODE." }
                Write-Ok "$($Tweak.name) - restored power scheme $($entry.extra.previousScheme)"
                $Ctx.Applied++
            }
            catch {
                Write-Err "$($Tweak.name) - $($_.Exception.Message)"
                $Ctx.Failed++
            }
        }
        else {
            Write-Warn "$($Tweak.name) - '$($Tweak.kind)' actions cannot be undone."
            $Ctx.Skipped++
        }
        return
    }

    if ((Test-TweakNeedsAdmin -Tweak $Tweak) -and (-not $Ctx.IsAdmin)) {
        Write-Warn "$($Tweak.name) - skipped, needs administrator."
        $Ctx.Skipped++
        return
    }

    try {
        $createdKeys = [System.Collections.Generic.List[string]]::new()

        foreach ($snapshot in @($entry.values)) {
            $value = Find-OriginalValue -Snapshot $snapshot -Tweak $Tweak
            if ($value.existed) {
                # Uninstalled since: there is nothing left to put back.
                if ((Test-SystemValueType $value.type) -and -not (Get-TweakValueSnapshot -Item $value)) { continue }
                Set-TweakValue -Item $value
            }
            else {
                Remove-TweakValue -Item $value
                if (-not $value.keyExisted) { $createdKeys.Add($value.path) }
            }
        }

        # Drop keys this tweak created, deepest first so parents empty out. Only
        # keys that are genuinely empty are removed. This is what makes tweaks
        # like Classic Right-Click Menu (an empty marker key) actually revert.
        foreach ($path in ($createdKeys | Sort-Object -Property Length -Descending -Unique)) {
            if (Remove-EmptyRegistryKey -Path $path) { Write-Log "Removed created key $path" }
        }

        # Which backup was undone, so the drift check does not call it missing.
        $reverted = Get-StateTable -File 'reverted.json'
        $reverted[$Tweak.name] = Split-Path -Leaf $backup.File
        Save-StateTable -File 'reverted.json' -Table $reverted

        Write-Ok "$($Tweak.name) - reverted"
        $Ctx.Applied++
    }
    catch {
        Write-Err "$($Tweak.name) - $($_.Exception.Message)"
        $Ctx.Failed++
    }
}

# Named before the confirmation, so -Apply all cannot slip one of these past.
function Write-TweakRisk {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Tweaks)

    foreach ($tweak in $Tweaks) {
        if ($tweak.risk -ne 'Safe') { Write-Warn "$($tweak.name) [$($tweak.risk)] - $($tweak.description)" }
    }
}

function Invoke-Tweaks {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Tweaks,
        [ValidateSet('Apply', 'Revert')][string]$Mode = 'Apply'
    )

    if ($Tweaks.Count -eq 0) {
        Write-Warn 'No tweaks selected.'
        return
    }

    $verb = if ($Mode -eq 'Apply') { 'Applying' } else { 'Reverting' }
    Write-SectionHeading "$verb $($Tweaks.Count) tweak$(if ($Tweaks.Count -ne 1) { 's' })"

    $record = New-BackupRecord

    foreach ($tweak in $Tweaks) {
        if ($Mode -eq 'Apply') { Invoke-TweakApply -Tweak $tweak -BackupRecord $record }
        else                   { Invoke-TweakRevert -Tweak $tweak }
    }

    if ($Mode -eq 'Apply') {
        $path = Save-BackupRecord -Record $record
        if ($path) {
            Write-Line ''
            Write-Info "Undo snapshot: $path"
        }
    }

    Write-RunSummary
}

function Write-RunSummary {
    Write-Line ''
    $parts = @()
    if ($Ctx.Applied -gt 0) { $parts += "$($Ctx.Applied) succeeded" }
    if ($Ctx.Skipped -gt 0) { $parts += "$($Ctx.Skipped) skipped" }
    if ($Ctx.Failed  -gt 0) { $parts += "$($Ctx.Failed) failed" }
    if ($parts.Count -eq 0) { $parts += 'nothing to do' }

    $color = if ($Ctx.Failed -gt 0) { 'Red' } elseif ($Ctx.Skipped -gt 0) { 'Yellow' } else { 'Green' }
    Write-Line ('  ' + ($parts -join ', ') + '.') -Color $color

    if ($Ctx.DryRun) {
        Write-Line '  Dry run: nothing was changed.' -Color DarkYellow
    }

    $Ctx.Applied = 0; $Ctx.Skipped = 0; $Ctx.Failed = 0
}

# Tweaks applied here, never reverted, whose values have changed since. A value
# that a newer tweak also sets is that tweak's business: switching from one power
# plan to another is not drift.
function Get-DriftedTweak {
    $reverted = Get-StateTable -File 'reverted.json'
    $seen = @{}
    $claimed = @{}

    foreach ($backup in @(Get-BackupRecords)) {
        $file = Split-Path -Leaf $backup.File
        foreach ($property in $backup.Record.entries.PSObject.Properties) {
            if ($seen.ContainsKey($property.Name)) { continue }
            $seen[$property.Name] = $true
            if ($reverted[$property.Name] -eq $file) { continue }

            $tweak = $Ctx.Tweaks | Where-Object { $_.name -eq $property.Name -and $_.kind -eq 'Registry' } | Select-Object -First 1
            if (-not $tweak) { continue }

            $changed = @($tweak.registry | Where-Object {
                -not $claimed.ContainsKey("$($_.path)|$($_.name)") -and
                -not (Test-RegistryValueApplied -Desired $_) -and
                (Get-TweakValueSnapshot -Item $_)
            })
            foreach ($value in $tweak.registry) { $claimed["$($value.path)|$($value.name)"] = $true }
            if ($changed.Count -gt 0) { $tweak }
        }
    }
}

function Invoke-DriftCheck {
    $drifted = @(Get-DriftedTweak)
    if ($drifted.Count -eq 0) { Write-Ok 'Everything you applied is still in place.'; return }

    Write-Step "$($drifted.Count) tweak(s) you applied have changed since. A Windows update or another program can do that:"
    foreach ($tweak in $drifted) { Write-Info "- $($tweak.name)" }
    Write-TweakRisk -Tweaks $drifted
    if (Confirm-Action "Apply these $($drifted.Count) again?") { Invoke-Tweaks -Tweaks $drifted -Mode Apply }
}

function Show-TweakStatus {
    param([object[]]$Tweaks)

    if (-not $Tweaks -or $Tweaks.Count -eq 0) { $Tweaks = $Ctx.Tweaks }

    foreach ($category in $Ctx.TweakCategories) {
        $inCategory = @($Tweaks | Where-Object { $_.category -eq $category })
        if ($inCategory.Count -eq 0) { continue }

        $applied = @($inCategory | Where-Object { (Get-TweakStatus -Tweak $_) -eq 'Applied' }).Count
        Write-SectionHeading $category -Suffix "$applied/$($inCategory.Count)"

        foreach ($tweak in $inCategory) {
            $status = Get-TweakStatus -Tweak $tweak

            $glyph, $color, $label = switch ($status) {
                'Applied'    { (Get-Glyph 'Checked'),   (Get-Color 'Ok'),     'applied' }
                'Partial'    { (Get-Glyph 'Partial'),   (Get-Color 'Warn'),   'partial' }
                'NotApplied' { (Get-Glyph 'Unchecked'), (Get-Color 'Muted'),  '' }
                'Action'     { (Get-Glyph 'Action'),    (Get-Color 'AccentDim'), 'action' }
                default      { (Get-Glyph 'Info'),      (Get-Color 'Muted'),  'unknown' }
            }

            # The longest catalog name is 43 characters; pad past it so the
            # status column never runs into the name.
            Write-Line "  $glyph " -Color $color -NoNewline
            Write-Line $tweak.name.PadRight(46) -Color $(if ($status -eq 'NotApplied') { Get-Color 'Muted' } else { Get-Color 'Text' }) -NoNewline
            if ($tweak.risk -ne 'Safe') { $label = $label.PadRight(9) + $tweak.risk.ToLowerInvariant() }
            Write-Line $label -Color $color
        }
    }

    Write-Line ''
    $g = $Ctx.Theme.Glyph
    Write-Info ("legend   {0} applied   {1} partial   {2} not applied   {3} one-shot action" -f `
        $g.Checked, $g.Partial, $g.Unchecked, $g.Action)
}
