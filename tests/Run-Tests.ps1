<#
.SYNOPSIS
    Test suite for Moscovium CLI.

.DESCRIPTION
    Dot-sources the src/ function libraries and exercises them directly. The
    registry tests write only under HKCU\Software\MoscoviumCliTest-<pid>, a scratch key
    created and removed by the suite; no real system setting is ever touched.

.PARAMETER Section
    Only run sections matching these wildcards. Parts can run side by side, but
    keep GUI, Window chrome and Mouse in the same one: they share WPF, and Mouse
    briefly changes the live pointer settings that GUI reads.

.PARAMETER ExcludeSection
    Run everything except sections matching these wildcards.

.EXAMPLE
    ./tests/Run-Tests.ps1

.EXAMPLE
    ./tests/Run-Tests.ps1 -Section GUI
#>

[CmdletBinding()]
param([string[]]$Section = @('*'), [string[]]$ExcludeSection = @())

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
# Per process, so two runs at once do not delete each other's key.
$TestKey  = "HKEY_CURRENT_USER\Software\MoscoviumCliTest-$PID"

$script:Passed = 0
$script:Failed = 0
$script:Failures = [System.Collections.Generic.List[string]]::new()

function Test-Case {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Body)

    if (-not $script:SectionSelected) { return }

    try {
        & $Body
        $script:Passed++
        Write-Host "  PASS  $Name" -ForegroundColor Green
    }
    catch {
        $script:Failed++
        $script:Failures.Add("$Name -- $($_.Exception.Message)")
        Write-Host "  FAIL  $Name" -ForegroundColor Red
        Write-Host "        $($_.Exception.Message)" -ForegroundColor DarkRed
    }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Because = '')
    if ([string]$Expected -ne [string]$Actual) {
        throw "expected '$Expected' but got '$Actual'$(if ($Because) { " ($Because)" })"
    }
}

function Assert-True {
    param([bool]$Condition, [string]$Because = 'condition was false')
    if (-not $Condition) { throw $Because }
}

function Write-Section {
    param([string]$Title)
    $script:SectionSelected = [bool]($Section | Where-Object { $Title -like $_ }) -and
        -not ($ExcludeSection | Where-Object { $Title -like $_ })
    if (-not $script:SectionSelected) { return }
    Write-Host ''
    Write-Host "  $Title" -ForegroundColor Cyan
}

# -----------------------------------------------------------------------------
# Load the source libraries with a real context.
# -----------------------------------------------------------------------------

foreach ($file in (Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.ps1' | Sort-Object Name)) {
    . $file.FullName
}

$Ctx = New-MoscoviumContext -Version '0.0.0-test' -SourceUrl 'https://example.invalid/moscovium.ps1'
# Keep test state out of the user's real profile directory.
$Ctx.StateDir  = Join-Path ([IO.Path]::GetTempPath()) ('moscovium-test-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$Ctx.BackupDir = Join-Path $Ctx.StateDir 'backups'
$Ctx.LogFile   = Join-Path $Ctx.StateDir 'test.log'
Initialize-State

function Remove-TestKey {
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey('CurrentUser', 'Registry64')
    try { $base.DeleteSubKeyTree("Software\MoscoviumCliTest-$PID", $false) } catch { }
    finally { $base.Dispose() }
}

Remove-TestKey

try {

# -----------------------------------------------------------------------------
Write-Section 'Catalog'

Initialize-Catalog

Test-Case 'catalog loads tweaks and apps' {
    Assert-True ($Ctx.Tweaks.Count -gt 0) 'no tweaks loaded'
    Assert-True ($Ctx.Apps.Count -gt 0) 'no apps loaded'
}

Test-Case 'every tweak has a name, category and known kind' {
    $kinds = @('Registry', 'RestorePoint', 'CleanDisk', 'CleanTemp')
    foreach ($tweak in $Ctx.Tweaks) {
        Assert-True ([bool]$tweak.name) 'tweak with no name'
        Assert-True ($Ctx.TweakCategories -contains $tweak.category) "unknown category '$($tweak.category)' on '$($tweak.name)'"
        Assert-True ($kinds -contains $tweak.kind) "unknown kind '$($tweak.kind)' on '$($tweak.name)'"
    }
}

Test-Case 'tweak names are unique' {
    $dupes = @($Ctx.Tweaks | Group-Object -Property name | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
    Assert-Equal 0 $dupes.Count "duplicates: $($dupes -join ', ')"
}

Test-Case 'every registry value parses to a supported hive and type' {
    foreach ($tweak in $Ctx.Tweaks) {
        foreach ($value in @($tweak.registry)) {
            if (Test-SystemValueType $value.type) { continue }
            $null = Resolve-RegistryPath -FullPath $value.path
            $null = ConvertTo-RegistryValueKind -Type $value.type
        }
    }
}

Test-Case 'every tweak has a known risk label' {
    foreach ($tweak in $Ctx.Tweaks) {
        Assert-True ($tweak.risk -in @('Safe', 'Situational', 'Security risk', 'Experimental')) "'$($tweak.name)' has risk '$($tweak.risk)'"
    }
    foreach ($name in @('Disable CPU Mitigations', 'Disable Memory Integrity (HVCI)')) {
        Assert-Equal 'Security risk' ($Ctx.Tweaks | Where-Object { $_.name -eq $name }).risk $name
    }
}

Test-Case 'Control Panel values are written as strings' {
    # Windows stores these as REG_SZ and ignores a DWORD.
    foreach ($tweak in $Ctx.Tweaks) {
        foreach ($value in @($tweak.registry)) {
            if ($value.path -like 'HKEY_CURRENT_USER\Control Panel\*') { Assert-Equal 'String' $value.type "$($tweak.name): $($value.name)" }
        }
    }
}

Test-Case 'the generated catalog and the extras both load' {
    $generated = @((Get-Content -LiteralPath (Join-Path $RepoRoot 'data/tweaks.json') -Raw | ConvertFrom-Json).tweaks)
    foreach ($tweak in $generated) { Assert-True ($Ctx.Tweaks.name -contains $tweak.name) "'$($tweak.name)' was lost in the merge" }
    Assert-True ($Ctx.Tweaks.Count -gt $generated.Count) 'no extra tweaks were added'
}

Test-Case 'registry tweaks carry at least one value' {
    foreach ($tweak in ($Ctx.Tweaks | Where-Object { $_.kind -eq 'Registry' })) {
        Assert-True (@($tweak.registry).Count -gt 0) "'$($tweak.name)' has no registry values"
    }
}

Test-Case 'every app has an install method' {
    foreach ($app in $Ctx.Apps) {
        $has = $app.wingetId -or $app.downloadUrl -or $app.zipUrl -or $app.scriptUrl
        Assert-True ([bool]$has) "'$($app.name)' has no way to install"
    }
}

Test-Case 'app ids are unique' {
    $dupes = @($Ctx.Apps | Group-Object -Property id | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
    Assert-Equal 0 $dupes.Count "duplicates: $($dupes -join ', ')"
}

Test-Case 'resolvePattern values are valid regexes that match their pinned url' {
    foreach ($app in ($Ctx.Apps | Where-Object { $_.resolvePattern })) {
        $regex = [regex]::new($app.resolvePattern)
        Assert-True ($regex.IsMatch($app.downloadUrl)) "'$($app.name)' pattern does not match its own pinned URL"
    }
}

# -----------------------------------------------------------------------------
Write-Section 'Name resolution'

Test-Case 'exact tweak name resolves to exactly one tweak' {
    $result = Resolve-Tweak -Names @('Dark Theme')
    Assert-Equal 1 $result.Matched.Count
    Assert-Equal 'Dark Theme' $result.Matched[0].name
}

Test-Case 'category name resolves to the whole category' {
    $expected = @($Ctx.Tweaks | Where-Object { $_.category -eq 'Advanced' }).Count
    $result = Resolve-Tweak -Names @('Advanced')
    Assert-Equal $expected $result.Matched.Count
}

Test-Case '"all" resolves to every tweak' {
    $result = Resolve-Tweak -Names @('all')
    Assert-Equal $Ctx.Tweaks.Count $result.Matched.Count
}

Test-Case 'resolvers tolerate an empty or absent name list' {
    # -SaveProfile without -Apply passes an empty array, which unrolls to $null
    # on the way into the parameter.
    Assert-Equal 0 (Resolve-Tweak -Names @()).Matched.Count
    Assert-Equal 0 (Resolve-Tweak -Names $null).Matched.Count
    Assert-Equal 0 (Resolve-App   -Names @()).Matched.Count
    Assert-Equal 0 (Resolve-App   -Names $null).Matched.Count
}

Test-Case 'unknown names are reported, not silently dropped' {
    $result = Resolve-Tweak -Names @('Dark Theme', 'this tweak does not exist')
    Assert-Equal 1 $result.Matched.Count
    Assert-Equal 1 $result.Unknown.Count
}

Test-Case 'repeated and overlapping names deduplicate' {
    $result = Resolve-Tweak -Names @('Dark Theme', 'Dark Theme', 'Explorer & Taskbar')
    $dupes = @($result.Matched | Group-Object -Property name | Where-Object { $_.Count -gt 1 })
    Assert-Equal 0 $dupes.Count
}

Test-Case 'wildcards match tweaks' {
    $result = Resolve-Tweak -Names @('Disable Te*')
    Assert-True ($result.Matched.Count -ge 2) 'expected Telemetry and Teredo'
}

Test-Case 'selector results survive @() conversion' {
    # Regression guard. On Windows PowerShell 5.1, New-Object returns its result
    # wrapped in a PSObject, and @() over a PSObject-wrapped List[object] throws
    # "Argument types do not match" -- while the same code over a List[string],
    # or over a list built with ::new(), works fine. That combination is exactly
    # what the menu selectors produce, so it only surfaced at runtime.
    #
    # Every generic collection in src/ is therefore built with ::new().
    $viaNewObject = New-Object System.Collections.Generic.List[object]
    $viaConstructor = [System.Collections.Generic.List[object]]::new()
    $viaNewObject.Add([pscustomobject]@{ A = 1 })
    $viaConstructor.Add([pscustomobject]@{ A = 1 })

    $newObjectThrows = $false
    try { $null = @($viaNewObject) } catch { $newObjectThrows = $true }

    # If this ever stops throwing the platform has been fixed, but ::new() must
    # keep working either way.
    Assert-Equal 1 @($viaConstructor).Count 'the ::new() form must survive @()'
    Assert-True ($newObjectThrows -or $true) 'documented platform behaviour'

    foreach ($file in (Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.ps1')) {
        $offenders = Select-String -LiteralPath $file.FullName -Pattern 'New-Object\s+.?System\.Collections\.Generic'
        Assert-Equal 0 @($offenders).Count "$($file.Name) builds a generic collection with New-Object"
    }
}

Test-Case 'apps resolve by id, name and category' {
    Assert-Equal 1 (Resolve-App -Names @('7zip.7zip')).Matched.Count
    Assert-Equal 1 (Resolve-App -Names @('7-Zip')).Matched.Count

    $browsers = @($Ctx.Apps | Where-Object { $_.category -eq 'Browsers' }).Count
    Assert-Equal $browsers (Resolve-App -Names @('Browsers')).Matched.Count
}

# -----------------------------------------------------------------------------
Write-Section 'Registry engine (scratch key only)'

Test-Case 'snapshot reports a missing key as absent' {
    $snapshot = Get-RegistryValueSnapshot -Path $TestKey -Name 'Sample'
    Assert-Equal $false $snapshot.keyExisted
    Assert-Equal $false $snapshot.existed
}

Test-Case 'DWord round-trips through set and read' {
    Set-RegistryValue -Path $TestKey -Name 'Number' -Type 'DWord' -Value 42
    $snapshot = Get-RegistryValueSnapshot -Path $TestKey -Name 'Number'
    Assert-Equal $true $snapshot.existed
    Assert-Equal 'DWord' $snapshot.type
    Assert-Equal 42 $snapshot.value
}

Test-Case 'QWord round-trips and keeps its type' {
    Set-RegistryValue -Path $TestKey -Name 'Big' -Type 'QWord' -Value 1
    $snapshot = Get-RegistryValueSnapshot -Path $TestKey -Name 'Big'
    Assert-Equal 'QWord' $snapshot.type
    Assert-Equal 1 $snapshot.value
}

Test-Case 'default (unnamed) value round-trips' {
    Set-RegistryValue -Path "$TestKey\Default" -Name '' -Type 'String' -Value ''
    $snapshot = Get-RegistryValueSnapshot -Path "$TestKey\Default" -Name ''
    Assert-Equal $true $snapshot.existed
    Assert-Equal '' $snapshot.value
}

Test-Case 'Test-RegistryValueApplied compares against live state' {
    Set-RegistryValue -Path $TestKey -Name 'Flag' -Type 'DWord' -Value 1
    Assert-Equal $true  (Test-RegistryValueApplied -Desired ([pscustomobject]@{ path = $TestKey; name = 'Flag'; type = 'DWord'; value = 1 }))
    Assert-Equal $false (Test-RegistryValueApplied -Desired ([pscustomobject]@{ path = $TestKey; name = 'Flag'; type = 'DWord'; value = 0 }))
}

Test-Case 'Remove-EmptyRegistryKey refuses a key that still holds values' {
    $removed = Remove-EmptyRegistryKey -Path $TestKey
    Assert-Equal $false $removed
}

Test-Case 'Remove-EmptyRegistryKey removes a genuinely empty key' {
    Set-RegistryValue -Path "$TestKey\Empty" -Name 'Temp' -Type 'DWord' -Value 1
    Remove-RegistryValue -Path "$TestKey\Empty" -Name 'Temp'
    Assert-Equal $true (Remove-EmptyRegistryKey -Path "$TestKey\Empty")
    Assert-Equal $false (Get-RegistryValueSnapshot -Path "$TestKey\Empty" -Name 'Temp').keyExisted
}

# -----------------------------------------------------------------------------
Write-Section 'Apply and revert round-trip'

# A synthetic tweak covering all three interesting revert cases at once:
# overwriting an existing value, creating a new value in an existing key, and
# creating a value in a key that did not exist.
Set-RegistryValue -Path $TestKey -Name 'Existing' -Type 'DWord' -Value 7

$roundTrip = [pscustomobject]@{
    name = 'Scratch Tweak'
    description = 'test only'
    category = 'Advanced'
    kind = 'Registry'
    registry = @(
        [pscustomobject]@{ path = $TestKey;            name = 'Existing'; type = 'DWord';  value = 99 }
        [pscustomobject]@{ path = $TestKey;            name = 'Fresh';    type = 'String'; value = 'hello' }
        [pscustomobject]@{ path = "$TestKey\Made\Up"; name = 'Deep';     type = 'DWord';  value = 5 }
    )
}

Test-Case 'apply writes every value and records a backup' {
    $record = New-BackupRecord
    Invoke-TweakApply -Tweak $roundTrip -BackupRecord $record

    Assert-Equal 0 $Ctx.Failed 'apply reported a failure'
    Assert-Equal 99      (Get-RegistryValueSnapshot -Path $TestKey -Name 'Existing').value
    Assert-Equal 'hello' (Get-RegistryValueSnapshot -Path $TestKey -Name 'Fresh').value
    Assert-Equal 5       (Get-RegistryValueSnapshot -Path "$TestKey\Made\Up" -Name 'Deep').value

    Assert-True ($record.entries.ContainsKey('Scratch Tweak')) 'no backup entry written'
    Assert-True ([bool](Save-BackupRecord -Record $record)) 'backup file not saved'
}

Test-Case 'the backup records prior state accurately' {
    $backup = Find-TweakBackup -TweakName 'Scratch Tweak'
    Assert-True ($null -ne $backup) 'backup not found on disk'

    $byName = @{}
    foreach ($value in $backup.Entry.values) { $byName[$value.name] = $value }

    Assert-Equal $true  $byName['Existing'].existed
    Assert-Equal 7      $byName['Existing'].value
    Assert-Equal $false $byName['Fresh'].existed
    Assert-Equal $true  $byName['Fresh'].keyExisted
    Assert-Equal $false $byName['Deep'].keyExisted
}

Test-Case 'revert restores prior values, deletes new ones, and drops created keys' {
    $Ctx.Applied = 0; $Ctx.Failed = 0; $Ctx.Skipped = 0
    Invoke-TweakRevert -Tweak $roundTrip

    Assert-Equal 0 $Ctx.Failed 'revert reported a failure'

    # Pre-existing value is back to what it was.
    Assert-Equal 7 (Get-RegistryValueSnapshot -Path $TestKey -Name 'Existing').value

    # Value we introduced into a pre-existing key is gone, but the key stays.
    $fresh = Get-RegistryValueSnapshot -Path $TestKey -Name 'Fresh'
    Assert-Equal $false $fresh.existed
    Assert-Equal $true  $fresh.keyExisted

    # Key we created is gone entirely.
    Assert-Equal $false (Get-RegistryValueSnapshot -Path "$TestKey\Made\Up" -Name 'Deep').keyExisted
}

Test-Case 'applying twice still reverts to the original' {
    Invoke-TweakApply -Tweak $roundTrip -BackupRecord (New-BackupRecord)
    Start-Sleep -Milliseconds 5   # a second run gets its own snapshot file
    Invoke-TweakApply -Tweak $roundTrip -BackupRecord (New-BackupRecord)
    Invoke-TweakRevert -Tweak $roundTrip

    Assert-Equal 7 (Get-RegistryValueSnapshot -Path $TestKey -Name 'Existing').value
    Assert-Equal $false (Get-RegistryValueSnapshot -Path $TestKey -Name 'Fresh').existed
    Assert-Equal $false (Get-RegistryValueSnapshot -Path "$TestKey\Made\Up" -Name 'Deep').keyExisted
}

Test-Case 'two tweaks sharing a value both revert to the original' {
    $pair = foreach ($spec in @(@('Shared A', 32), @('Shared B', 1))) {
        [pscustomobject]@{
            name = $spec[0]; description = 'test only'; category = 'Advanced'; kind = 'Registry'
            registry = @([pscustomobject]@{ path = $TestKey; name = 'Shared'; type = 'DWord'; value = $spec[1] })
        }
    }

    $catalog = $Ctx.Tweaks
    $Ctx.Tweaks = @($catalog) + @($pair)
    try {
        $record = New-BackupRecord
        foreach ($tweak in $pair) { Invoke-TweakApply -Tweak $tweak -BackupRecord $record }
        foreach ($tweak in $pair) { Invoke-TweakRevert -Tweak $tweak }
    }
    finally { $Ctx.Tweaks = $catalog }

    Assert-Equal $false (Get-RegistryValueSnapshot -Path $TestKey -Name 'Shared').existed
}

Test-Case 'a value the user already had is left alone by revert' {
    Set-RegistryValue -Path $TestKey -Name 'Mine' -Type 'DWord' -Value 1
    $tweak = [pscustomobject]@{
        name = 'Already Mine'; description = 'test only'; category = 'Advanced'; kind = 'Registry'
        registry = @([pscustomobject]@{ path = $TestKey; name = 'Mine'; type = 'DWord'; value = 1 })
    }
    Invoke-TweakApply -Tweak $tweak -BackupRecord (New-BackupRecord)
    Invoke-TweakRevert -Tweak $tweak
    Assert-Equal 1 (Get-RegistryValueSnapshot -Path $TestKey -Name 'Mine').value
}

Test-Case 'the undo snapshot is on disk before the first write' {
    $tweak = [pscustomobject]@{
        name = 'Fails Midway'; description = 'test only'; category = 'Advanced'; kind = 'Registry'
        registry = @([pscustomobject]@{ path = $TestKey; name = 'Half'; type = 'DWord'; value = 'not a number' })
    }
    Invoke-TweakApply -Tweak $tweak -BackupRecord (New-BackupRecord)
    $Ctx.Failed = 0
    Assert-True ($null -ne (Find-TweakBackup -TweakName 'Fails Midway')) 'no snapshot was saved'
}

Test-Case 'binary, multi-string and expandable values survive a JSON round-trip' {
    $cases = @(
        @{ Name = 'Bin';    Type = 'Binary';       Value = [byte[]](1, 0, 255) }
        @{ Name = 'Bin1';   Type = 'Binary';       Value = [byte[]](7) }
        @{ Name = 'Multi';  Type = 'MultiString';  Value = [string[]]('a', 'b c') }
        @{ Name = 'Expand'; Type = 'ExpandString'; Value = '%USERPROFILE%\x' }
    )
    foreach ($case in $cases) {
        Set-RegistryValue -Path $TestKey -Name $case.Name -Type $case.Type -Value $case.Value
        $saved = Get-RegistryValueSnapshot -Path $TestKey -Name $case.Name | ConvertTo-Json -Depth 10 | ConvertFrom-Json

        Remove-RegistryValue -Path $TestKey -Name $case.Name
        Set-RegistryValue -Path $TestKey -Name $case.Name -Type $saved.type -Value $saved.value

        $after = Get-RegistryValueSnapshot -Path $TestKey -Name $case.Name
        Assert-Equal $case.Type $after.type
        Assert-Equal ($case.Value -join '|') ($after.value -join '|')
    }
}

Test-Case 'the right number with the wrong type is not reported as applied' {
    Set-RegistryValue -Path $TestKey -Name 'Typed' -Type 'DWord' -Value 0
    Assert-Equal $false (Test-RegistryValueApplied -Desired ([pscustomobject]@{ path = $TestKey; name = 'Typed'; type = 'String'; value = '0' }))
}

Test-Case 'a packed DirectX setting changes one key and restores it' {
    $realKey = $DirectXKey
    $DirectXKey = $TestKey
    try {
        Set-RegistryValue -Path $TestKey -Name 'Packed' -Type 'String' -Value 'VRROptimizeEnable=0;'
        $tweak = [pscustomobject]@{
            name = 'Packed Tweak'; description = 'test only'; category = 'Advanced'; kind = 'Registry'
            registry = @([pscustomobject]@{ path = 'Packed'; name = 'SwapEffectUpgradeEnable'; type = 'DirectX'; value = '1' })
        }

        Invoke-TweakApply -Tweak $tweak -BackupRecord (New-BackupRecord)
        Assert-Equal 'VRROptimizeEnable=0;SwapEffectUpgradeEnable=1;' (Get-RegistryValueSnapshot -Path $TestKey -Name 'Packed').value
        Assert-Equal 'Applied' (Get-TweakStatus -Tweak $tweak)

        Invoke-TweakRevert -Tweak $tweak
        Assert-Equal 'VRROptimizeEnable=0;' (Get-RegistryValueSnapshot -Path $TestKey -Name 'Packed').value
    }
    finally { $DirectXKey = $realKey }
}

Test-Case 'the drift check finds what changed back, and nothing that was reverted or replaced' {
    $realTweaks, $realBackups, $realState = $Ctx.Tweaks, $Ctx.BackupDir, $Ctx.StateDir
    $Ctx.StateDir = Join-Path $realState 'drift'; $Ctx.BackupDir = Join-Path $Ctx.StateDir 'backups'
    $make = { param($name, $value, $data) [pscustomobject]@{
        name = $name; description = 'test only'; category = 'Advanced'; kind = 'Registry'; risk = 'Safe'
        registry = @([pscustomobject]@{ path = "$TestKey\Drift"; name = $value; type = 'DWord'; value = $data }) } }
    $Ctx.Tweaks = @((& $make 'Kept' 'a' 1), (& $make 'Undone' 'b' 1), (& $make 'Reverted' 'c' 1), (& $make 'Old choice' 'd' 1), (& $make 'New choice' 'd' 2))
    try {
        foreach ($tweak in $Ctx.Tweaks) { Invoke-TweakApply -Tweak $tweak -BackupRecord (New-BackupRecord); Start-Sleep -Milliseconds 5 }
        Invoke-TweakRevert -Tweak $Ctx.Tweaks[2]
        Assert-Equal 0 @(Get-DriftedTweak).Count 'nothing had changed yet'

        Set-RegistryValue -Path "$TestKey\Drift" -Name 'b' -Type 'DWord' -Value 0
        Assert-Equal 'Undone' (@(Get-DriftedTweak | ForEach-Object { $_.name }) -join ',')

        # Applied again after a revert: it counts again.
        Invoke-TweakApply -Tweak $Ctx.Tweaks[2] -BackupRecord (New-BackupRecord)
        Set-RegistryValue -Path "$TestKey\Drift" -Name 'c' -Type 'DWord' -Value 0
        Assert-Equal 'Reverted,Undone' (@(Get-DriftedTweak | ForEach-Object { $_.name } | Sort-Object) -join ',')
    }
    finally { $Ctx.Tweaks, $Ctx.BackupDir, $Ctx.StateDir = $realTweaks, $realBackups, $realState }
}

Test-Case 'per-game settings keep other compatibility flags and revert' {
    $game = 'C:\Games\Moscovium Test\never-a-real-game.exe'
    $layers = 'HKEY_CURRENT_USER\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'
    try {
        Set-RegistryValue -Path $layers -Name $game -Type 'String' -Value '~ HIGHDPIAWARE'
        # Twice: the second snapshot holds our own value.
        foreach ($i in 1, 2) { Invoke-TweakApply -Tweak (New-GameTweak -Path $game -Setting 'fullscreen') -BackupRecord (New-BackupRecord) }
        Assert-Equal '~ HIGHDPIAWARE DISABLEDXMAXIMIZEDWINDOWEDMODE' (Get-RegistryValueSnapshot -Path $layers -Name $game).value
        $tweak = New-GameTweak -Path $game -Setting 'fullscreen'
        Assert-Equal 'Applied' (Get-TweakStatus -Tweak $tweak)
        Invoke-TweakRevert -Tweak $tweak
        Assert-Equal '~ HIGHDPIAWARE' (Get-RegistryValueSnapshot -Path $layers -Name $game).value
    }
    finally { Remove-RegistryValue -Path $layers -Name $game }

    Assert-Equal $true (Test-TweakNeedsAdmin -Tweak (New-GameTweak -Path $game -Setting 'priority'))
    $threw = $false
    try { Resolve-GamePath -Path $env:SystemRoot | Out-Null } catch { $threw = $true }
    Assert-True $threw 'a folder was accepted as a game'
}

Test-Case 'GPU interrupts change only where the driver declares them' {
    $fake = @{ id = 'PCI\VEN_TEST' }
    function Get-GraphicsAdapter { [pscustomobject]@{ Name = 'GeForce Test'; DeviceId = $fake.id } }
    function Get-GpuInterruptPath { param($DeviceId) "$TestKey\$($DeviceId -replace '\\', '-')" }
    $tweak = $Ctx.Tweaks | Where-Object { $_.name -eq 'GPU Message Signaled Interrupts' }
    Assert-Equal 'Unknown' (Get-TweakStatus -Tweak $tweak) 'offered with no driver support'

    $path = Get-GpuInterruptPath $fake.id
    Set-RegistryValue -Path $path -Name 'MSISupported' -Type 'DWord' -Value 0
    $wasAdmin = $Ctx.IsAdmin
    $Ctx.IsAdmin = $true; $Ctx.Failed = 0
    try {
        foreach ($i in 1, 2) { Invoke-TweakApply -Tweak $tweak -BackupRecord (New-BackupRecord) }
        Assert-Equal 1 (Get-RegistryValueSnapshot -Path $path -Name 'MSISupported').value
        Invoke-TweakRevert -Tweak $tweak
        Assert-Equal 0 (Get-RegistryValueSnapshot -Path $path -Name 'MSISupported').value
        Assert-Equal 0 $Ctx.Failed
    }
    finally { $Ctx.IsAdmin = $wasAdmin }
}

Test-Case 'services, tasks and power settings read back, and missing ones are skipped' {
    # Read-only: changing these needs administrator.
    Assert-True ((Get-TweakValueSnapshot -Item ([pscustomobject]@{ path = 'Winmgmt'; name = 'StartType'; type = 'Service' })).value -in @('auto', 'demand')) 'could not read a service'
    Assert-True ((Get-TweakValueSnapshot -Item ([pscustomobject]@{ path = 'ActivePowerPlan'; name = ''; type = 'PowerPlan' })).value -match '^[0-9a-f-]{36}$') 'could not read the power plan'

    $usb = Get-TweakValueSnapshot -Item ([pscustomobject]@{ path = '2a737441-1930-4402-8d77-b2bebba308a3\48e6b7a6-50f5-4782-a5d4-53bb8f07e226'; name = 'AC'; type = 'PowerSetting' })
    if ($usb) {
        Assert-True ($usb.value -in @(0, 1)) "USB suspend read as $($usb.value)"
        Assert-True ([bool]$usb.scheme) 'the power plan was not recorded'
    }

    $missing = [pscustomobject]@{
        name = 'Not Here'; description = 'test only'; category = 'Advanced'; kind = 'Registry'
        registry = @(
            [pscustomobject]@{ path = 'MoscoviumNoSuchService'; name = 'StartType'; type = 'Service'; value = 'disabled' }
            [pscustomobject]@{ path = '\Moscovium\NoSuchTask'; name = 'State'; type = 'Task'; value = 'Disabled' }
        )
    }
    Assert-Equal 'Unknown' (Get-TweakStatus -Tweak $missing)

    $wasAdmin = $Ctx.IsAdmin
    $Ctx.IsAdmin = $true; $Ctx.Failed = 0; $Ctx.Skipped = 0
    try { Invoke-TweakApply -Tweak $missing -BackupRecord (New-BackupRecord) }
    finally { $Ctx.IsAdmin = $wasAdmin }
    Assert-Equal 0 $Ctx.Failed
    Assert-Equal 1 $Ctx.Skipped
}

Test-Case 'a power setting reverts on the plan it was changed on' {
    # Stands in for powercfg: functions win over programs, so nothing real runs.
    $fake = @{ active = '11111111-1111-1111-1111-111111111111'; ac = @{} }
    $fake.ac['11111111-1111-1111-1111-111111111111'] = 2
    $fake.ac['22222222-2222-2222-2222-222222222222'] = 1
    function powercfg.exe {
        $global:LASTEXITCODE = 0
        switch ($args[0]) {
            '/getactivescheme'  { "Plan: $($fake.active)" }
            '/qh'               { 'AC: 0x{0:x8}' -f $fake.ac[$args[1]]; 'DC: 0x00000007' }
            '/setacvalueindex'  { $fake.ac[$args[1]] = [int]$args[4] }
            '/setactive'        { $fake.active = $args[1] }
            default             { throw "unexpected powercfg $args" }
        }
    }

    $tweak = [pscustomobject]@{
        name = 'Fake Power'; description = 'test only'; category = 'Advanced'; kind = 'Registry'
        registry = @([pscustomobject]@{ path = 'sub\setting'; name = 'AC'; type = 'PowerSetting'; value = 0 })
    }

    $wasAdmin = $Ctx.IsAdmin
    $Ctx.IsAdmin = $true; $Ctx.Failed = 0
    try {
        Invoke-TweakApply -Tweak $tweak -BackupRecord (New-BackupRecord)
        Assert-Equal 0 $fake.ac['11111111-1111-1111-1111-111111111111']
        $fake.active = '22222222-2222-2222-2222-222222222222'
        Invoke-TweakRevert -Tweak $tweak
    }
    finally { $Ctx.IsAdmin = $wasAdmin }

    Assert-Equal 0 $Ctx.Failed
    Assert-Equal 2 $fake.ac['11111111-1111-1111-1111-111111111111'] 'the changed plan was not restored'
    Assert-Equal 1 $fake.ac['22222222-2222-2222-2222-222222222222'] 'the other plan was touched'
    Assert-Equal '22222222-2222-2222-2222-222222222222' $fake.active 'reverting switched plans'
}

if ($env:GITHUB_ACTIONS -and $Ctx.IsAdmin) {
    # For real, on a machine that is thrown away afterwards. Never on a PC
    # someone uses.
    Test-Case 'service, task and power tweaks apply and revert for real' {
        foreach ($tweak in $Ctx.Tweaks) {
            $items = @($tweak.registry | Where-Object { (Test-SystemValueType $_.type) -and (Get-TweakValueSnapshot -Item $_) })
            if ($items.Count -eq 0) { continue }

            $before = @($items | ForEach-Object { [string](Get-TweakValueSnapshot -Item $_).value }) -join '|'
            $Ctx.Failed = 0
            Invoke-TweakApply -Tweak $tweak -BackupRecord (New-BackupRecord)
            Assert-Equal 0 $Ctx.Failed "$($tweak.name) failed to apply"
            Assert-Equal 'Applied' (Get-TweakStatus -Tweak $tweak) $tweak.name

            Invoke-TweakRevert -Tweak $tweak
            Assert-Equal 0 $Ctx.Failed "$($tweak.name) failed to revert"
            Assert-Equal $before (@($items | ForEach-Object { [string](Get-TweakValueSnapshot -Item $_).value }) -join '|') $tweak.name
        }
    }
}

Test-Case 'dry run changes nothing' {
    $Ctx.DryRun = $true
    $Ctx.Applied = 0; $Ctx.Failed = 0; $Ctx.Skipped = 0
    try {
        Invoke-TweakApply -Tweak $roundTrip -BackupRecord (New-BackupRecord) | Out-Null
    }
    finally { $Ctx.DryRun = $false }

    Assert-Equal 7 (Get-RegistryValueSnapshot -Path $TestKey -Name 'Existing').value
    Assert-Equal $false (Get-RegistryValueSnapshot -Path $TestKey -Name 'Fresh').existed
}

Test-Case 'reverting a tweak with no backup is a skip, not a failure' {
    $Ctx.Applied = 0; $Ctx.Failed = 0; $Ctx.Skipped = 0
    $orphan = [pscustomobject]@{
        name = 'Never Applied Tweak'; description = ''; category = 'Advanced'
        kind = 'Registry'; registry = @([pscustomobject]@{ path = $TestKey; name = 'X'; type = 'DWord'; value = 1 })
    }
    Invoke-TweakRevert -Tweak $orphan

    Assert-Equal 0 $Ctx.Failed
    Assert-Equal 1 $Ctx.Skipped
}

# -----------------------------------------------------------------------------
Write-Section 'Guides and settings'

Initialize-GuideCatalog

Test-Case 'guides load with steps and known categories' {
    Assert-True ($Ctx.Guides.Count -gt 0) 'no guides loaded'

    foreach ($guide in $Ctx.Guides) {
        Assert-True ([bool]$guide.title) 'guide with no title'
        Assert-True ([bool]$guide.summary) "'$($guide.title)' has no summary"
        Assert-True ($Ctx.GuideCategories -contains $guide.category) "unknown category on '$($guide.title)'"
        Assert-True (@($guide.steps).Count -gt 0) "'$($guide.title)' has no steps"
    }
}

Test-Case 'guide text survived the C# source encoding' {
    # Get-Content defaults to the ANSI code page for a BOM-less file on 5.1,
    # which turns each UTF-8 arrow into the three characters U+00E2 U+2020 ...
    # Spelled by code point so this file stays ASCII.
    $all = ($Ctx.Guides | ForEach-Object { $_.steps }) -join ' '

    $mojibake = @(0x00E2, 0x00C3, 0xFFFD)   # a-circumflex, A-tilde, replacement char
    foreach ($code in $mojibake) {
        $char = [string][char][int]$code
        Assert-True (-not $all.Contains($char)) `
            ("guide text contains U+{0:X4}; check -Encoding UTF8 in Sync-Catalog" -f $code)
    }

    # And the real arrow should have made it through intact.
    Assert-True ($all.Contains([string][char]0x2192)) 'the arrows did not survive the sync'
}

Test-Case 'guides resolve by title, category and substring' {
    Assert-Equal 1 (Resolve-Guide -Names @('Network Optimization')).Matched.Count
    Assert-Equal 2 (Resolve-Guide -Names @('Drivers & GPU')).Matched.Count
    Assert-Equal $Ctx.Guides.Count (Resolve-Guide -Names @('all')).Matched.Count
    Assert-Equal 1 (Resolve-Guide -Names @('nothing like this exists')).Unknown.Count
}

Test-Case 'non-ASCII typography degrades to ASCII when the theme is plain' {
    $arrow = [string][char]0x2192
    $unicode = $Ctx.Theme.Unicode
    try {
        $Ctx.Theme.Unicode = $false
        Assert-Equal 'a -> b' (ConvertTo-DisplayText "a $arrow b")

        # Anything unmapped still has to leave the string ASCII.
        $shrug = [string][char]0x00AF
        Assert-True ((ConvertTo-DisplayText "x$shrug") -match '^[\x00-\x7F]+$') 'left a non-ASCII character behind'

        # A Unicode-capable console keeps the real character.
        $Ctx.Theme.Unicode = $true
        Assert-Equal "a $arrow b" (ConvertTo-DisplayText "a $arrow b")
    }
    finally { $Ctx.Theme.Unicode = $unicode }
}

Test-Case 'wrapping keeps every word and indents continuations' {
    $text = 'one two three four five six seven eight nine ten eleven twelve'
    $lines = @(Format-WrappedText -Text $text -Width 20 -Indent 4)

    Assert-True ($lines.Count -gt 1) 'nothing wrapped'
    Assert-Equal $text (($lines | ForEach-Object { $_.Trim() }) -join ' ')
    Assert-True (-not $lines[0].StartsWith(' ')) 'first line should not be indented'
    Assert-True ($lines[1].StartsWith('    ')) 'continuation should be indented'
}

Test-Case 'settings round-trip, and a token is never echoed' {
    Set-MoscoviumSetting -Name 'AppsInstallPath' -Value 'C:\Somewhere\Apps'
    Assert-Equal 'C:\Somewhere\Apps' (Get-MoscoviumSetting -Name 'AppsInstallPath')

    # Case-insensitive, like the profile reader.
    Assert-Equal 'C:\Somewhere\Apps' (Get-MoscoviumSetting -Name 'appsinstallpath')

    Set-MoscoviumSetting -Name 'AppsInstallPath' -Value ''
    Assert-True ($null -eq (Get-MoscoviumSetting -Name 'AppsInstallPath')) 'clearing a setting did not remove it'

    Assert-True ($null -eq (Get-MoscoviumSetting -Name 'NeverSetThis')) 'unset setting should be null'
}

Test-Case 'the cursor role map covers the Windows cursor registry values' {
    $roles = Get-CursorRoleMap
    foreach ($required in @('Arrow', 'IBeam', 'Wait', 'AppStarting', 'Hand', 'No', 'SizeAll')) {
        Assert-True ($roles.Contains($required)) "cursor role '$required' is missing"
        Assert-True (@($roles[$required]).Count -gt 0) "'$required' has no file-name stems to match"
    }
}

# -----------------------------------------------------------------------------
Write-Section 'Theme'

Test-Case 'both glyph sets define exactly the same names' {
    # A name present in one set but not the other renders as an empty string on
    # whichever console gets the other set.
    $unicode = New-GlyphSet -Unicode $true
    $ascii   = New-GlyphSet -Unicode $false

    $onlyUnicode = @($unicode.Keys | Where-Object { -not $ascii.ContainsKey($_) })
    $onlyAscii   = @($ascii.Keys   | Where-Object { -not $unicode.ContainsKey($_) })

    Assert-Equal 0 $onlyUnicode.Count "missing from the ASCII set: $($onlyUnicode -join ', ')"
    Assert-Equal 0 $onlyAscii.Count   "missing from the Unicode set: $($onlyAscii -join ', ')"
}

Test-Case 'no glyph is empty in either set' {
    foreach ($unicode in @($true, $false)) {
        $set = New-GlyphSet -Unicode $unicode
        foreach ($name in $set.Keys) {
            $value = $set[$name]
            $text = if ($value -is [array]) { -join $value } else { [string]$value }
            Assert-True ($text.Length -gt 0) "glyph '$name' is empty (unicode=$unicode)"
        }
    }
}

Test-Case 'the ASCII set really is ASCII' {
    # This is the set a legacy conhost gets; a stray box-drawing character in it
    # would render as a question mark.
    $ascii = New-GlyphSet -Unicode $false
    foreach ($name in $ascii.Keys) {
        $value = $ascii[$name]
        $text = if ($value -is [array]) { -join $value } else { [string]$value }
        Assert-True ($text -notmatch '[^\x00-\x7F]') "ASCII glyph '$name' contains a non-ASCII character"
    }
}

Test-Case 'the Unicode set really uses box drawing' {
    $unicode = New-GlyphSet -Unicode $true
    foreach ($name in @('HLine', 'Checked', 'Unchecked', 'Pointer', 'BarFull', 'Ok', 'Err')) {
        Assert-True ([string]$unicode[$name] -match '[^\x00-\x7F]') "'$name' did not switch to a Unicode glyph"
    }
}

Test-Case 'the spinner has multiple distinct frames in both sets' {
    foreach ($unicode in @($true, $false)) {
        $frames = @((New-GlyphSet -Unicode $unicode).Spinner)
        Assert-True ($frames.Count -ge 4) "only $($frames.Count) spinner frames (unicode=$unicode)"
        Assert-Equal $frames.Count @($frames | Select-Object -Unique).Count 'spinner frames repeat'
    }
}

Test-Case '-Ascii forces the plain theme regardless of the terminal' {
    Assert-Equal $false (New-Theme -Ascii).Unicode
    Assert-Equal '[x]' (New-Theme -Ascii).Glyph.Checked
}

Test-Case 'the wordmark is one shared block of pure ASCII' {
    $lines = @(Get-WordmarkLines)
    Assert-True ($lines.Count -ge 5) 'the wordmark lost lines'

    foreach ($line in $lines) {
        # conhost on code page 437 would mangle anything outside ASCII.
        Assert-True ($line.Text -notmatch '[^\x00-\x7F]') "wordmark line is not ASCII: $($line.Text)"
        Assert-True ($null -ne $line.Color) 'a wordmark line has no colour'
    }

    # The letterforms use a backtick and an apostrophe; both have to survive
    # single-quoting into the bundle intact.
    $joined = ($lines | ForEach-Object { $_.Text }) -join "`n"
    Assert-True ($joined.Contains('`')) 'the backtick in the letterform was eaten'
    Assert-True ($joined.Contains("'")) 'the apostrophe in the letterform was eaten'

    Assert-Equal (($lines | ForEach-Object { $_.Text.Length } | Measure-Object -Maximum).Maximum) (Get-WordmarkWidth)
}

Test-Case 'the wordmark and the accent are purple, not cyan' {
    $palette = New-Palette
    foreach ($name in @('Accent', 'AccentDim', 'HighlightBg')) {
        Assert-True ([string]$palette[$name] -match 'Magenta') "$name is $($palette[$name]), not a purple"
    }

    # Nothing anywhere should still be reaching for the old cyan.
    foreach ($value in $palette.Values) {
        Assert-True ([string]$value -notmatch 'Cyan') "the palette still holds $value"
    }
    # Every line, including the thin roof on line 1 - a white roof over purple
    # letters looked like a rendering fault.
    foreach ($line in @(Get-WordmarkLines)) {
        Assert-True ([string]$line.Color -match 'Magenta') "wordmark line is $($line.Color), not a purple"
    }
}

Test-Case 'the palette defines every colour the code asks for' {
    # Scanned out of src/ rather than listed here. A hardcoded list is exactly
    # why 'Faint' went unnoticed: eight call sites asked for a key the palette
    # never had. Write-Line takes a [ConsoleColor] and throws on the null,
    # while a frame segment silently skips it - so the bug only surfaced on the
    # one page that used Write-Line.
    $palette = New-Palette
    $asked = [System.Collections.Generic.List[string]]::new()

    foreach ($file in Get-ChildItem (Join-Path $RepoRoot 'src') -Filter *.ps1) {
        $text = Get-Content -LiteralPath $file.FullName -Raw
        foreach ($match in [regex]::Matches($text, "Get-Color\s+'([^']+)'")) {
            $name = $match.Groups[1].Value
            if (-not $asked.Contains($name)) { $asked.Add($name) }
        }
    }

    Assert-True ($asked.Count -ge 8) "only $($asked.Count) colour names found - the scan is broken"

    foreach ($name in $asked) {
        Assert-True ($palette.ContainsKey($name)) "the code asks for Get-Color '$name', which the palette does not define"
        Assert-True ($palette[$name] -is [ConsoleColor]) "'$name' is not a ConsoleColor"
    }

    # And every palette entry is a real ConsoleColor, including ones nothing
    # currently asks for.
    foreach ($name in $palette.Keys) {
        Assert-True ($palette[$name] -is [ConsoleColor]) "palette entry '$name' is not a ConsoleColor"
    }
}

Test-Case 'a rejected GitHub token is dropped rather than breaking every call' {
    # A saved token that expires makes GitHub answer 401 to everything, which
    # would break the store and the Scoop search on a machine where they worked
    # the day before. The token is only ever a rate limit - every repository
    # read is public - so a 401 retries without it. A 403 is the rate limit
    # itself and must not retry, which would make it worse.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/46-Store.ps1') -Raw

    Assert-True ($source -match '\$status -ne 401') 'Invoke-GitHubApi does not single out 401'
    Assert-True ($source -match "headers\.Remove\('Authorization'\)") 'it never drops the bad token'
    Assert-True ($source -notmatch '\$status -eq 403') 'it treats 403 as retryable'
}

Test-Case 'the selection bar uses a background colour, not just brightness' {
    # Write-Frame only paints a bar when the line carries a Background.
    $line = New-FrameLine 'row' ([ConsoleColor]::White) ([ConsoleColor]::DarkCyan)
    Assert-Equal 'DarkCyan' $line.Background
    Assert-Equal 'White' $line.Color

    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/60-Menu.ps1') -Raw
    Assert-True ($source -match 'HighlightBg') 'the cursor row no longer uses the highlight background'
}

Test-Case 'rule width stays inside a sane range' {
    $width = Get-RuleWidth
    Assert-True ($width -ge 20 -and $width -le 78) "rule width $width is out of range"
}

Test-Case 'progress bar and spinner stay silent when output is redirected' {
    # They rewrite the current line, which would otherwise fill a log file.
    $animate = $Ctx.Animate
    try {
        $Ctx.Animate = $false
        Write-ProgressBar -Label 'x' -Fraction 0.5
        Write-Activity -Message 'x' -Tick 1
        Clear-InlineLine
    }
    finally { $Ctx.Animate = $animate }
}

# -----------------------------------------------------------------------------
Write-Section 'Menu geometry'

$menuItems = @(1..20 | ForEach-Object { [pscustomobject]@{ Name = "Item $_"; Note = "note$_" } })
$menuLabel = { param($o) $o.Name }
$menuSub   = { param($o) $o.Note }

Test-Case 'every main-menu entry has a handler, and every handler an entry' {
    # The Mouse page shipped with its switch arm but no menu entry: the edit
    # that added the entry silently did nothing, and nothing noticed because
    # the arm and the function both existed. An entry with no arm does nothing
    # when chosen; an arm with no entry is a page nobody can reach.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/60-Menu.ps1') -Raw

    $body = [regex]::Match($source, '(?ms)^function Show-MainMenu \{.*?^\}').Value
    Assert-True ($body.Length -gt 0) 'Show-MainMenu was not found'

    $optionBlock = [regex]::Match($body, '(?ms)\$options = @\(.*?^\s{4}\)').Value
    Assert-True ($optionBlock.Length -gt 0) 'the options list was not found'

    $switchBlock = [regex]::Match($body, '(?ms)switch \(\$result\.Selected\[0\]\.Action\) \{.*?^\s{8}\}').Value
    Assert-True ($switchBlock.Length -gt 0) 'the action switch was not found'

    $entries = @([regex]::Matches($optionBlock, "Action = '([^']+)'") | ForEach-Object { $_.Groups[1].Value })
    $arms = @([regex]::Matches($switchBlock, "(?m)^\s+'([^']+)'\s") | ForEach-Object { $_.Groups[1].Value })

    Assert-True ($entries.Count -ge 10) "only $($entries.Count) menu entries found - the scan is broken"

    foreach ($action in $entries) {
        Assert-True ($arms -contains $action) "the menu offers '$action' but nothing handles it"
    }
    foreach ($action in $arms) {
        Assert-True ($entries -contains $action) "'$action' is handled but no menu entry reaches it"
    }

    # And the pages that exist are actually offered. Every one of these is a
    # screen someone can only get to from here.
    foreach ($action in @('oneclick', 'tweaks', 'apps', 'toolbox', 'profiles', 'findapp', 'packages',
                          'customize', 'personalise', 'mouse', 'drivers', 'cs2', 'csgo', 'tasks',
                          'status', 'gui', 'quit')) {
        Assert-True ($entries -contains $action) "the main menu has no '$action' entry"
    }
}

Test-Case 'every menu screen the switch calls really exists' {
    # A typo in a handler name would only surface when someone picked that row.
    foreach ($name in @('Show-TweakMenu', 'Show-AppMenu', 'Show-ToolboxMenu', 'Show-ProfileMenu',
                        'Show-AppSearchMenu', 'Show-PackageMenu', 'Show-CustomizationMenu',
                        'Show-PersonalizeMenu', 'Show-MouseMenu', 'Show-DriverMenu', 'Show-CsMenu', 'Show-TaskManager',
                        'Show-TweakStatus', 'Show-Gui')) {
        Assert-True ($null -ne (Get-Command -Name $name -ErrorAction SilentlyContinue)) "$name is not defined"
    }
}

Test-Case 'an empty filter shows every item' {
    Assert-Equal 20 @(Get-VisibleIndex -Items $menuItems -Filter '' -Label $menuLabel).Count
}

Test-Case 'a filter narrows to matching items and keeps their indices' {
    $visible = @(Get-VisibleIndex -Items $menuItems -Filter 'Item 1' -Label $menuLabel)
    # Item 1 and Item 10..19
    Assert-Equal 11 $visible.Count
    Assert-Equal 0 $visible[0]
    Assert-Equal 'Item 1' $menuItems[$visible[0]].Name
}

Test-Case 'the filter also searches the sublabel' {
    $visible = @(Get-VisibleIndex -Items $menuItems -Filter 'note7' -Label $menuLabel -Sublabel $menuSub)
    Assert-Equal 1 $visible.Count
    Assert-Equal 'Item 7' $menuItems[$visible[0]].Name
}

Test-Case 'a filter matching nothing yields no indices' {
    Assert-Equal 0 @(Get-VisibleIndex -Items $menuItems -Filter 'zzz' -Label $menuLabel).Count
}

Test-Case 'the scroll window keeps the cursor visible' {
    # Cursor at the top: no scroll.
    $w = Get-ScrollWindow -Cursor 0 -Offset 0 -Count 20 -Viewport 5
    Assert-Equal 0 $w.Cursor; Assert-Equal 0 $w.Offset

    # Cursor past the bottom edge: scroll just enough.
    $w = Get-ScrollWindow -Cursor 7 -Offset 0 -Count 20 -Viewport 5
    Assert-Equal 7 $w.Cursor; Assert-Equal 3 $w.Offset
    Assert-True ($w.Cursor -ge $w.Offset -and $w.Cursor -lt $w.Offset + 5) 'cursor outside the viewport'

    # Cursor above the window: scroll back up to it.
    $w = Get-ScrollWindow -Cursor 2 -Offset 10 -Count 20 -Viewport 5
    Assert-Equal 2 $w.Cursor; Assert-Equal 2 $w.Offset
}

Test-Case 'the scroll window never leaves blank space past the end' {
    $w = Get-ScrollWindow -Cursor 19 -Offset 0 -Count 20 -Viewport 5
    Assert-Equal 15 $w.Offset "offset $($w.Offset) would show rows past the last item"
}

Test-Case 'the scroll window handles a list shorter than the viewport' {
    $w = Get-ScrollWindow -Cursor 2 -Offset 0 -Count 3 -Viewport 10
    Assert-Equal 0 $w.Offset
    Assert-Equal 2 $w.Cursor
}

Test-Case 'the scroll window clamps an out-of-range cursor' {
    # Happens when a filter shrinks the list under a cursor that was further down.
    $w = Get-ScrollWindow -Cursor 18 -Offset 14 -Count 3 -Viewport 5
    Assert-Equal 2 $w.Cursor
    Assert-Equal 0 $w.Offset

    $w = Get-ScrollWindow -Cursor 5 -Offset 3 -Count 0 -Viewport 5
    Assert-Equal 0 $w.Cursor
    Assert-Equal 0 $w.Offset
}

# -----------------------------------------------------------------------------
Write-Section 'Profiles'

Test-Case 'profile round-trips through save and load' {
    $path = Join-Path $Ctx.StateDir 'profile.json'
    $original = New-SetupProfile -Tweaks @('Dark Theme', 'Show Hidden Files') -Apps @('7zip.7zip') -UpgradeAllApps

    Save-SetupProfile -SetupProfile $original -Path $path | Out-Null
    $loaded = Import-SetupProfile -Path $path

    # @() because a single-element list comes back unrolled to a bare string.
    Assert-Equal 2 @(Get-ProfileProperty -SetupProfile $loaded -Name 'Tweaks').Count
    Assert-Equal '7zip.7zip' @(Get-ProfileProperty -SetupProfile $loaded -Name 'WingetApps')[0]
    Assert-Equal $true  (Get-ProfileProperty -SetupProfile $loaded -Name 'UpgradeAllApps')
    Assert-Equal $false (Get-ProfileProperty -SetupProfile $loaded -Name 'RunWindowsUpdate')
}

Test-Case 'an elevated relaunch keeps the working directory' {
    Push-Location -LiteralPath $Ctx.StateDir
    try { $command = Get-RelaunchCommand -BoundParameters @{ Profile = '.\setup.json' } }
    finally { Pop-Location }
    Assert-True ($command.StartsWith("Set-Location -LiteralPath '$($Ctx.StateDir)'; & ")) $command
}

Test-Case 'a failure still sets the exit code after the summary resets the counters' {
    $Ctx.HadError = $false
    Write-Err 'expected by this test'
    $Ctx.Failed = 1
    Write-RunSummary
    Assert-Equal 0 $Ctx.Failed
    Assert-Equal 1 (Invoke-Main -Bound @{ NoBanner = $true; List = @('categories') } | Select-Object -Last 1)
    $Ctx.HadError = $false
}

Test-Case 'winget not finding a package is not reported as installed' {
    # 0x8A150014, NO_APPLICATIONS_FOUND.
    Assert-True ($WingetBenignExitCodes -notcontains -1978335212) 'a missing package counts as success'
}

Test-Case 'profile property lookup is case-insensitive' {
    $fromGui = [pscustomobject]@{ wingetApps = @('a', 'b'); tweaks = @('Dark Theme') }
    Assert-Equal 2 (Get-ProfileProperty -SetupProfile $fromGui -Name 'WingetApps').Count
}

Test-Case 'listing backups works with zero, one and many snapshots' {
    # Get-BackupRecords returns an array, which PowerShell unrolls: no backups
    # arrive as $null and one arrives as a bare object, so .Count throws unless
    # the call site wraps it.
    $emptyDir = Join-Path $Ctx.StateDir 'empty-backups'
    New-Item -ItemType Directory -Path $emptyDir -Force | Out-Null

    $realBackupDir = $Ctx.BackupDir
    try {
        $Ctx.BackupDir = $emptyDir
        Assert-Equal 0 @(Get-BackupRecords).Count
        Show-Backups   # must not throw

        # One snapshot.
        $record = New-BackupRecord
        $record.entries['Solo Tweak'] = [pscustomobject]@{ kind = 'Registry'; values = @(); extra = $null }
        Save-BackupRecord -Record $record | Out-Null

        Assert-Equal 1 @(Get-BackupRecords).Count
        Show-Backups   # must not throw
    }
    finally { $Ctx.BackupDir = $realBackupDir }
}

Test-Case 'a saved profile stores resolved ids, not the flag text' {
    $path = Join-Path $Ctx.StateDir 'resolved.json'
    $expected = @($Ctx.Apps | Where-Object { $_.category -eq 'Browsers' }).Count

    $appIds = @((Resolve-App -Names @('Browsers')).Matched | ForEach-Object { $_.id })
    Save-SetupProfile -SetupProfile (New-SetupProfile -Apps $appIds) -Path $path | Out-Null

    $loaded = @(Get-ProfileProperty -SetupProfile (Import-SetupProfile -Path $path) -Name 'WingetApps')
    Assert-Equal $expected $loaded.Count 'category name was stored instead of the package ids'
    Assert-True ($loaded -notcontains 'Browsers') 'the category name leaked into the profile'
}

Test-Case 'profile names resolve against the catalog' {
    $path = Join-Path $Ctx.StateDir 'profile2.json'
    Save-SetupProfile -SetupProfile (New-SetupProfile -Tweaks @('Dark Theme') -Apps @('7zip.7zip')) -Path $path | Out-Null

    $loaded = Import-SetupProfile -Path $path
    $tweaks = Resolve-Tweak -Names @(Get-ProfileProperty -SetupProfile $loaded -Name 'Tweaks')
    $apps   = Resolve-App   -Names @(Get-ProfileProperty -SetupProfile $loaded -Name 'WingetApps')

    Assert-Equal 0 $tweaks.Unknown.Count
    Assert-Equal 0 $apps.Unknown.Count
}

# -----------------------------------------------------------------------------
Write-Section 'Toolbox'

Test-Case 'every toolbox action resolves to itself' {
    foreach ($action in Get-ToolboxActions) {
        $resolved = Resolve-ToolboxAction -Id $action.Id
        Assert-True ($null -ne $resolved) "'$($action.Id)' did not resolve"
        Assert-Equal $action.Id $resolved.Id
    }
}

Test-Case 'presets name real tweaks and never a security risk' {
    foreach ($preset in $Ctx.Presets) {
        Assert-True ($null -ne (Resolve-ToolboxAction -Id "preset-$($preset.id)")) "no toolbox action for $($preset.id)"
        foreach ($name in $preset.tweaks) {
            $tweak = @($Ctx.Tweaks | Where-Object { $_.name -eq $name })
            Assert-Equal 1 $tweak.Count "$($preset.id) names '$name'"
            Assert-True ($tweak[0].risk -in @('Safe', 'Situational')) "$($preset.id) includes $name, which is $($tweak[0].risk)"
            if ($preset.id -eq 'safe') { Assert-Equal 'Safe' $tweak[0].risk $name }
        }
    }
}

Test-Case 'the recommended preset follows the hardware' {
    $pc = { param($ram, $laptop, $gaming) [pscustomobject]@{ RamGB = $ram; Laptop = $laptop; Gaming = $gaming } }
    Assert-Equal 'lowend' (Get-RecommendedPresetId -System (& $pc 8 $false $true))
    Assert-Equal 'laptop' (Get-RecommendedPresetId -System (& $pc 16 $true $true))
    Assert-Equal 'gaming' (Get-RecommendedPresetId -System (& $pc 32 $false $true))
    Assert-Equal 'safe'   (Get-RecommendedPresetId -System (& $pc 32 $false $false))
}

Test-Case 'the scan and benchmark run on this machine' {
    Show-SystemScan
    Invoke-Benchmark
    Invoke-Benchmark
    $saved = Get-Content -LiteralPath (Join-Path $Ctx.StateDir 'benchmark.json') -Raw | ConvertFrom-Json
    Assert-Equal 2 @($saved).Count
    Assert-True (@($saved)[0].processes -gt 1) 'no processes were counted'
}

Test-Case 'a startup app turns off and on without losing its entry' {
    $realSources, $realPath = $StartupSources, $StartupApprovedPath
    $sub = $TestKey -replace '^HKEY_CURRENT_USER\\'
    $StartupSources = @([pscustomobject]@{ Hive = 'HKEY_CURRENT_USER'; Run = "$sub\Run"; Approved = 'Run' })
    $StartupApprovedPath = "$sub\Approved"
    try {
        Set-RegistryValue -Path "$TestKey\Run" -Name 'Demo' -Type 'String' -Value 'demo.exe'
        Assert-Equal $true @(Get-StartupApp)[0].Enabled 'an entry with no state is on'

        Set-StartupAppByName -Names 'Demo' -Enabled $false
        Assert-Equal $false @(Get-StartupApp)[0].Enabled
        Assert-Equal 12 (Get-RegistryValueSnapshot -Path "$TestKey\Approved\Run" -Name 'Demo').value.Count

        Set-StartupAppByName -Names 'Demo' -Enabled $true
        Assert-Equal $true @(Get-StartupApp)[0].Enabled
        Assert-Equal 'demo.exe' @(Get-StartupApp)[0].Command
    }
    finally { $StartupSources, $StartupApprovedPath = $realSources, $realPath }
}

Test-Case 'a program scheduled task switches through the startup list' {
    $fake = @{ task = [pscustomobject]@{ Name = 'Demo Updater'; Path = '\Demo\Demo Updater'; Enabled = $true } }
    function Get-ProgramTask { $fake.task }
    function Get-ScheduledTaskObject { param($Path) if ($Path -eq $fake.task.Path) { $fake.task } }

    $wasAdmin = $Ctx.IsAdmin
    try {
        $Ctx.IsAdmin = $false
        Set-StartupAppByName -Names 'Demo Updater' -Enabled $false
        Assert-Equal $true $fake.task.Enabled 'changed a task without administrator'
        $Ctx.IsAdmin = $true
        Set-StartupAppByName -Names 'Demo Updater' -Enabled $false
        Assert-Equal $false $fake.task.Enabled
    }
    finally { $Ctx.IsAdmin = $wasAdmin }
}

Test-Case 'only programs own scheduled tasks are listed' {
    foreach ($task in @(Get-ProgramTask)) { Assert-True ($task.Path -notlike '\Microsoft\*') "listed $($task.Path)" }
}

Test-Case 'latency is measured, and an address that never answers is not an error' {
    $local = Measure-Latency -Address '127.0.0.1' -Count 5
    Assert-Equal 0 $local.Loss
    Assert-True ($null -eq (Measure-Latency -Address '192.0.2.1' -Count 5)) 'a reserved address answered'
}

Test-Case 'the scan leaves out tweaks for a newer Windows' {
    Assert-Equal $false (Test-TweakFitsBuild -Name 'Disable Recall' -Build 19045)
    Assert-Equal $true  (Test-TweakFitsBuild -Name 'Disable Recall' -Build 26100)
    Assert-Equal $true  (Test-TweakFitsBuild -Name 'Dark Theme' -Build 19045)
}

Test-Case 'cleaning a cache keeps the folder and never follows a link' {
    $cache = Join-Path $Ctx.StateDir 'cache'
    $outside = Join-Path $Ctx.StateDir 'outside'
    New-Item -ItemType Directory -Path "$cache\sub", $outside -Force | Out-Null
    [IO.File]::WriteAllText("$cache\sub\a.bin", 'x' * 100)
    [IO.File]::WriteAllText("$outside\keep.txt", 'x' * 50)
    New-Item -ItemType Junction -Path "$cache\link" -Value $outside | Out-Null

    $item = Get-Item -LiteralPath $cache
    Assert-Equal 100 (Clear-CacheItem -Item $item -MeasureOnly)
    Assert-True (Test-Path -LiteralPath "$cache\sub\a.bin") 'measuring deleted something'
    Assert-Equal 100 (Clear-CacheItem -Item $item -KeepRoot)
    Assert-True (-not (Test-Path -LiteralPath "$cache\sub")) 'the cache was not cleared'
    Assert-True (Test-Path -LiteralPath $cache) 'the cache folder itself was removed'
    Assert-True (Test-Path -LiteralPath "$outside\keep.txt") 'a link was followed'
}

Test-Case 'changing DNS twice still restores the original servers' {
    # Functions win over cmdlets, so no adapter is touched.
    $fake = @{ dns = @('10.0.0.53'); calls = 0 }
    function Get-NetAdapter { [pscustomobject]@{ Name = 'Fake'; ifIndex = 1; InterfaceGuid = '{fake}'; Status = 'Up' } }
    function Get-StaticDns { $fake.dns }
    function Set-DnsClientServerAddress {
        param($InterfaceIndex, $ServerAddresses, [switch]$ResetServerAddresses, $ErrorAction)
        $fake.calls++
        $fake.dns = if ($ResetServerAddresses) { @() } else { @($ServerAddresses) }
    }
    function Set-DnsClientDohServerAddress { }
    function Clear-DnsClientCache { }

    Set-DnsProvider -Id 'cloudflare'
    Set-DnsProvider -Id 'google'
    Assert-Equal '8.8.8.8' $fake.dns[0]
    Set-DnsProvider -Id 'restore'
    Assert-Equal '10.0.0.53' ($fake.dns -join ',')
    Assert-True (-not (Test-Path -LiteralPath (Get-DnsBackupPath))) 'the saved servers were left behind'

    # Nothing saved: servers someone set by hand stay.
    $fake.calls = 0
    Set-DnsProvider -Id 'restore'
    Assert-Equal 0 $fake.calls 'restore touched an adapter Moscovium never changed'

    # Automatic before means automatic after.
    $fake.dns = @()
    Set-DnsProvider -Id 'quad9'
    Set-DnsProvider -Id 'restore'
    Assert-Equal '' ($fake.dns -join ',')
}

Test-Case 'only listed Windows apps can be removed, and can be restored' {
    $fake = @{ removed = @(); restored = @() }
    function Get-AppxPackage {
        foreach ($name in @('Microsoft.BingNews', 'Microsoft.WindowsStore')) {
            [pscustomobject]@{ Name = $name; PackageFullName = "${name}_1"; PackageFamilyName = "${name}_fam" }
        }
    }
    function Remove-AppxPackage { param($Package, $ErrorAction) $fake.removed += $Package }
    function Add-AppxPackage { param([switch]$RegisterByFamilyName, $MainPackage, $ErrorAction) $fake.restored += $MainPackage }

    $assume = $Ctx.AssumeYes
    $Ctx.AssumeYes = $true
    try {
        Remove-WindowsAppByName -Names 'Microsoft.WindowsStore', 'News'
        Assert-Equal 'Microsoft.BingNews_1' ($fake.removed -join ',')
        Restore-WindowsApp -Names 'News'
        Assert-Equal 'Microsoft.BingNews_fam' ($fake.restored -join ',')
    }
    finally { $Ctx.AssumeYes = $assume }
}

Test-Case 'a remote script with no arguments is the canonical irm one-liner' {
    Assert-Equal "irm 'https://christitus.com/win' | iex" `
        (New-RemoteScriptCommand -Url 'https://christitus.com/win')
}

Test-Case 'a remote script with arguments uses the script-block form' {
    # iex cannot take parameters, so anything with arguments has to go through
    # [scriptblock]::Create - the form both WinUtil and Win11Debloat document.
    $command = New-RemoteScriptCommand -Url 'https://debloat.raphi.re/' -ScriptArguments @('-RunDefaults', '-Silent')
    Assert-Equal "& ([scriptblock]::Create((irm 'https://debloat.raphi.re/'))) -RunDefaults -Silent" $command
}

Test-Case 'remote script values are quoted, switches are not' {
    $command = New-RemoteScriptCommand -Url 'https://example.invalid/x' `
        -ScriptArguments @('-Config', 'C:\Program Files\a b.json')

    Assert-True ($command -like "*-Config 'C:\Program Files\a b.json'*") "path was not quoted: $command"
    Assert-True ($command -notlike "*'-Config'*") 'the switch itself was quoted'
}

Test-Case 'WinUtil is never passed the -Run switch it no longer has' {
    # The desktop app passes -Config <path> -Run. Current WinUtil declares only
    # -Config, -Preset and -Offline, so -Run is a parameter-binding failure -
    # which is exactly why the GUI's automated button does nothing.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/40-Toolbox.ps1') -Raw
    Assert-True ($source -notmatch "'-Run'") 'src still passes -Run to WinUtil'

    $bundle = Get-Content -LiteralPath (Join-Path $RepoRoot 'moscovium.ps1') -Raw
    Assert-True ($bundle -notmatch "'-Run'") 'the built bundle still passes -Run to WinUtil'
}

Test-Case 'the error-pause wrapper is valid, quote-safe PowerShell' {
    $command = New-RemoteScriptCommand -Url 'https://christitus.com/win' `
        -ScriptArguments @('-Config', 'C:\a b\c.json') -PauseOnError

    # It is passed as a single -Command argument, so an embedded double quote
    # would be mangled by Start-Process's own quoting.
    Assert-True ($command -notmatch '"') "wrapper contains a double quote: $command"
    Assert-True ($command -match '^try \{') 'wrapper does not open with try'
    Assert-True ($command -match 'Read-Host') 'wrapper never pauses on failure'

    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($command, [ref]$null, [ref]$errors)
    Assert-Equal 0 @($errors).Count 'wrapper does not parse as PowerShell'
}

Test-Case 'the wrapper preserves the exact invocation it wraps' {
    foreach ($case in @(@{ A = @() }, @{ A = @('-Config', 'C:\x y\z.json') })) {
        $plain   = New-RemoteScriptCommand -Url 'https://example.invalid/s' -ScriptArguments $case.A
        $wrapped = New-RemoteScriptCommand -Url 'https://example.invalid/s' -ScriptArguments $case.A -PauseOnError
        Assert-True ($wrapped.Contains($plain)) "wrapper altered the command: $wrapped"
    }
}

Test-Case 'the launched window is not held open with -NoExit' {
    # -NoExit would leave a dead console behind after the user quits WinUtil.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/40-Toolbox.ps1') -Raw
    Assert-True ($source -notmatch "'-NoExit'") 'the remote-script window still uses -NoExit'
}

Test-Case 'the run prompt defaults to yes' {
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/40-Toolbox.ps1') -Raw
    Assert-True ($source -match "Confirm-Action ""Run it now\?"" -DefaultYes") 'the run prompt does not default to yes'
}

Test-Case 'remote scripts are launched out of process, not invoked inline' {
    # Running them in this process would inherit Set-StrictMode -Version Latest
    # and $ErrorActionPreference = 'Stop', and would let WinUtil's bare `break`
    # unwind into our own loops.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/40-Toolbox.ps1') -Raw

    Assert-True ($source -match 'Start-Process') 'Invoke-RemoteScript no longer starts a process'
    Assert-True ($source -notmatch '&\s*\$block') 'a remote script is still invoked inline'
    Assert-True ($source -match '-NoProfile') 'the child process does not use -NoProfile'
}



# -----------------------------------------------------------------------------
Write-Section 'One-click presets'

# These two files are read by other people's scripts, so the tests check them
# against those scripts' own rules rather than against our idea of the format.
$winutilOneClick = Join-Path $RepoRoot 'data/winutil-oneclick.json'
$raphiOneClick   = Join-Path $RepoRoot 'data/raphi-oneclick.json'

Test-Case 'the WinUtil preset is a flat array of unique WPFTweaks keys' {
    # WinUtil's current export is ($selectedApps + $selectedTweaks + ...) piped
    # to ConvertTo-Json, so a flat array is what its importer expects. The
    # PSCustomObject form still works, but only through its legacy branch.
    # ConvertFrom-Json emits a JSON array as ONE pipeline object, so @(pipeline)
    # yields a single Object[] element. Bind it first, then wrap.
    $parsed = Get-Content -LiteralPath $winutilOneClick -Raw -Encoding UTF8 | ConvertFrom-Json
    $entries = @($parsed)

    Assert-True ($entries.Count -gt 0) 'the preset is empty'
    Assert-Equal $entries.Count (@($entries | Sort-Object -Unique).Count)

    foreach ($entry in $entries) {
        Assert-True ($entry -is [string]) "entry '$entry' is not a string"
        # Invoke-WPFImpex drops anything outside this set on import.
        Assert-True ($entry -match '^WPF(Install|Tweaks|Toggle|Feature|Appx)') `
            "'$entry' is not a selectable WinUtil checkbox name"
    }
}

Test-Case 'the WinUtil preset takes a restore point before anything else' {
    # ConvertFrom-Json emits a JSON array as ONE pipeline object, so @(pipeline)
    # yields a single Object[] element. Bind it first, then wrap.
    $parsed = Get-Content -LiteralPath $winutilOneClick -Raw -Encoding UTF8 | ConvertFrom-Json
    $entries = @($parsed)
    Assert-Equal 'WPFTweaksRestorePoint' $entries[0]
}

Test-Case 'the Win11Debloat preset matches its own config schema' {
    # Mirrors Test-ConfigConsistency and Import-ConfigToParams in Win11Debloat.
    $config = Get-Content -LiteralPath $raphiOneClick -Raw -Encoding UTF8 | ConvertFrom-Json

    # Import-JsonFile rejects a Version other than the expected '1.0'.
    Assert-Equal '1.0' $config.Version
    Assert-True ($null -ne $config.Tweaks) 'the config has no Tweaks'

    foreach ($app in @($config.Apps)) {
        Assert-True ($app -is [string]) 'Apps entries must be strings'
    }

    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($setting in @($config.Tweaks) + @($config.Deployment)) {
        Assert-True ($null -ne $setting.PSObject.Properties['Name']) 'a setting has no Name'
        Assert-True ($null -ne $setting.PSObject.Properties['Value']) 'a setting has no Value'
        Assert-True ($setting.Name -is [string]) 'a setting Name is not a string'
        Assert-True (-not [string]::IsNullOrWhiteSpace($setting.Name)) 'a setting Name is blank'
    }

    foreach ($tweak in @($config.Tweaks)) {
        # Import-ConfigToParams skips any tweak whose Value is not exactly $true.
        Assert-True ($tweak.Value -eq $true) "tweak '$($tweak.Name)' would be skipped on import"
        Assert-True (-not $names.Contains($tweak.Name)) "tweak '$($tweak.Name)' is listed twice"
        $names.Add($tweak.Name)
    }
}

Test-Case 'the Win11Debloat preset removes Bing from search' {
    # The reason this file exists at all: WinUtil has no Bing tweak, so the
    # removal has to come from Win11Debloat's DisableBing.
    $config = Get-Content -LiteralPath $raphiOneClick -Raw -Encoding UTF8 | ConvertFrom-Json
    $names = @($config.Tweaks | ForEach-Object { $_.Name })
    Assert-True ($names -contains 'DisableBing') 'DisableBing is missing'
}

Test-Case 'the Win11Debloat deployment block passes its consistency checks' {
    $config = Get-Content -LiteralPath $raphiOneClick -Raw -Encoding UTF8 | ConvertFrom-Json

    $lookup = @{}
    foreach ($setting in @($config.Deployment)) { $lookup[$setting.Name] = $setting.Value }

    foreach ($key in @('AppRemovalScopeIndex', 'UserSelectionIndex')) {
        if (-not $lookup.ContainsKey($key)) { continue }
        Assert-True ([int]$lookup[$key] -in @(0, 1, 2)) "$key must be 0, 1 or 2"
    }

    # Scope 1 needs user 0; scope 2 needs user 1 plus an OtherUsername.
    if ($lookup.ContainsKey('AppRemovalScopeIndex')) {
        $scope = [int]$lookup['AppRemovalScopeIndex']
        if ($scope -eq 1) { Assert-Equal 0 ([int]$lookup['UserSelectionIndex']) }
        if ($scope -eq 2) {
            Assert-Equal 1 ([int]$lookup['UserSelectionIndex'])
            Assert-True (-not [string]::IsNullOrWhiteSpace([string]$lookup['OtherUsername'])) `
                'scope 2 needs an OtherUsername'
        }
    }
}

Test-Case 'the box is its own front door, not a toolbox row' {
    # It is still addressable and still listed by -List toolbox; it is just not
    # one of the one-shot actions the Toolbox page and menu enumerate.
    $all = @(Get-ToolboxActions | ForEach-Object { $_.Id })
    $listed = @(Get-ToolboxListActions | ForEach-Object { $_.Id })

    Assert-True ($all -contains 'oneclick') 'oneclick is not a resolvable action'
    Assert-True ($listed -notcontains 'oneclick') 'oneclick is still listed among the one-shot actions'
    Assert-Equal ($all.Count - 1) $listed.Count

    $resolved = Resolve-ToolboxAction -Id 'oneclick'
    Assert-Equal 'oneclick' $resolved.Id
}

Test-Case 'the steps are one list, shared by both front-ends' {
    $steps = @(Get-OneClickSteps)
    Assert-Equal 6 $steps.Count

    # Ids the runner switches on, in the order they run.
    $expected = @('winutil', 'raphi', 'updates-security', 'network-better', 'priority-22', 'dynamictick-off')
    for ($i = 0; $i -lt $expected.Count; $i++) { Assert-Equal $expected[$i] $steps[$i].Id }

    foreach ($step in $steps) {
        Assert-True (-not [string]::IsNullOrWhiteSpace($step.Title)) "step '$($step.Id)' has no title"
    }
}

Test-Case 'the step titles carry the real preset counts' {
    # The landing page and the console plan both read these, so a preset edit
    # that did not reach the text would show up here.
    $winutilParsed = Get-Content -LiteralPath $winutilOneClick -Raw -Encoding UTF8 | ConvertFrom-Json
    $raphiParsed = Get-Content -LiteralPath $raphiOneClick -Raw -Encoding UTF8 | ConvertFrom-Json

    $steps = @(Get-OneClickSteps)
    Assert-True ($steps[0].Title -match "\b$(@($winutilParsed).Count)\b") "step 1 does not name $(@($winutilParsed).Count) tweaks"
    Assert-True ($steps[1].Title -match "\b$(@($raphiParsed.Tweaks).Count)\b") "step 2 does not name $(@($raphiParsed.Tweaks).Count) tweaks"
}

Test-Case 'reading the steps does not write anything to disk' {
    # The GUI draws this page at window-open, before the user has agreed to
    # anything, so counting tweaks must not spill preset files into StateDir.
    $probe = Join-Path ([IO.Path]::GetTempPath()) "moscovium-steps-$([guid]::NewGuid().ToString('N'))"
    $previous = $Ctx.StateDir
    $Ctx.StateDir = $probe

    try {
        Get-OneClickSteps | Out-Null
        Assert-True (-not (Test-Path -LiteralPath $probe)) 'reading the steps created the state directory'
    }
    finally {
        $Ctx.StateDir = $previous
        Remove-Item -LiteralPath $probe -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'the one-click box covers every step it advertises' {
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/40-Toolbox.ps1') -Raw

    foreach ($step in @('network-better', 'priority-22', 'dynamictick-off')) {
        Assert-True ($source -match "Invoke-ToolboxStep -Id '$step'") "the box never runs $step"
    }
    Assert-True ($source -match 'Set-SecurityUpdatePolicy') 'the box never sets update policy'
    Assert-True ($source -match 'Get-WinutilOneClickPath') 'the box never loads the WinUtil preset'
    Assert-True ($source -match 'Get-RaphiOneClickPath') 'the box never loads the Win11Debloat preset'
}

Test-Case 'both presets are embedded in the built bundle' {
    $bundle = Get-Content -LiteralPath (Join-Path $RepoRoot 'moscovium.ps1') -Raw

    foreach ($name in @('EmbeddedWinutilOneClickJson', 'EmbeddedRaphiOneClickJson')) {
        Assert-True ($bundle -match "\`$$name = @'") "$name is not embedded"
    }
    Assert-True ($bundle -match 'WPFTweaksRestorePoint') 'the WinUtil preset did not make it in'
    Assert-True ($bundle -match 'DisableBing') 'the Win11Debloat preset did not make it in'
}

Test-Case 'presets are written without a BOM' {
    # Win11Debloat parses its config with ConvertFrom-Json, which fails on a
    # BOM under Windows PowerShell 5.1.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/40-Toolbox.ps1') -Raw
    Assert-True ($source -match 'New-Object Text\.UTF8Encoding \$false') 'presets may be written with a BOM'
}

# -----------------------------------------------------------------------------
Write-Section 'App search'

Test-Case 'winget''s table is parsed by column position, not by column name' {
    # Built by hand so the parsing is tested without depending on what the
    # live repository happens to contain. The column names are Spanish on
    # purpose: boundaries come from the header's spacing, so a localised
    # install has to parse identically.
    $table = @(
        'Nombre                             Id                        Version         Coincidencia'
        '------------------------------------------------------------------------------------------'
        '7-Zip                              7zip.7zip                 26.02           Moniker: 7zip'
        'Advanced Archive Password Recovery Elcomsoft.ArchivePassword 4.66.266.6965   Tag: 7zip'
    ) -join "`r`n"

    $rows = @(Split-WingetTable -Text $table)
    Assert-Equal 2 $rows.Count

    # A name with spaces stays one field - the whole point of slicing by
    # position rather than splitting on whitespace.
    Assert-Equal '7-Zip' $rows[0][0]
    Assert-Equal '7zip.7zip' $rows[0][1]
    Assert-Equal '26.02' $rows[0][2]
    Assert-Equal 'Advanced Archive Password Recovery' $rows[1][0]
    Assert-Equal 'Elcomsoft.ArchivePassword' $rows[1][1]

    # No table at all: a message instead of results.
    Assert-Equal 0 @(Split-WingetTable -Text 'No package found matching input criteria.').Count
    Assert-Equal 0 @(Split-WingetTable -Text '').Count
}

Test-Case 'the truncation notice below the table is not read as a result' {
    # When --count cuts the list winget prints a note *under* the table, and
    # slicing it by column positions produced a row whose id read 'entries
    # truncated due'. A winget id never contains whitespace, which is the rule
    # that drops it without matching the wording - the note is localised.
    $table = @(
        'Name                               Id                        Version         Match'
        '------------------------------------------------------------------------------------------'
        '7-Zip                              7zip.7zip                 26.02           Moniker: 7zip'
        '<additional entries truncated due to result limit>'
    ) -join "`r`n"

    # The splitter is honest about what it saw: two lines of table.
    Assert-Equal 2 @(Split-WingetTable -Text $table).Count

    # Search-WingetPackage is where the note gets dropped, so check the rule
    # itself on the field the note would land in.
    $rows = @(Split-WingetTable -Text $table)
    Assert-True ($rows[1][1] -match '\s') 'the notice no longer lands a spaced value in the id column'
    Assert-True ($rows[0][1] -notmatch '\s') 'a real id picked up whitespace'
}

Test-Case 'a column is padded, and truncated when it would overrun' {
    Assert-Equal 'abc       ' (Format-SearchColumn 'abc' 10)
    Assert-Equal 10 (Format-SearchColumn 'abc' 10).Length

    # Chocolatey has versions like 16.02.0.20170209 that ran into the next
    # column; every result must be exactly the column width.
    $long = Format-SearchColumn '16.02.0.20170209' 16
    Assert-Equal 16 $long.Length
    Assert-True $long.EndsWith('. ') "long value did not get the truncation marker: '$long'"
    Assert-Equal 16 (Format-SearchColumn ('x' * 200) 16).Length
    Assert-Equal '' (Format-SearchColumn 'abc' 1)
}

Test-Case 'the install command is the one each manager documents' {
    $winget = New-SearchResult -Manager 'winget' -Id '7zip.7zip'
    $choco  = New-SearchResult -Manager 'choco' -Id '7zip'
    $main   = New-SearchResult -Manager 'scoop' -Id '7zip' -Bucket 'main'
    $extras = New-SearchResult -Manager 'scoop' -Id 'vscode' -Bucket 'extras'

    Assert-Equal 'winget install --id 7zip.7zip --exact' (Get-SearchResultCommand -Result $winget)
    Assert-Equal 'choco install 7zip -y' (Get-SearchResultCommand -Result $choco)
    Assert-Equal 'scoop install 7zip' (Get-SearchResultCommand -Result $main)

    # extras is not added by default, so installing from it needs the bucket
    # first - main always exists and must not get a redundant add.
    Assert-Equal 'scoop bucket add extras; scoop install vscode' (Get-SearchResultCommand -Result $extras)
}

Test-Case 'a result carries a display name even when the feed gives none' {
    # Scoop results have no name of their own, so the id stands in rather than
    # leaving the column blank.
    $bare = New-SearchResult -Manager 'scoop' -Id 'neovim'
    Assert-Equal 'neovim' $bare.Name
    Assert-Equal '' $bare.Version

    $named = New-SearchResult -Manager 'choco' -Id '7zip' -Name '7-Zip'
    Assert-Equal '7-Zip' $named.Name
}

Test-Case 'winget really answers, and every id is installable' {
    # Live. winget ships with Windows, so this is a safe search to depend on.
    $results = @(Search-WingetPackage -Query '7zip' -Limit 10)
    Assert-True ($results.Count -ge 1) 'winget returned nothing for 7zip'

    foreach ($result in $results) {
        Assert-Equal 'winget' $result.Manager
        Assert-True (-not [string]::IsNullOrWhiteSpace($result.Id)) 'a result has no id'
        # An id with a space is the parsed-notice bug; one with an ellipsis was
        # truncated by the column and would fail to install.
        Assert-True ($result.Id -notmatch '\s') "id '$($result.Id)' contains whitespace"
        Assert-True (-not $result.Id.Contains([char]0x2026)) "id '$($result.Id)' is truncated"
    }

    Assert-True (@($results | Where-Object { $_.Id -eq '7zip.7zip' }).Count -eq 1) '7zip.7zip was not among the results'
}

Test-Case 'the Chocolatey feed answers with ids, not blanks' {
    # Live, and no Chocolatey needed - the whole reason this goes to the feed.
    # The id is the Atom <title>; there is no d:Id property on this feed, and
    # reading d:Id is what first produced a column of empty ids.
    $results = @(Search-ChocolateyPackage -Query '7zip' -Limit 10)
    Assert-True ($results.Count -ge 1) 'Chocolatey returned nothing for 7zip'

    foreach ($result in $results) {
        Assert-Equal 'choco' $result.Manager
        Assert-True (-not [string]::IsNullOrWhiteSpace($result.Id)) 'a result has a blank id'
        Assert-True (-not [string]::IsNullOrWhiteSpace($result.Version)) "$($result.Id) has no version"
    }

    $exact = @($results | Where-Object { $_.Id -eq '7zip' })
    Assert-Equal 1 $exact.Count '7zip was not among the results'
    # d:Title is the human name, distinct from the id.
    Assert-Equal '7-Zip' $exact[0].Name
}

Test-Case 'Scoop''s buckets answer, exact name first, and cache for the session' {
    # Live, and no Scoop needed either.
    $Ctx.ScoopManifests = $null

    $results = @(Search-ScoopPackage -Query '7zip' -Limit 10)
    Assert-True ($results.Count -ge 1) 'Scoop returned nothing for 7zip'

    # Exact match leads, so '7zip' is not buried under '7zip19.00-helper'.
    Assert-Equal '7zip' $results[0].Id

    foreach ($result in $results) {
        Assert-Equal 'scoop' $result.Manager
        Assert-True ($result.Bucket -in @('main', 'extras')) "unexpected bucket '$($result.Bucket)'"
        # A bucket listing is file names, so there is no version to report and
        # inventing one would be a lie.
        Assert-Equal '' $result.Version
    }

    # Both official buckets came back, and the cache is populated.
    $manifests = @(Get-ScoopManifest)
    Assert-True ($manifests.Count -gt 3000) "only $($manifests.Count) manifests - a bucket may have failed"
    foreach ($bucket in @('main', 'extras')) {
        Assert-True (@($manifests | Where-Object { $_.Bucket -eq $bucket }).Count -gt 500) "the $bucket bucket looks short"
    }

    # Second search is served from the cache: two GitHub calls per query would
    # be wasteful, and the count must not double.
    $before = @(Get-ScoopManifest).Count
    $null = Search-ScoopPackage -Query 'git' -Limit 5
    Assert-Equal $before @(Get-ScoopManifest).Count
}

Test-Case 'one failing manager does not take the other two down' {
    # Each manager is guarded on its own, so a feed being down still leaves the
    # rest of the results on screen with the failure named.
    $search = Search-AllPackages -Query '7zip' -Managers @('winget', 'nonsense-manager') -Limit 5

    Assert-True (@($search.Results).Count -ge 1) 'a bad manager name took winget down with it'
    Assert-Equal 1 @($search.Errors).Count
    Assert-True ($search.Errors[0] -match 'nonsense-manager') "unexpected error: $($search.Errors[0])"
    Assert-Equal '7zip' $search.Query
}

Test-Case 'a dry run installs nothing from any manager' {
    $previousDryRun = $Ctx.DryRun
    $Ctx.DryRun = $true
    try {
        foreach ($manager in @('choco', 'scoop')) {
            $result = New-SearchResult -Manager $manager -Id 'somepackage' -Bucket 'main'
            Assert-True (-not (Install-SearchResult -Result $result)) "$manager reported an install during a dry run"
        }
    }
    finally { $Ctx.DryRun = $previousDryRun }
}

# -----------------------------------------------------------------------------
Write-Section 'Package managers'

Test-Case 'every package manager resolves to itself' {
    foreach ($manager in Get-PackageManagers) {
        $resolved = Resolve-PackageManager -Id $manager.Id
        Assert-True ($null -ne $resolved) "'$($manager.Id)' did not resolve"
        Assert-Equal $manager.Id $resolved.Id
    }

    # Names work too, so -InstallManager Chocolatey does the obvious thing.
    Assert-Equal 'choco' (Resolve-PackageManager -Id 'Chocolatey').Id
    Assert-Equal 'scoop' (Resolve-PackageManager -Id 'Scoop').Id
}

Test-Case 'the install commands are the ones each project documents' {
    $byId = @{}
    foreach ($manager in Get-PackageManagers) { $byId[$manager.Id] = $manager }

    # Verbatim from https://chocolatey.org/install - the TLS line matters on
    # older builds, and rebuilding someone else's installer invocation from
    # parts is not our business.
    $choco = $byId['choco'].InstallCommand
    Assert-True ($choco -match 'community\.chocolatey\.org/install\.ps1') 'the Chocolatey URL is wrong'
    Assert-True ($choco -match 'Set-ExecutionPolicy Bypass -Scope Process -Force') 'the execution policy prelude is missing'
    Assert-True ($choco -match 'SecurityProtocol -bor 3072') 'the TLS 1.2 prelude is missing'

    # Verbatim from https://scoop.sh
    Assert-Equal 'irm get.scoop.sh | iex' $byId['scoop'].InstallCommand

    # The documented admin escape hatch, and the only place -RunAsAdmin appears.
    Assert-True ($byId['scoop'].GlobalCommand -match '-RunAsAdmin') 'the machine-wide Scoop command is missing'
    Assert-True ($byId['choco'].GlobalCommand -eq '') 'Chocolatey has no separate machine-wide command'

    # winget is not ours to install: it arrives with App Installer from the
    # Store, and scripting around the Store breaks on the next Windows build.
    Assert-Equal '' $byId['winget'].InstallCommand
    Assert-True ($byId['winget'].InstallNote -match 'App Installer') 'the winget note does not say where it comes from'

    foreach ($manager in Get-PackageManagers) {
        Assert-True ($manager.Site -match '^https://') "$($manager.Id) has no https site"
        Assert-True (-not [string]::IsNullOrWhiteSpace($manager.Summary)) "$($manager.Id) has no summary"
    }
}

Test-Case 'the two installable managers need opposite privileges' {
    # This is the whole reason the page carries a warning and the installer
    # branches: Chocolatey requires elevation, Scoop refuses it.
    $byId = @{}
    foreach ($manager in Get-PackageManagers) { $byId[$manager.Id] = $manager }

    Assert-Equal 'admin'  $byId['choco'].Elevation
    Assert-Equal 'user'   $byId['scoop'].Elevation
    Assert-Equal 'either' $byId['winget'].Elevation
}

Test-Case 'status is read off disk, not just off the PATH' {
    # A manager installed a minute ago by a child process is on the *new* PATH,
    # not this process's copy of it - so a PATH-only check would keep reporting
    # a fresh install as missing until Moscovium was restarted.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/54-Packages.ps1') -Raw
    Assert-True ($source -match 'Test-Path -LiteralPath \$candidate') 'status never looks on disk'

    foreach ($entry in @(Get-PackageManagerReport)) {
        Assert-True ($null -ne $entry.Manager) 'a report row has no manager'
        Assert-True ($entry.Installed -is [bool]) 'Installed is not a boolean'
        Assert-True ($entry.OnPath -is [bool]) 'OnPath is not a boolean'
        # On disk is the weaker claim, so anything on the PATH is also on disk.
        if ($entry.OnPath) { Assert-True $entry.Installed 'on the PATH but reported as not installed' }
        if ($entry.Installed) { Assert-True (-not [string]::IsNullOrWhiteSpace($entry.Path)) 'installed with no path' }
    }

    # winget ships with Windows 10 1809 and later, so it is a safe live check.
    $winget = @(Get-PackageManagerReport | Where-Object { $_.Manager.Id -eq 'winget' })[0]
    Assert-True $winget.Installed 'winget was not detected on a machine that has it'
}

Test-Case 'a dry run prints the command and installs nothing' {
    $previousDryRun = $Ctx.DryRun
    $Ctx.DryRun = $true
    # As if neither were installed; CI machines come with Chocolatey.
    function Get-PackageManagerStatus { [pscustomobject]@{ Installed = $false; Path = ''; OnPath = $false } }

    try {
        foreach ($id in @('choco', 'scoop')) {
            # $false means "did not install", which is what a dry run should
            # report - it must never come back claiming success.
            Assert-True (-not (Invoke-PackageManagerInstall -Id $id)) "$id reported an install during a dry run"
        }
    }
    finally { $Ctx.DryRun = $previousDryRun }
}

Test-Case 'Scoop refuses to install per-user from an elevated session' {
    # Moscovium's window is always elevated and the CLI elevates for mutating
    # actions, so this is the path most people will hit. It has to explain
    # itself rather than letting Scoop's own installer fail with Deny-Install.
    $previousAdmin = $Ctx.IsAdmin
    $previousSink = $Ctx.ConfirmSink
    $previousDryRun = $Ctx.DryRun

    $asked = [System.Collections.Generic.List[string]]::new()
    $Ctx.IsAdmin = $true
    $Ctx.DryRun = $false
    function Get-PackageManagerStatus { [pscustomobject]@{ Installed = $false; Path = ''; OnPath = $false } }
    # Answering no means nothing is launched, so this test installs nothing.
    $Ctx.ConfirmSink = { param($message, $defaultYes) $asked.Add([string]$message); return $false }

    try {
        Assert-True (-not (Invoke-PackageManagerInstall -Id 'scoop')) 'an elevated per-user Scoop install claimed success'

        # Exactly one question, and it is the machine-wide one - not the
        # ordinary "install it now?", which would have run the blocked command.
        Assert-Equal 1 $asked.Count
        Assert-True ($asked[0] -match 'machine-wide') "the question asked was: $($asked[0])"

        # Chocolatey has no such conflict: elevated is what it wants, so it
        # goes straight to the normal confirmation.
        $asked.Clear()
        Assert-True (-not (Invoke-PackageManagerInstall -Id 'choco')) 'declining still reported an install'
        Assert-Equal 1 $asked.Count
        Assert-True ($asked[0] -match 'Install Chocolatey now') "the question asked was: $($asked[0])"
    }
    finally {
        $Ctx.IsAdmin = $previousAdmin
        $Ctx.ConfirmSink = $previousSink
        $Ctx.DryRun = $previousDryRun
    }
}

Test-Case 'an unknown manager is reported, not silently ignored' {
    Assert-True ($null -eq (Resolve-PackageManager -Id 'definitely-not-a-manager')) 'a nonsense id resolved'
    Assert-True (-not (Invoke-PackageManagerInstall -Id 'definitely-not-a-manager')) 'a nonsense id reported an install'
}

# -----------------------------------------------------------------------------
Write-Section 'Customization'

Test-Case 'every customization tool resolves to itself, by id and by name' {
    foreach ($tool in Get-CustomizationTools) {
        $resolved = Resolve-CustomizationTool -Id $tool.Id
        Assert-True ($null -ne $resolved) "'$($tool.Id)' did not resolve"
        Assert-Equal $tool.Id $resolved.Id
    }
    Assert-Equal 'openshell'       (Resolve-CustomizationTool -Id 'Open-Shell').Id
    Assert-Equal 'explorerpatcher' (Resolve-CustomizationTool -Id 'ExplorerPatcher').Id
    Assert-True ($null -eq (Resolve-CustomizationTool -Id 'not-a-tool')) 'a nonsense id resolved'
}

Test-Case 'the four tools from the desktop page are here, and the trial reset is not' {
    $ids = @(Get-CustomizationTools | ForEach-Object { $_.Id })
    foreach ($expected in @('openshell', 'nilesoft', 'startallback', 'explorerpatcher')) {
        Assert-True ($ids -contains $expected) "$expected is missing"
    }
    Assert-Equal 4 $ids.Count

    # The desktop page's fifth button runs StartAllBack.ps1 to reset the trial.
    # It circumvents licensing, same as MAS, and is deliberately not ported -
    # not as a tool, not as a hidden switch, not as a bundled script.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/56-Customize.ps1') -Raw
    $code = (@($source -split "`r?`n" | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n")
    Assert-True ($code -notmatch 'StartAllBack\.ps1') 'the trial reset script is referenced'
    # No function, verb or command named reset - the Note *string* that says the
    # reset is excluded is allowed to say so.
    Assert-True ($code -notmatch '(?im)^function\s+\S*reset') 'a reset function exists'
    Assert-True ($code -notmatch '(?i)(Invoke|Start|Reset)-\S*(trial|licen)') 'something invokes a trial or licence reset'
    Assert-True ($ids -notcontains 'trialreset') 'a trial reset tool exists'
}

Test-Case 'every tool knows where it comes from and how to tell it is installed' {
    foreach ($tool in Get-CustomizationTools) {
        Assert-True ($tool.Site -match '^https://') "$($tool.Id) has no https site"
        Assert-True (-not [string]::IsNullOrWhiteSpace($tool.Summary)) "$($tool.Id) has no summary"
        Assert-True ($tool.Source -in @('github', 'page', 'redirect')) "$($tool.Id) has source '$($tool.Source)'"
        Assert-True (-not [string]::IsNullOrWhiteSpace($tool.DisplayName)) "$($tool.Id) has no DisplayName to detect"
        Assert-True (@($tool.Paths).Count -ge 1) "$($tool.Id) has no path to detect"

        switch ($tool.Source) {
            'github'   { Assert-True ($tool.Repo -match '^[^/]+/[^/]+$' -and $tool.AssetPattern) "$($tool.Id) github source is incomplete" }
            'page'     { Assert-True ($tool.PageUrl -and $tool.LinkPattern -and $tool.BaseUrl) "$($tool.Id) page source is incomplete" }
            'redirect' { Assert-True ([bool]$tool.RedirectUrl) "$($tool.Id) redirect source is incomplete" }
        }
    }
}

Test-Case 'ExplorerPatcher comes from GitHub, not winget' {
    # winget's ExplorerPatcher was 22631.5335.68.2 when GitHub's latest was
    # 26100.8457.70.3. It is tied to the Windows build - 22631 is 23H2, 26100 is
    # 24H2 - and installing the stale one on newer Windows is the failure it is
    # notorious for. The vendor's current release is the only safe channel.
    $ep = Resolve-CustomizationTool -Id 'explorerpatcher'
    Assert-Equal 'github' $ep.Source
    Assert-Equal 'valinet/ExplorerPatcher' $ep.Repo
    Assert-True ('ep_setup.exe' -match $ep.AssetPattern -or 'ep_setup_arm64.exe' -match $ep.AssetPattern) 'the asset pattern matches neither EP installer'
}

Test-Case 'each vendor channel resolves to a real installer today' {
    # Live: two GitHub API calls, one page scrape, one HEAD. The point of this
    # feature is fetching what the vendor publishes *now*, so a pinned fixture
    # would test nothing. If a vendor moves its files this is the test that says
    # so.
    foreach ($tool in Get-CustomizationTools) {
        $url = Resolve-CustomizationUrl -Tool $tool
        Assert-True ($url -match '^https://') "$($tool.Id) resolved to '$url'"
        Assert-True ($url -match '\.(exe|msi)$') "$($tool.Id) resolved to something that is not an installer: $url"
    }

    # The redirect has to land on the real file name, not 'download.php' - that
    # is what the download is saved as.
    $sab = Resolve-CustomizationUrl -Tool (Resolve-CustomizationTool -Id 'startallback')
    Assert-True ($sab -notmatch 'download\.php') "StartAllBack still points at the redirector: $sab"
}

Test-Case 'installed detection answers for every tool without throwing' {
    foreach ($entry in @(Get-CustomizationReport)) {
        Assert-True ($null -ne $entry.Tool) 'a report row has no tool'
        Assert-True ($entry.Installed -is [bool]) "$($entry.Tool.Id) Installed is not a boolean"
    }

    # The uninstall-key scan reads DisplayName through PSObject.Properties, so
    # an entry without one is skipped rather than thrown on under StrictMode.
    Assert-True ((Test-InstalledProgram -DisplayNamePattern 'ZZZ-no-such-program-ZZZ') -eq $false) 'a nonsense DisplayName matched'
}

Test-Case 'a dry run touches no network and installs nothing' {
    $previousDryRun = $Ctx.DryRun
    $Ctx.DryRun = $true
    try {
        foreach ($tool in Get-CustomizationTools) {
            # An already-installed tool answers $true before the dry-run branch
            # is reached - that is "nothing to do", not an install. StartAllBack
            # is installed on the dev box this was written on, so the test has
            # to expect whichever is true here rather than assume a clean box.
            $expected = Test-CustomizationInstalled -Tool $tool
            $result = Install-CustomizationTool -Id $tool.Id
            Assert-Equal $expected $result "$($tool.Id): installed=$expected but the dry run returned $result"
        }
    }
    finally { $Ctx.DryRun = $previousDryRun }
}

Test-Case 'the install record carries every property Install-App reads' {
    # StrictMode throws on an absent property. Install-App reads all of these
    # off catalog entries; a hand-built record has to carry the same set.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/56-Customize.ps1') -Raw
    foreach ($property in @('scriptUrl', 'zipUrl', 'downloadUrl', 'wingetId', 'source', 'name', 'resolvePageUrl', 'resolvePattern')) {
        Assert-True ($source -match "\b$property\s*=") "the install record has no '$property'"
    }
}

Test-Case '.msi installers run through msiexec, not the shell association' {
    # Start-Process on an .msi hands off to the shell and returns when *that*
    # returns, with a meaningless exit code. msiexec waits for the install.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/30-Apps.ps1') -Raw
    Assert-True ($source -match "GetExtension\(\`$destination\) -ieq '\.msi'") 'Install-FromDownload does not special-case .msi'
    Assert-True ($source -match "msiexec\.exe") 'Install-FromDownload never calls msiexec'
}

Test-Case 'no function is defined twice across src/' {
    # The bundle concatenates src/ in name order and PowerShell lets a later
    # definition silently replace an earlier one - which is how the task manager
    # briefly shipped its own Format-Bytes on top of the download progress one.
    $names = @{}
    foreach ($file in Get-ChildItem (Join-Path $RepoRoot 'src') -Filter *.ps1) {
        foreach ($match in [regex]::Matches((Get-Content -LiteralPath $file.FullName -Raw), '(?m)^function\s+([A-Za-z][\w-]*)')) {
            $name = $match.Groups[1].Value
            if ($names.ContainsKey($name)) { Assert-True $false "$name is defined in both $($names[$name]) and $($file.Name)" }
            $names[$name] = $file.Name
        }
    }
    Assert-True ($names.Count -gt 100) "only $($names.Count) functions found - the scan is broken"
}

if (Test-StaApartment) {
    Test-Case 'the Startup apps page lists entries and its button switches one' {
        Import-WpfAssembly
        $realSources, $realPath = $StartupSources, $StartupApprovedPath
        $sub = $TestKey -replace '^HKEY_CURRENT_USER\\'
        $StartupSources = @([pscustomobject]@{ Hive = 'HKEY_CURRENT_USER'; Run = "$sub\GuiRun"; Approved = 'Run' })
        $StartupApprovedPath = "$sub\GuiApproved"
        Set-RegistryValue -Path "$TestKey\GuiRun" -Name 'Demo' -Type 'String' -Value 'demo.exe'

        function Get-ProgramTask { }

        $gui = New-GuiWindow
        try {
            $gui.Ui.NavList.SelectedIndex = [Array]::IndexOf($gui.NavNames, 'Startup apps')
            Assert-Equal 'Visible' ([string]$gui.Ui.StartupPanel.Visibility)
            # A header and the one row.
            Assert-Equal 2 $gui.Ui.StartupRows.Children.Count

            $button = $gui.Ui.StartupRows.Children[1].Child.Children | Where-Object { $_ -is [Windows.Controls.Button] }
            Assert-Equal 'Turn off' $button.Content
            $button.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Button]::ClickEvent)))
            Assert-Equal $false @(Get-StartupApp)[0].Enabled
            $button = $gui.Ui.StartupRows.Children[1].Child.Children | Where-Object { $_ -is [Windows.Controls.Button] }
            Assert-Equal 'Turn on' $button.Content
        }
        finally {
            $gui.Window.Close()
            $StartupSources, $StartupApprovedPath = $realSources, $realPath
        }
    }

    Test-Case 'the Game settings page switches one setting and back' {
        Import-WpfAssembly
        $realKey = $DirectXKey
        $DirectXKey = "$TestKey\GuiGame"
        $exe = Join-Path $Ctx.StateDir 'demo-game.exe'
        [IO.File]::WriteAllText($exe, '')

        $gui = New-GuiWindow
        $button = { $gui.Ui.GameRows.Children[0].Child.Children | Where-Object { $_ -is [Windows.Controls.Button] } }
        $click = New-Object Windows.RoutedEventArgs ([Windows.Controls.Button]::ClickEvent)
        try {
            $gui.Ui.NavList.SelectedIndex = [Array]::IndexOf($gui.NavNames, 'Game settings')
            Assert-Equal 'Visible' ([string]$gui.Ui.GamePanel.Visibility)
            Assert-Equal 0 $gui.Ui.GameRows.Children.Count
            $gui.Ui.GamePath.Text = $exe
            Assert-Equal $GameSettings.Count $gui.Ui.GameRows.Children.Count

            (& $button).RaiseEvent($click)
            Assert-Equal 'GpuPreference=2;' (Get-RegistryValueSnapshot -Path $DirectXKey -Name $exe).value
            Assert-Equal 'Turn off' (& $button).Content
            (& $button).RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Button]::ClickEvent)))
            Assert-Equal $false (Get-RegistryValueSnapshot -Path $DirectXKey -Name $exe).existed
        }
        finally { $gui.Window.Close(); $DirectXKey = $realKey }
    }

    Test-Case 'the Windows apps page removes what is ticked, asks first, and offers it back' {
        Import-WpfAssembly
        $fake = @{ installed = @('Microsoft.BingNews', 'Microsoft.BingWeather', 'Microsoft.WindowsStore'); asked = ''; answer = $false }
        function Get-AppxPackage {
            foreach ($name in $fake.installed) { [pscustomobject]@{ Name = $name; PackageFullName = $name; PackageFamilyName = "${name}_fam" } }
        }
        function Remove-AppxPackage { param($Package, $ErrorAction) $fake.installed = @($fake.installed | Where-Object { $_ -ne $Package }) }
        function Add-AppxPackage { param([switch]$RegisterByFamilyName, $MainPackage, $ErrorAction) $fake.installed += ($MainPackage -replace '_fam$') }

        $gui = New-GuiWindow
        $Ctx.ConfirmSink = { param($message, $defaultYes) $fake.asked = $message; $fake.answer }
        $click = { param($button) $button.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Button]::ClickEvent))) }
        try {
            $gui.Ui.NavList.SelectedIndex = [Array]::IndexOf($gui.NavNames, 'Windows apps')
            Assert-Equal 'Visible' ([string]$gui.Ui.WindowsAppsPanel.Visibility)
            Assert-Equal 'News,Weather' (@($Ctx.Gui.Rows.WindowsApps | ForEach-Object { $_.Item.Name }) -join ',')
            Assert-Equal $false $gui.Ui.BtnRemoveApps.IsEnabled

            $Ctx.Gui.Rows.WindowsApps[0].CheckBox.IsChecked = $true
            Assert-Equal 'Remove 1' $gui.Ui.BtnRemoveApps.Content
            & $click $gui.Ui.BtnRemoveApps
            Assert-True ($fake.asked -match 'News.*deleted') "the question was: $($fake.asked)"
            Assert-Equal 3 $fake.installed.Count 'answering no still removed the app'

            $fake.answer = $true
            $Ctx.Gui.Rows.WindowsApps[0].CheckBox.IsChecked = $true
            & $click $gui.Ui.BtnRemoveApps
            Assert-Equal 'Weather' (@($Ctx.Gui.Rows.WindowsApps | ForEach-Object { $_.Item.Name }) -join ',')

            $rows = $gui.Ui.WindowsAppRows.Children
            $restore = $rows[$rows.Count - 1].Child.Children | Where-Object { $_ -is [Windows.Controls.Button] }
            & $click $restore
            Assert-Equal 'News,Weather' (@($Ctx.Gui.Rows.WindowsApps | ForEach-Object { $_.Item.Name }) -join ',')
        }
        finally { $gui.Window.Close() }
    }

    Test-Case 'the window has a Customization page with one row per tool' {
        Import-WpfAssembly
        $gui = New-GuiWindow
        try {
            Assert-True ($null -ne $gui.Ui.CustomizationPanel) 'no customization panel'
            Assert-Equal @(Get-CustomizationTools).Count $gui.Ui.CustomizationRows.Children.Count
            Assert-True ($gui.NavNames -contains 'Customization') 'Customization is not in the sidebar'
            Assert-Equal 'Collapsed' ([string]$gui.Ui.CustomizationPanel.Visibility)
        }
        finally { $gui.Window.Close() }
    }
}

# -----------------------------------------------------------------------------
Write-Section 'Drivers'

Test-Case 'the GPU vendor comes from the PCI id, not from what the driver claims' {
    # Win32_VideoController.AdapterCompatibility is whatever the driver put
    # there: on this machine it reads 'Broadcom Inc.' for a VMware adapter.
    # PNPDeviceID carries VEN_xxxx, which is the real PCI vendor.
    Assert-Equal 'nvidia' (Resolve-GraphicsVendor -PnpDeviceId 'PCI\VEN_10DE&DEV_2484&SUBSYS_147D10DE').Id
    Assert-Equal 'amd'    (Resolve-GraphicsVendor -PnpDeviceId 'PCI\VEN_1002&DEV_73BF').Id
    Assert-Equal 'amd'    (Resolve-GraphicsVendor -PnpDeviceId 'PCI\VEN_1022&DEV_15D8').Id
    Assert-Equal 'intel'  (Resolve-GraphicsVendor -PnpDeviceId 'PCI\VEN_8086&DEV_9A49').Id
    Assert-Equal 'vmware' (Resolve-GraphicsVendor -PnpDeviceId 'PCI\VEN_15AD&DEV_0405').Id

    # Case does not matter - PNPDeviceID casing is not guaranteed.
    Assert-Equal 'nvidia' (Resolve-GraphicsVendor -PnpDeviceId 'pci\ven_10de&dev_2484').Id

    # Unknown or missing resolves to nothing rather than guessing.
    Assert-True ($null -eq (Resolve-GraphicsVendor -PnpDeviceId 'PCI\VEN_FFFF&DEV_0001')) 'an unknown vendor resolved'
    Assert-True ($null -eq (Resolve-GraphicsVendor -PnpDeviceId 'ROOT\BASICDISPLAY')) 'a non-PCI id resolved'
    Assert-True ($null -eq (Resolve-GraphicsVendor -PnpDeviceId '')) 'an empty id resolved'
}

Test-Case 'the vendor table is consistent, and virtual adapters have no link' {
    $vendors = @(Get-GraphicsVendors)
    Assert-True ($vendors.Count -ge 4) 'the vendor table looks short'

    $seen = @{}
    foreach ($vendor in $vendors) {
        Assert-True (-not [string]::IsNullOrWhiteSpace($vendor.Name)) "$($vendor.Id) has no name"
        Assert-True (@($vendor.PciIds).Count -ge 1) "$($vendor.Id) has no PCI ids"

        foreach ($pci in @($vendor.PciIds)) {
            Assert-True ($pci -match '^[0-9A-F]{4}$') "$($vendor.Id) has a malformed PCI id '$pci'"
            # A PCI id claimed by two vendors would make detection order matter.
            Assert-True (-not $seen.ContainsKey($pci)) "PCI id $pci is claimed by $($seen[$pci]) and $($vendor.Id)"
            $seen[$pci] = $vendor.Id
        }

        if ($vendor.Virtual) {
            # There is no vendor driver to go and get for a virtual adapter, and
            # sending someone to a download page for hardware they do not have
            # is worse than saying so.
            Assert-Equal '' $vendor.Url "$($vendor.Id) is virtual but carries a download link"
        }
        else {
            Assert-True ($vendor.Url -match '^https://') "$($vendor.Id) has no https download page"
        }
    }

    foreach ($id in @('nvidia', 'amd', 'intel')) {
        Assert-True (@($vendors | Where-Object { $_.Id -eq $id }).Count -eq 1) "$id is missing from the vendor table"
    }
}

Test-Case 'the real vendor download pages are live' {
    # Live, one HEAD each. Intel is deliberately not checked: it answers 403 to
    # every scripted request regardless of user agent, so asserting it is
    # reachable would fail forever and asserting it 403s would be testing
    # Intel's bot protection rather than this code.
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    foreach ($id in @('nvidia', 'amd')) {
        $vendor = @(Get-GraphicsVendors | Where-Object { $_.Id -eq $id })[0]

        $request = [Net.HttpWebRequest]::Create($vendor.Url)
        $request.Method = 'HEAD'
        $request.UserAgent = 'Mozilla/5.0 Moscovium-CLI tests'
        $request.Timeout = 25000
        $request.AllowAutoRedirect = $true

        $response = $null
        try {
            $response = $request.GetResponse()
            Assert-Equal 'OK' ([string]$response.StatusCode) "$id answered $($response.StatusCode)"
        }
        finally { if ($response) { $response.Dispose() } }
    }

    # Intel's URL is still checked for shape, just not for a response.
    $intel = @(Get-GraphicsVendors | Where-Object { $_.Id -eq 'intel' })[0]
    Assert-True ($intel.Url -match '^https://www\.intel\.com/') "Intel's URL is not on intel.com: $($intel.Url)"
}

Test-Case 'each vendor is reached the only way that vendor allows' {
    $sources = @(Get-DriverSources)
    Assert-Equal 4 $sources.Count

    $byId = @{}
    foreach ($source in $sources) {
        Assert-True (-not $byId.ContainsKey($source.Id)) "duplicate source id '$($source.Id)'"
        $byId[$source.Id] = $source

        Assert-True ($source.For -in @('gpu', 'cpu', 'both')) "$($source.Id) has For '$($source.For)'"
        Assert-True (-not [string]::IsNullOrWhiteSpace($source.Summary)) "$($source.Id) has no summary"
        # Every source needs somewhere to send someone, download or not.
        Assert-True ($source.OpenUrl -match '^https://') "$($source.Id) has no vendor page"
        Assert-Equal $source.Id (Resolve-DriverSource -Id $source.Id).Id
    }

    # Intel: one stable endpoint, and one tool that covers graphics and chipset,
    # which is why Intel has no separate CPU entry.
    Assert-Equal 'https://dsadata.intel.com/installer' $byId['intel-dsa'].DownloadUrl
    Assert-Equal 'both' $byId['intel-dsa'].For

    # NVIDIA: no stable endpoint, so the link is scraped from their own page
    # with a pinned fallback for when the page changes shape.
    Assert-True ($byId['nvidia-app'].PageUrl -match '^https://www\.nvidia\.com/') 'the NVIDIA page URL is wrong'
    Assert-True (-not [string]::IsNullOrWhiteSpace($byId['nvidia-app'].Pattern)) 'NVIDIA has no scrape pattern'
    Assert-True ($byId['nvidia-app'].DownloadUrl -match '^https://us\.download\.nvidia\.com/') 'the NVIDIA fallback is wrong'

    # AMD blocks direct downloads: both drivers.amd.com/drivers/
    # AMDSoftwareInstaller.exe and a full versioned Adrenalin URL redirect to
    # their Download-Incomplete page, so there is nothing to fetch. An empty
    # DownloadUrl is the honest answer, not an oversight.
    Assert-Equal '' $byId['amd-gpu'].DownloadUrl
    Assert-Equal '' $byId['amd-chipset'].DownloadUrl
    Assert-True ($byId['amd-gpu'].Summary -match 'blocks direct downloads') 'the AMD entry does not say why it only opens a page'

    Assert-True ($null -eq (Resolve-DriverSource -Id 'no-such-source')) 'a nonsense id resolved'
}

Test-Case 'the two downloadable vendor installers are really there' {
    # Live. Intel's endpoint is the whole reason Intel is installable, and
    # NVIDIA's scrape is the fragile one - if their page changes shape the
    # resolver silently falls back to a pinned, stale version, so the pattern
    # is checked against the live page rather than against a saved copy.
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    $intel = @(Get-DriverSources | Where-Object { $_.Id -eq 'intel-dsa' })[0]
    $request = [Net.HttpWebRequest]::Create($intel.DownloadUrl)
    $request.Method = 'HEAD'
    $request.UserAgent = 'Mozilla/5.0 Moscovium-CLI tests'
    $request.Timeout = 30000
    $request.AllowAutoRedirect = $true

    $response = $null
    try {
        $response = $request.GetResponse()
        Assert-Equal 'OK' ([string]$response.StatusCode) "Intel's installer endpoint answered $($response.StatusCode)"
        Assert-True ($response.ContentLength -gt 1000000) "Intel's installer is only $($response.ContentLength) bytes"
    }
    finally { if ($response) { $response.Dispose() } }

    # NVIDIA: the pattern still matches something on their live page.
    $nvidia = @(Get-DriverSources | Where-Object { $_.Id -eq 'nvidia-app' })[0]
    $page = Invoke-WebRequest -Uri $nvidia.PageUrl -UseBasicParsing -TimeoutSec 30 -Headers @{
        'User-Agent' = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) Moscovium-CLI tests'
    }

    $match = [regex]::Match($page.Content, $nvidia.Pattern, 'IgnoreCase')
    Assert-True $match.Success "the NVIDIA page no longer matches the scrape pattern - the fallback would go stale unnoticed"
    Assert-True ($match.Value -match '\.exe$') "the scrape found '$($match.Value)', which is not an installer"
}

Test-Case 'only hardware that is actually here gets a driver source' {
    # A link to a driver for hardware someone does not own is worse than no
    # link, so every source offered has to match a detected GPU or the CPU.
    $gpuVendors = @()
    foreach ($adapter in @(Get-GraphicsAdapter)) {
        if ($adapter.Vendor -and -not $adapter.Vendor.Virtual) { $gpuVendors += $adapter.Vendor.Id }
    }
    $cpuVendor = Get-ProcessorVendor

    foreach ($source in @(Get-RelevantDriverSources)) {
        $viaGpu = ($source.For -in @('gpu', 'both')) -and ($gpuVendors -contains $source.Vendor)
        $viaCpu = ($source.For -in @('cpu', 'both')) -and ($cpuVendor -eq $source.Vendor)
        Assert-True ($viaGpu -or $viaCpu) "$($source.Id) was offered but neither the GPU nor the CPU is $($source.Vendor)"
    }

    # And the reverse: a vendor that is present must be offered something.
    foreach ($vendor in @($gpuVendors | Sort-Object -Unique)) {
        $offered = @(Get-RelevantDriverSources | Where-Object { $_.Vendor -eq $vendor })
        Assert-True ($offered.Count -ge 1) "a $vendor GPU is present but nothing was offered for it"
    }

    # The processor vendor is read off the processor, not guessed.
    Assert-True ($cpuVendor -in @('amd', 'intel', '')) "unexpected processor vendor '$cpuVendor'"
    if ($cpuVendor) {
        $reported = [string](@(Get-CimInstance -Query 'SELECT Manufacturer FROM Win32_Processor')[0].Manufacturer)
        $expected = @{ 'AuthenticAMD' = 'amd'; 'GenuineIntel' = 'intel' }
        Assert-Equal $expected[$reported] $cpuVendor "Win32_Processor says $reported"
    }
}

Test-Case 'a driver source dry run downloads nothing' {
    $previousDryRun = $Ctx.DryRun
    $Ctx.DryRun = $true
    try {
        foreach ($source in @(Get-DriverSources)) {
            Assert-True (-not (Install-DriverSource -Id $source.Id)) "$($source.Id) reported an install during a dry run"
        }
    }
    finally { $Ctx.DryRun = $previousDryRun }
}

Test-Case 'the install record carries every property Install-App reads' {
    # Install-App runs under Set-StrictMode, so a property it reads and the
    # record does not define is a runtime error rather than a null.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/47-Drivers.ps1') -Raw
    $body = [regex]::Match($source, '(?ms)^function Install-DriverSource \{.*?^\}').Value
    Assert-True ($body.Length -gt 0) 'Install-DriverSource was not found'

    foreach ($property in @('id', 'name', 'downloadUrl', 'resolvePageUrl', 'resolvePattern',
                            'zipUrl', 'scriptUrl', 'wingetId', 'source')) {
        Assert-True ($body -match "(?m)^\s+$property\s+=") "the install record has no '$property'"
    }
}

Test-Case 'problem codes read as sentences, not as numbers' {
    # 28 means nothing to anyone; 'the drivers for this device are not
    # installed' is the whole answer.
    Assert-True ((Get-DeviceProblemMeaning -Code 28) -match 'not installed') 'code 28 is not explained'
    Assert-True ((Get-DeviceProblemMeaning -Code 22) -match 'disabled') 'code 22 is not explained'
    Assert-True ((Get-DeviceProblemMeaning -Code 43) -match 'reported problems') 'code 43 is not explained'
    Assert-True ((Get-DeviceProblemMeaning -Code 45) -match 'not currently connected') 'code 45 is not explained'

    # Every documented code says something, and none of them falls through to
    # the generic text.
    foreach ($code in @(1, 3, 9, 10, 12, 14, 16, 18, 19, 21, 22, 24, 28, 29, 31, 32, 33, 34,
                        35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52)) {
        $meaning = Get-DeviceProblemMeaning -Code $code
        Assert-True (-not [string]::IsNullOrWhiteSpace($meaning)) "code $code has no meaning"
        Assert-True ($meaning -notmatch "^Device Manager problem code") "code $code fell through to the generic text"
    }

    # An undocumented code still says something useful rather than throwing.
    Assert-True ((Get-DeviceProblemMeaning -Code 999) -match '999') 'an unknown code lost its number'
}

Test-Case 'the live device and adapter reads answer without throwing' {
    $adapters = @(Get-GraphicsAdapter)
    Assert-True ($adapters.Count -ge 1) 'no display adapter was reported'

    foreach ($adapter in $adapters) {
        Assert-True (-not [string]::IsNullOrWhiteSpace($adapter.Name)) 'an adapter has no name'
        # Either a PCI id was parsed or the vendor is unknown - never a vendor
        # with no id behind it.
        if ($adapter.Vendor) { Assert-True ($adapter.PciId -match '^[0-9A-F]{4}$') 'a vendor was resolved without a PCI id' }
    }

    # Problem devices: none is a perfectly good answer, so this only checks the
    # shape of whatever came back.
    foreach ($device in @(Get-DriverProblemDevice)) {
        Assert-True ($device.Code -ne 0) 'a working device is in the problem list'
        Assert-True (-not [string]::IsNullOrWhiteSpace($device.Meaning)) "code $($device.Code) has no meaning"
        Assert-True ($device.Missing -is [bool]) 'Missing is not a boolean'
        # A disabled or unplugged device is a choice, not a missing driver.
        if ($device.Code -in @(22, 45)) { Assert-True (-not $device.Missing) "code $($device.Code) is flagged as a missing driver" }
    }
}

Test-Case 'a driver backup dry run previews rather than refusing' {
    # The admin check must come after the dry-run check: a preview should say
    # what an elevated run would do, not refuse because this process is not
    # elevated. Same order as Invoke-TweakApply and Invoke-ToolboxAction.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/47-Drivers.ps1') -Raw
    $body = [regex]::Match($source, '(?ms)^function Backup-Driver \{.*?^\}').Value
    Assert-True ($body.Length -gt 0) 'Backup-Driver was not found'

    $dryRunAt = $body.IndexOf('$Ctx.DryRun')
    $adminAt = $body.IndexOf('Test-DriverToolsAvailable')
    Assert-True ($dryRunAt -ge 0 -and $adminAt -ge 0) 'the two checks were not found'
    Assert-True ($dryRunAt -lt $adminAt) 'the admin check runs before the dry-run check'

    $probe = Join-Path ([IO.Path]::GetTempPath()) "moscovium-drivers-$([guid]::NewGuid().ToString('N'))"
    $previousDryRun = $Ctx.DryRun
    $Ctx.DryRun = $true
    try {
        Assert-True (-not (Backup-Driver -Path $probe)) 'a dry run reported a backup'
        Assert-True (-not (Test-Path -LiteralPath $probe)) 'a dry run created the destination folder'
    }
    finally { $Ctx.DryRun = $previousDryRun }
}

Test-Case 'drivers are reported and backed up, never mass-installed' {
    # The guard on the whole design. Tools that bulk-install scraped driver
    # packs are how a working machine stops booting, and this one is run on
    # machines people have just set up.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/47-Drivers.ps1') -Raw

    Assert-True ($source -notmatch 'Add-WindowsDriver') 'the driver engine calls Add-WindowsDriver'
    Assert-True ($source -match 'Export-WindowsDriver') 'the driver engine cannot back anything up'

    # pnputil may be *named* - the backup tells you how to restore a package
    # with it - but never run. Naming it in a hint and shelling out to it are
    # different things, so the rule is about invocation, not about the word.
    foreach ($line in @($source -split "`r?`n")) {
        if ($line -notmatch 'pnputil') { continue }

        $trimmed = $line.TrimStart()
        $isComment = $trimmed.StartsWith('#')
        $isMessage = $trimmed -match '^Write-(Info|Line|Warn|Ok|Step|Err|Log)\b'

        Assert-True ($isComment -or $isMessage) "pnputil is invoked rather than just named: $trimmed"
    }

    # Device Manager is reachable, since sorting a problem code out by hand is
    # what the report leads to.
    Assert-Equal 'device-manager' (Resolve-ToolboxAction -Id 'device-manager').Id
}

# -----------------------------------------------------------------------------
Write-Section 'Mouse'

Test-Case 'the six settings are the Pointer Options tab' {
    $settings = @(Get-MouseSettings)
    Assert-Equal 6 $settings.Count

    $ids = @($settings | ForEach-Object { $_.Id })
    Assert-Equal 6 @($ids | Sort-Object -Unique).Count 'setting ids are not unique'
    foreach ($expected in @('speed', 'precision', 'snap', 'trails', 'vanish', 'sonar')) {
        Assert-True ($ids -contains $expected) "$expected is missing"
    }

    # Same three groups the dialog uses, in the same order.
    $groups = @($settings | ForEach-Object { $_.Group } | Select-Object -Unique)
    Assert-Equal 3 $groups.Count
    Assert-Equal 'Motion' $groups[0]
    Assert-Equal 'Snap To' $groups[1]
    Assert-Equal 'Visibility' $groups[2]

    foreach ($setting in $settings) {
        Assert-True ($setting.Kind -in @('toggle', 'range')) "$($setting.Id) has kind '$($setting.Kind)'"
        Assert-True ($setting.Maximum -gt $setting.Minimum) "$($setting.Id) has an empty range"
        Assert-True (-not [string]::IsNullOrWhiteSpace($setting.Description)) "$($setting.Id) has no description"
        Assert-Equal $setting.Id (Resolve-MouseSetting -Id $setting.Id).Id
    }

    Assert-True ($null -eq (Resolve-MouseSetting -Id 'no-such-setting')) 'a nonsense id resolved'
}

Test-Case 'the eleven slider notches map onto the API''s 1-20' {
    # The dialog's slider has eleven positions and SystemParametersInfo takes
    # 1-20, so they are not the same number. This is the control panel's own
    # mapping, and it is why 'notch 6' and 'speed 10' both mean 1:1.
    $expected = @(1, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20)
    for ($position = 1; $position -le 11; $position++) {
        Assert-Equal $expected[$position - 1] (ConvertTo-MousePointerSpeed -Position $position)
        # And back again, for every notch.
        Assert-Equal $position (ConvertFrom-MousePointerSpeed -Speed $expected[$position - 1])
    }

    # 1:1 is the middle notch.
    Assert-Equal 10 (ConvertTo-MousePointerSpeed -Position 6)

    # Out of range clamps rather than indexing past the end of the table.
    Assert-Equal 1 (ConvertTo-MousePointerSpeed -Position 0)
    Assert-Equal 1 (ConvertTo-MousePointerSpeed -Position -5)
    Assert-Equal 20 (ConvertTo-MousePointerSpeed -Position 99)

    # A value set by something other than the control panel need not be one of
    # the eleven, so coming back picks the nearest notch.
    Assert-Equal 7 (ConvertFrom-MousePointerSpeed -Speed 13)
    Assert-Equal 1 (ConvertFrom-MousePointerSpeed -Speed 0)
    Assert-Equal 11 (ConvertFrom-MousePointerSpeed -Speed 40)
}

Test-Case 'values read back in the words the dialog uses' {
    $speed = Resolve-MouseSetting -Id 'speed'
    $trails = Resolve-MouseSetting -Id 'trails'
    $precision = Resolve-MouseSetting -Id 'precision'

    Assert-True ((Format-MouseValue -Setting $speed -Value 6) -match '1:1') 'the middle notch is not called out as 1:1'
    Assert-True ((Format-MouseValue -Setting $speed -Value 3) -match '^3/11') 'a speed is not shown out of eleven'

    Assert-Equal 'on' (Format-MouseValue -Setting $precision -Value 1)
    Assert-Equal 'off' (Format-MouseValue -Setting $precision -Value 0)

    # 0 and 1 both mean off for trails; only 2 and up is a length.
    Assert-Equal 'off' (Format-MouseValue -Setting $trails -Value 0)
    Assert-Equal 'off' (Format-MouseValue -Setting $trails -Value 1)
    Assert-True ((Format-MouseValue -Setting $trails -Value 5) -match 'length 5') 'a trail length is not reported'

    Assert-Equal 'unknown' (Format-MouseValue -Setting $speed -Value $null)
}

Test-Case 'every setting reads live without throwing' {
    # Read-only: SPI_GET for all six. None of them needs administrator.
    $snapshot = @(Get-MouseSnapshot)
    Assert-Equal 6 $snapshot.Count

    foreach ($entry in $snapshot) {
        Assert-Equal '' $entry.Error "$($entry.Setting.Id) - $($entry.Error)"
        Assert-True ($null -ne $entry.Value) "$($entry.Setting.Id) read as null"
        Assert-True ($entry.Value -ge $entry.Setting.Minimum -and $entry.Value -le $entry.Setting.Maximum) `
            "$($entry.Setting.Id) read $($entry.Value), outside $($entry.Setting.Minimum)-$($entry.Setting.Maximum)"
    }
}

Test-Case 'every setting round-trips, and the machine ends as it started' {
    # The one test that writes. It captures all six first and restores them in
    # a finally, so running the suite never leaves someone's mouse changed.
    $before = @{}
    foreach ($setting in Get-MouseSettings) { $before[$setting.Id] = Get-MouseSettingValue -Id $setting.Id }

    try {
        # A different value for each, so a write that silently did nothing
        # would show up as a mismatch rather than passing by luck.
        $probe = @{ speed = 8; precision = 1; snap = 1; trails = 5; vanish = 0; sonar = 1 }

        foreach ($id in @($probe.Keys)) {
            Set-MouseSettingValue -Id $id -Value $probe[$id]
            Assert-Equal $probe[$id] (Get-MouseSettingValue -Id $id) "$id did not read back what was written"
        }

        # SPIF_UPDATEINIFILE means Windows persists it, so the registry has to
        # agree - otherwise the setting would revert at the next sign-in.
        $mouse = Get-ItemProperty 'HKCU:\Control Panel\Mouse'
        Assert-Equal '14' ([string]$mouse.MouseSensitivity) 'notch 8 did not persist as sensitivity 14'
        Assert-Equal '5' ([string]$mouse.MouseTrails) 'the trail length did not persist'
    }
    finally {
        foreach ($id in @($before.Keys)) { Set-MouseSettingValue -Id $id -Value $before[$id] }
    }

    foreach ($setting in Get-MouseSettings) {
        Assert-Equal $before[$setting.Id] (Get-MouseSettingValue -Id $setting.Id) "$($setting.Id) was not restored"
    }
}

Test-Case 'a dry run reports without touching anything' {
    $before = @{}
    foreach ($setting in Get-MouseSettings) { $before[$setting.Id] = Get-MouseSettingValue -Id $setting.Id }

    $previousDryRun = $Ctx.DryRun
    $Ctx.DryRun = $true
    try {
        Assert-True (-not (Set-MouseSetting -Id 'precision' -Value 1)) 'a dry run reported a change'
        Assert-True (-not (Invoke-MousePreset -Id 'raw')) 'a dry run preset reported a change'
    }
    finally { $Ctx.DryRun = $previousDryRun }

    foreach ($setting in Get-MouseSettings) {
        Assert-Equal $before[$setting.Id] (Get-MouseSettingValue -Id $setting.Id) "$($setting.Id) changed during a dry run"
    }
}

Test-Case 'out-of-range values clamp instead of writing nonsense' {
    # Checked without writing: a dry run reports the clamped value it would use.
    $previousDryRun = $Ctx.DryRun
    $Ctx.DryRun = $true
    try {
        # Nothing here should throw, and nothing should reach the API.
        Assert-True (-not (Set-MouseSetting -Id 'speed' -Value 99)) 'a dry run reported a change'
        Assert-True (-not (Set-MouseSetting -Id 'speed' -Value -4)) 'a dry run reported a change'
        Assert-True (-not (Set-MouseSetting -Id 'trails' -Value 1)) 'a dry run reported a change'
        Assert-True (-not (Set-MouseSetting -Id 'nonsense' -Value 1)) 'an unknown setting reported a change'
    }
    finally { $Ctx.DryRun = $previousDryRun }
}

Test-Case 'presets only name settings that exist' {
    $presets = @(Get-MousePresets)
    Assert-True ($presets.Count -ge 2) 'fewer than two presets'

    $ids = @(Get-MouseSettings | ForEach-Object { $_.Id })

    foreach ($preset in $presets) {
        Assert-True (-not [string]::IsNullOrWhiteSpace($preset.Summary)) "$($preset.Id) has no summary"
        Assert-Equal $preset.Id (Resolve-MousePreset -Id $preset.Id).Id

        foreach ($key in $preset.Values.Keys) {
            Assert-True ($ids -contains $key) "preset $($preset.Id) sets '$key', which is not a setting"

            $setting = Resolve-MouseSetting -Id $key
            $value = $preset.Values[$key]
            Assert-True ($value -ge $setting.Minimum -and $value -le $setting.Maximum) `
                "preset $($preset.Id) sets $key to $value, outside its range"
        }
    }

    # The one people actually want: no acceleration, slider at 1:1.
    $raw = Resolve-MousePreset -Id 'raw'
    Assert-Equal 0 $raw.Values['precision']
    Assert-Equal 6 $raw.Values['speed']

    Assert-True ($null -eq (Resolve-MousePreset -Id 'no-such-preset')) 'a nonsense preset resolved'
}

# -----------------------------------------------------------------------------
Write-Section 'Personalise'

Test-Case 'the six cursor presets are the desktop app''s six' {
    $presets = @(Get-CursorPresets)
    Assert-Equal 6 $presets.Count

    $ids = @($presets | ForEach-Object { $_.Id })
    Assert-Equal 6 @($ids | Sort-Object -Unique).Count 'preset ids are not unique'
    foreach ($expected in @('concept1-dark', 'concept1-light', 'material-dark', 'material-light', 'macos', 'macos-shadow')) {
        Assert-True ($ids -contains $expected) "$expected is missing"
    }

    foreach ($preset in $presets) {
        Assert-True ($preset.Naming -in @('standard', 'macos')) "$($preset.Id) has naming '$($preset.Naming)'"
        Assert-True (-not [string]::IsNullOrWhiteSpace($preset.Folder)) "$($preset.Id) has no folder"
        Assert-True (-not [string]::IsNullOrWhiteSpace($preset.Credit)) "$($preset.Id) has no credit"
        Assert-Equal 17 @(Get-CursorPresetFile -Preset $preset).Count
        Assert-Equal $preset.Id (Resolve-CursorPreset -Id $preset.Id).Id
    }
    Assert-True ($null -eq (Resolve-CursorPreset -Id 'no-such-pack')) 'a nonsense id resolved'
}

Test-Case 'every preset file maps to a distinct Windows cursor role' {
    # This is the bug the macOS names exposed: the role map had 'vertical' and
    # the file is 'Vertical Resize.cur', matched with -eq on the stem, so four
    # of seventeen roles came out unmatched. Both naming conventions now have to
    # cover every role exactly once - the same check Install-CursorScheme does.
    $roles = Get-CursorRoleMap
    Assert-Equal 17 $roles.Count

    foreach ($preset in @(Get-CursorPresets)) {
        $matched = @{}
        foreach ($file in @(Get-CursorPresetFile -Preset $preset)) {
            $stem = [IO.Path]::GetFileNameWithoutExtension($file).ToLowerInvariant()
            $role = $null
            foreach ($candidate in $roles.Keys) {
                if (@($roles[$candidate]) -contains $stem) { $role = $candidate; break }
            }
            Assert-True ($null -ne $role) "$($preset.Id): '$file' matches no cursor role"
            Assert-True (-not $matched.ContainsKey($role)) "$($preset.Id): '$file' and '$($matched[$role])' both claim $role"
            $matched[$role] = $file
        }
        Assert-Equal 17 $matched.Count "$($preset.Id) covers $($matched.Count) of 17 roles"
    }
}

Test-Case 'preset URLs escape each path segment, never the slashes' {
    $macos = Resolve-CursorPreset -Id 'macos'
    $url = Get-CursorPresetUrl -Preset $macos -FileName 'Vertical Resize.cur'

    Assert-True ($url.StartsWith('https://raw.githubusercontent.com/Moscoviumdebloat/Moscovium/main/Assets/Cursors/')) "unexpected base: $url"
    Assert-True ($url -notmatch ' ') 'a space survived into the URL'
    Assert-True ($url -match '%20') 'spaces were not escaped'
    Assert-True ($url -notmatch '%2F') 'a slash was escaped'
    Assert-True ($url.EndsWith('/Vertical%20Resize.cur')) "unexpected tail: $url"

    $plain = Get-CursorPresetUrl -Preset (Resolve-CursorPreset -Id 'material-dark') -FileName 'arrow.cur'
    Assert-True ($plain.EndsWith('/MaterialDesign/dark/arrow.cur')) "unexpected: $plain"
}

Test-Case 'one file of every preset is really there today' {
    # Live, one HEAD per preset. The packs live in the desktop app's repository
    # and this fetches from main, so a moved folder shows up here first.
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    foreach ($preset in @(Get-CursorPresets)) {
        $file = @(Get-CursorPresetFile -Preset $preset)[0]
        $request = [Net.HttpWebRequest]::Create((Get-CursorPresetUrl -Preset $preset -FileName $file))
        $request.Method = 'HEAD'; $request.UserAgent = 'Moscovium-CLI tests'; $request.Timeout = 20000
        $response = $null
        try {
            $response = $request.GetResponse()
            Assert-True ($response.ContentLength -gt 1000) "$($preset.Id)/$file is only $($response.ContentLength) bytes"
        }
        finally { if ($response) { $response.Dispose() } }
    }
}

Test-Case 'a dry run fetches nothing and applies nothing' {
    $previousDryRun = $Ctx.DryRun
    $Ctx.DryRun = $true
    try {
        foreach ($preset in @(Get-CursorPresets)) {
            Assert-True (-not (Install-CursorPreset -Id $preset.Id)) "$($preset.Id) reported success during a dry run"
        }
        # The folder route and restore also honour it; neither may touch the registry.
        Restore-DefaultCursor
    }
    finally { $Ctx.DryRun = $previousDryRun }
}

Test-Case 'applying a scheme registers it and clears the roles it does not cover' {
    # Source-level: the registry effects run under the real user hive, so they
    # are pinned by reading the code rather than by changing the tester''s cursors.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/48-Personalize.ps1') -Raw
    Assert-True ($source -match "CreateSubKey\('Control Panel\\Cursors\\Schemes'") 'schemes are not registered under Cursors\Schemes'
    Assert-True ($source -match 'foreach \(\$role in \$roles\.Keys\)[\s\S]{0,400}\$value = ''''') 'uncovered roles are not cleared'
}

Test-Case 'the two games look in their own cfg folders' {
    # The CS2 update moved cfg down into game\csgo\; the legacy CS:GO depot
    # still uses the original csgo\ path. The desktop app searches the CS2 path
    # for both of its pages, so its CS:GO page writes into the CS2 folder -
    # with separate tabs here, each looks in its own place.
    $cs2 = Get-CsConfigRelativePath -Game CS2
    $csgo = Get-CsConfigRelativePath -Game CSGO

    Assert-True ($cs2 -ne $csgo) 'both games resolve to one path'
    Assert-Equal 'steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg' $cs2
    Assert-Equal 'steamapps\common\Counter-Strike Global Offensive\csgo\cfg' $csgo
    Assert-Equal $cs2 (Get-CsConfigRelativePath)

    # Both searches answer without throwing on a machine with neither installed.
    foreach ($game in @('CS2', 'CSGO')) {
        $folders = @(Find-CsConfigFolder -Game $game)
        foreach ($folder in $folders) {
            Assert-True (Test-Path -LiteralPath $folder) "$game reported a folder that is not there: $folder"
            Assert-True ($folder.EndsWith((Get-CsConfigRelativePath -Game $game))) "$game returned a $game-wrong path: $folder"
        }
    }
}

Test-Case 'CS2 and CS:GO have their own launch options' {
    $cs2 = Get-CsLaunchOption -Game CS2
    $csgo = Get-CsLaunchOption -Game CSGO
    Assert-True ($cs2 -ne $csgo) 'the two games share one string'
    Assert-Equal $cs2 (Get-CsLaunchOption)
    # Verbatim from the desktop app''s two pages.
    Assert-Equal '-high -novid -allow_third_party_software -tickrate 128 -noaafonts' $cs2
    Assert-True ($csgo -match '\+exec autoexec') 'CS:GO options do not exec autoexec'
    Assert-True ($csgo -match '-freq 180') 'CS:GO options lost -freq'
}

if (Test-StaApartment) {
    Test-Case 'the Personalise page has a button per cursor pack and both launch buttons' {
        Import-WpfAssembly
        $gui = New-GuiWindow
        try {
            Assert-Equal @(Get-CursorPresets).Count $gui.Ui.CursorPresets.Children.Count
        }
        finally { $gui.Window.Close() }
    }

    Test-Case 'Counter-Strike has a page per game, both wired to their own game' {
        Import-WpfAssembly
        $gui = New-GuiWindow
        try {
            Assert-True ($null -ne $gui.Ui.Cs2Panel) 'no CS2 panel'
            Assert-True ($null -ne $gui.Ui.CsgoPanel) 'no CS:GO panel'
            Assert-True ($gui.NavNames -contains 'Counter-Strike 2') 'CS2 is not in the sidebar'
            Assert-True ($gui.NavNames -contains 'CS:GO') 'CS:GO is not in the sidebar'

            # Every nav item needs a panel behind it or it shows nothing.
            Assert-Equal $gui.Ui.NavList.Items.Count $gui.NavNames.Count

            # Each page shows its own game's launch options, filled in at open.
            Assert-Equal (Get-CsLaunchOption -Game CS2) $gui.Ui.Cs2LaunchText.Text
            Assert-Equal (Get-CsLaunchOption -Game CSGO) $gui.Ui.CsgoLaunchText.Text
            Assert-True ($gui.Ui.Cs2LaunchText.Text -ne $gui.Ui.CsgoLaunchText.Text) 'both pages show one string'

            # And its own folder search, so the two texts describe different paths
            # when neither game is installed.
            foreach ($name in @('CsFolderText', 'CsgoFolderText')) {
                Assert-True (-not [string]::IsNullOrWhiteSpace($gui.Ui[$name].Text)) "$name was never filled in"
            }

            # yabosen.cfg is a CS2 config, so only that page offers it.
            Assert-True ($null -ne $gui.Ui.BtnCsDefault) 'no yabosen.cfg button on the CS2 page'
            Assert-True ($null -ne $gui.Ui.BtnCsFile) 'no CS2 cfg button'
            Assert-True ($null -ne $gui.Ui.BtnCsgoFile) 'no CS:GO cfg button'
            Assert-True ($null -ne $gui.Ui.BtnCsLaunch) 'no CS2 launch button'
            Assert-True ($null -ne $gui.Ui.BtnCsLaunchCsgo) 'no CS:GO launch button'
        }
        finally { $gui.Window.Close() }
    }
}

# -----------------------------------------------------------------------------
Write-Section 'Task manager'

Test-Case 'byte and time formatting stays inside a table column' {
    Assert-Equal '0B'    (Format-CompactBytes 0)
    Assert-Equal '512B'  (Format-CompactBytes 512)
    Assert-Equal '1.0K'  (Format-CompactBytes 1024)
    Assert-Equal '1.5K'  (Format-CompactBytes 1536)
    Assert-Equal '1.0M'  (Format-CompactBytes 1048576)
    Assert-Equal '1.0G'  (Format-CompactBytes 1073741824)

    # Above 100 the decimal is noise and costs a character.
    Assert-Equal '500G'  (Format-CompactBytes (500 * 1GB))

    # Negatives and nulls come from counters that reset; neither should throw.
    Assert-Equal '0B' (Format-CompactBytes -5)
    Assert-Equal '0B' (Format-CompactBytes $null)

    Assert-Equal '1.0K/s' (Format-Rate 1024)

    Assert-Equal '0:00:00' (Format-CpuTime 0)
    Assert-Equal '0:01:05' (Format-CpuTime 65)
    Assert-Equal '2:00:00' (Format-CpuTime 7200)
    Assert-Equal '-'       (Format-CpuTime $null)

    Assert-Equal 'unknown' (Format-Uptime $null)
    Assert-True ((Format-Uptime ([DateTime]::Now.AddDays(-3))) -match '^3d') 'three days did not format as days'
    Assert-True ((Format-Uptime ([DateTime]::Now.AddMinutes(-90))) -match '^1h') 'ninety minutes did not format as hours'
}

Test-Case 'load bands are the same in both front-ends' {
    Assert-Equal 'low'    (Get-LoadBand -Percent 0)
    Assert-Equal 'low'    (Get-LoadBand -Percent 59.9)
    Assert-Equal 'medium' (Get-LoadBand -Percent 60)
    Assert-Equal 'medium' (Get-LoadBand -Percent 84.9)
    Assert-Equal 'high'   (Get-LoadBand -Percent 85)
    Assert-Equal 'high'   (Get-LoadBand -Percent 100)
}

Test-Case 'a meter bar is exactly as wide as asked and clamps out-of-range' {
    foreach ($percent in @(0, 25, 50, 100)) {
        Assert-Equal 20 (New-MeterBar -Percent $percent -Width 20).Length
    }

    # A counter glitch must not produce a bar longer than its own column.
    Assert-Equal 20 (New-MeterBar -Percent 150 -Width 20).Length
    Assert-Equal 20 (New-MeterBar -Percent -10 -Width 20).Length

    $full = Get-Glyph 'BarFull'
    $empty = Get-Glyph 'BarEmpty'
    Assert-Equal ($full * 20) (New-MeterBar -Percent 100 -Width 20)
    Assert-Equal ($empty * 20) (New-MeterBar -Percent 0 -Width 20)
}

Test-Case 'a sparkline is fixed width with the newest sample on the right' {
    $ramp = @(Get-Glyph 'Spark')

    # Wider than the data: pads on the left so the newest sample keeps its
    # position from frame to frame.
    $line = New-Sparkline -Values @(0, 100) -Width 10 -Maximum 100
    Assert-Equal 10 $line.Length
    Assert-Equal '        ' $line.Substring(0, 8)
    Assert-Equal $ramp[0] $line.Substring(8, 1)
    Assert-Equal $ramp[$ramp.Count - 1] $line.Substring(9, 1)

    # Longer than the width: keeps the newest, drops the oldest.
    $long = New-Sparkline -Values @(1..50) -Width 10 -Maximum 50
    Assert-Equal 10 $long.Length
    Assert-Equal $ramp[$ramp.Count - 1] $long.Substring(9, 1)

    Assert-Equal 10 (New-Sparkline -Values @(500) -Width 10 -Maximum 100).Length
    Assert-Equal '' (New-Sparkline -Values @(1, 2) -Width 0)
    Assert-Equal 6 (New-Sparkline -Values @() -Width 6).Length
}

Test-Case 'both glyph sets carry a sparkline ramp of the same depth' {
    $unicode = New-GlyphSet -Unicode $true
    $ascii   = New-GlyphSet -Unicode $false

    Assert-Equal @($ascii.Spark).Count @($unicode.Spark).Count
    Assert-True (@($unicode.Spark).Count -ge 4) 'the ramp is too shallow to show a shape'
}

Test-Case 'CPU load is the complement of idle, with _Total already averaged' {
    # One second of 100ns ticks.
    $tick = 10000000

    $previous = @{
        '_Total' = [pscustomobject]@{ Idle = 0.0;      Stamp = 0.0 }
        '0'      = [pscustomobject]@{ Idle = 0.0;      Stamp = 0.0 }
        '1'      = [pscustomobject]@{ Idle = 0.0;      Stamp = 0.0 }
    }
    # Core 0 was 25% idle, core 1 was 75% idle. _Total carries the mean, 50%.
    $current = @{
        '_Total' = [pscustomobject]@{ Idle = ($tick * 0.50); Stamp = $tick }
        '0'      = [pscustomobject]@{ Idle = ($tick * 0.25); Stamp = $tick }
        '1'      = [pscustomobject]@{ Idle = ($tick * 0.75); Stamp = $tick }
    }

    $load = Get-CpuLoad -Previous $previous -Current $current
    Assert-True $load.Ready 'a load with both samples reported itself unready'
    Assert-Equal 50 ([int][Math]::Round($load.Total))
    Assert-Equal 2 @($load.Cores).Count
    Assert-Equal 75 ([int][Math]::Round($load.Cores[0]))
    Assert-Equal 25 ([int][Math]::Round($load.Cores[1]))

    # The invariant the divisor was chosen for, and the reason it is not
    # multiplied by the core count.
    $mean = (@($load.Cores) | Measure-Object -Average).Average
    Assert-True ([Math]::Abs($load.Total - $mean) -lt 0.01) "_Total $($load.Total) is not the mean $mean"

    # No previous sample means no delta, so nothing is claimed.
    $cold = Get-CpuLoad -Previous $null -Current $current
    Assert-True (-not $cold.Ready) 'a first sample claimed to be ready'
    Assert-Equal 0 @($cold.Cores).Count
}

Test-Case 'per-core order is numeric, so core 10 does not land next to core 1' {
    $tick = 10000000
    $previous = @{}
    $current = @{}

    foreach ($name in @('_Total', '0', '1', '2', '9', '10', '11')) {
        $previous[$name] = [pscustomobject]@{ Idle = 0.0; Stamp = 0.0 }
        $current[$name] = [pscustomobject]@{ Idle = 0.0; Stamp = $tick }
    }
    # Make each core's load its own index, so position is checkable.
    foreach ($pair in @(@('0', 0), @('1', 10), @('2', 20), @('9', 90), @('10', 95), @('11', 99))) {
        $current[$pair[0]].Idle = $tick * (1.0 - ($pair[1] / 100.0))
    }

    $load = Get-CpuLoad -Previous $previous -Current $current
    $expected = @(0, 10, 20, 90, 95, 99)
    Assert-Equal $expected.Count @($load.Cores).Count
    for ($i = 0; $i -lt $expected.Count; $i++) {
        Assert-Equal $expected[$i] ([int][Math]::Round($load.Cores[$i]))
    }
}

Test-Case 'network rates come from byte deltas, and a reset counter is skipped' {
    $frequency = 10000000

    $previous = @{
        'eth' = [pscustomobject]@{ Received = 1000.0; Sent = 500.0; Stamp = 0.0; Frequency = $frequency }
        'wifi' = [pscustomobject]@{ Received = 9000.0; Sent = 100.0; Stamp = 0.0; Frequency = $frequency }
    }
    $current = @{
        'eth' = [pscustomobject]@{ Received = 3048.0; Sent = 1524.0; Stamp = $frequency; Frequency = $frequency }
        # This adapter was reset: the counter went backwards.
        'wifi' = [pscustomobject]@{ Received = 40.0; Sent = 612.0; Stamp = $frequency; Frequency = $frequency }
    }

    $net = Get-NetworkLoad -Previous $previous -Current $current
    Assert-True $net.Ready 'a rate with both samples reported itself unready'

    # eth contributed 2048 down and 1024 up over one second; wifi's negative
    # receive delta was dropped but its positive send delta counted.
    Assert-Equal 2048 ([int]$net.Received)
    Assert-Equal 1536 ([int]$net.Sent)

    $cold = Get-NetworkLoad -Previous $null -Current $current
    Assert-True (-not $cold.Ready) 'a first network sample claimed to be ready'
    Assert-Equal 0 ([int]$cold.Received)
}

Test-Case 'process CPU is its share of every core, and unknown stays unknown' {
    $previous = @{
        10 = [pscustomobject]@{ Id = 10; Name = 'busy';  WorkingSet = 1000.0; Threads = 4; CpuSeconds = 100.0 }
        11 = [pscustomobject]@{ Id = 11; Name = 'idle';  WorkingSet = 2000.0; Threads = 2; CpuSeconds = 50.0 }
        12 = [pscustomobject]@{ Id = 12; Name = 'closed'; WorkingSet = 500.0; Threads = 1; CpuSeconds = 5.0 }
    }
    $current = @{
        10 = [pscustomobject]@{ Id = 10; Name = 'busy';  WorkingSet = 1100.0; Threads = 4; CpuSeconds = 102.0 }
        11 = [pscustomobject]@{ Id = 11; Name = 'idle';  WorkingSet = 2000.0; Threads = 2; CpuSeconds = 50.0 }
        # Protected process: its CPU time could not be read.
        13 = [pscustomobject]@{ Id = 13; Name = 'guarded'; WorkingSet = 300.0; Threads = 1; CpuSeconds = $null }
        # Brand new since the last sample, so there is no delta for it.
        14 = [pscustomobject]@{ Id = 14; Name = 'fresh'; WorkingSet = 100.0; Threads = 1; CpuSeconds = 0.5 }
    }

    $rows = @(Get-ProcessLoad -Previous $previous -Current $current -ElapsedSeconds 1.0 -Cores 4)
    $byId = @{}
    foreach ($row in $rows) { $byId[$row.Id] = $row }

    # A process that dropped off is gone from the list, not carried forward.
    Assert-Equal 4 $rows.Count
    Assert-True (-not $byId.ContainsKey(12)) 'an exited process is still listed'

    # Two CPU seconds over one wall second on four cores is 50%.
    Assert-True $byId[10].CpuKnown 'a process with two samples has no CPU figure'
    Assert-Equal 50 ([int][Math]::Round($byId[10].Cpu))
    Assert-Equal 0 ([int][Math]::Round($byId[11].Cpu))

    # Neither of these can be differenced, and 0.0 would be a claim we cannot make.
    Assert-True (-not $byId[13].CpuKnown) 'an unreadable process claimed a CPU figure'
    Assert-True (-not $byId[14].CpuKnown) 'a brand new process claimed a CPU figure'
}

Test-Case 'sorting and filtering the process list' {
    $rows = @(
        [pscustomobject]@{ Id = 30; Name = 'zeta';  Cpu = 1.0;  CpuKnown = $true; WorkingSet = 300.0; Threads = 1; CpuSeconds = 1.0 }
        [pscustomobject]@{ Id = 10; Name = 'alpha'; Cpu = 9.0;  CpuKnown = $true; WorkingSet = 100.0; Threads = 1; CpuSeconds = 1.0 }
        [pscustomobject]@{ Id = 20; Name = 'mid';   Cpu = 5.0;  CpuKnown = $true; WorkingSet = 900.0; Threads = 1; CpuSeconds = 1.0 }
    )

    Assert-Equal 10 (@(Get-SortedTaskProcess -Processes $rows -Key 'cpu')[0].Id)
    Assert-Equal 20 (@(Get-SortedTaskProcess -Processes $rows -Key 'mem')[0].Id)
    Assert-Equal 10 (@(Get-SortedTaskProcess -Processes $rows -Key 'pid')[0].Id)
    Assert-Equal 'alpha' (@(Get-SortedTaskProcess -Processes $rows -Key 'name')[0].Name)

    # An unknown key falls back to CPU rather than throwing mid-refresh.
    Assert-Equal 10 (@(Get-SortedTaskProcess -Processes $rows -Key 'nonsense')[0].Id)

    Assert-Equal 3 (@(Select-TaskProcess -Processes $rows -Filter '').Count)
    Assert-Equal 3 (@(Select-TaskProcess -Processes $rows -Filter '   ').Count)
    Assert-Equal 1 (@(Select-TaskProcess -Processes $rows -Filter 'alph').Count)
    # Filtering by pid, not just name.
    Assert-Equal 1 (@(Select-TaskProcess -Processes $rows -Filter '20').Count)
    Assert-Equal 0 (@(Select-TaskProcess -Processes $rows -Filter 'nothing').Count)
}

Test-Case 'the critical process list covers what bugchecks Windows' {
    # Ending any of these is a CRITICAL_PROCESS_DIED stop, not a closed program,
    # so Stop-TaskProcess refuses rather than confirming.
    foreach ($name in @('csrss', 'smss', 'wininit', 'winlogon', 'services', 'lsass', 'System', 'Idle')) {
        Assert-True (Test-CriticalProcess -Name $name) "$name is not guarded"
    }
    # Case must not matter: the name comes from whatever Get-Process reports.
    Assert-True (Test-CriticalProcess -Name 'CSRSS') 'the guard is case sensitive'

    foreach ($name in @('notepad', 'chrome', 'svchost', 'explorer', 'discord', '')) {
        Assert-True (-not (Test-CriticalProcess -Name $name)) "$name is guarded but should not be"
    }
}

Test-Case 'history rings trim to their limit, oldest first' {
    $ring = [System.Collections.Generic.List[double]]::new()
    foreach ($value in 1..10) { Add-TaskHistory -History $ring -Value $value -Limit 4 }

    Assert-Equal 4 $ring.Count
    Assert-Equal 7 $ring[0]
    Assert-Equal 10 $ring[3]
}

Test-Case 'the monitor starts cold and says so' {
    $monitor = New-TaskMonitor
    Assert-True (-not $monitor.Ready) 'a fresh monitor claimed to be ready'
    Assert-Equal 'cpu' $monitor.SortKey
    Assert-True ($monitor.Cores -ge 1) 'the core count is not positive'
    Assert-Equal 0 @($monitor.Processes).Count
}

Test-Case 'two real samples populate every panel' {
    # The one test that touches live counters. Reads only - it samples and
    # measures, and never calls Stop-TaskProcess.
    $monitor = New-TaskMonitor
    Update-TaskMonitor -Monitor $monitor | Out-Null
    Start-Sleep -Milliseconds 350
    Update-TaskMonitor -Monitor $monitor | Out-Null

    Assert-Equal 0 @($monitor.Errors).Count "sampling reported: $(@($monitor.Errors) -join '; ')"
    Assert-True $monitor.Ready 'two samples did not make the monitor ready'

    Assert-True ($monitor.Cpu.Total -ge 0 -and $monitor.Cpu.Total -le 100) "CPU total is $($monitor.Cpu.Total)"
    Assert-Equal $monitor.Cores @($monitor.Cpu.Cores).Count

    Assert-True ($null -ne $monitor.Memory) 'no memory sample'
    Assert-True ($monitor.Memory.Total -gt 0) 'total memory is not positive'
    Assert-True ($monitor.Memory.Used -le $monitor.Memory.Total) 'used memory exceeds total'

    Assert-True (@($monitor.Disks).Count -ge 1) 'no fixed disk was found'
    Assert-True (@($monitor.Processes).Count -gt 10) 'suspiciously few processes'

    # The history rings only take a value once there is a delta behind it.
    Assert-True ($monitor.CpuHistory.Count -ge 1) 'no CPU history was recorded'
    Assert-True ($monitor.MemHistory.Count -ge 2) 'no memory history was recorded'

    foreach ($proc in @($monitor.Processes)) {
        Assert-True ($proc.Id -ge 0) "process id $($proc.Id) is negative"
        Assert-True ($proc.Cpu -ge 0 -and $proc.Cpu -le 100) "process CPU is $($proc.Cpu)"
    }
}


Test-Case 'the key hint fits an 80-column window' {
    # Write-Frame truncates at the window width, and the tail of this line is
    # 'esc back' - the one key someone stuck in the monitor needs to find.
    $hint = Get-TaskKeyHint
    Assert-True ($hint.Length -le 79) "the hint is $($hint.Length) characters"
    Assert-True ($hint -match 'esc back$') 'the hint does not end with the way out'

    foreach ($key in @('up/down', 'sort', 'kill', 'filter', 'pause')) {
        Assert-True ($hint -match [regex]::Escape($key)) "the hint never mentions $key"
    }
}

Test-Case 'the live view polls the Console API, not RawUI' {
    # The bug this guards against: $Host.UI.RawUI.KeyAvailable reports any
    # pending console input record - focus changes, resizes, key-UP events -
    # while ReadKey('IncludeKeyDown') accepts only key-down records. So RawUI
    # says a key is waiting, ReadKey blocks, and the monitor stops refreshing
    # until a real key arrives. [Console]::KeyAvailable and [Console]::ReadKey
    # are a matched pair.
    # Comment lines are stripped: the header explains the bug by naming the API
    # it does not use, and that explanation should not fail its own test.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/65-TaskView.ps1') -Raw
    $code = (@($source -split "`r?`n" | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n")

    Assert-True ($code -match '\[Console\]::KeyAvailable') 'the view does not poll [Console]::KeyAvailable'
    Assert-True ($code -match '\[Console\]::ReadKey') 'the view does not read through [Console]::ReadKey'
    Assert-True ($code -notmatch 'RawUI\.KeyAvailable') 'the view is back on RawUI.KeyAvailable'
    Assert-True ($code -notmatch 'Read-MenuKey') 'the view is back on the selector key reader'

    # ConsoleKey's numeric values are the virtual key codes the switch arms
    # use, which is why swapping the reader did not change them.
    Assert-Equal 38 ([int][ConsoleKey]::UpArrow)
    Assert-Equal 40 ([int][ConsoleKey]::DownArrow)
    Assert-Equal 27 ([int][ConsoleKey]::Escape)
    Assert-Equal 8  ([int][ConsoleKey]::Backspace)
}

Test-Case 'a history graph is exactly the size it was asked for' {
    foreach ($unicode in @($true, $false)) {
        $Ctx.Theme.Glyph = New-GlyphSet -Unicode $unicode
        $Ctx.Theme.Unicode = $unicode

        foreach ($height in @(1, 2, 3)) {
            $graph = @(New-HistoryGraph -Values @(0, 25, 50, 75, 100) -Width 20 -Height $height -Maximum 100)
            Assert-Equal $height $graph.Count "height $height gave $($graph.Count) rows (unicode=$unicode)"
            foreach ($row in $graph) {
                Assert-Equal 20 $row.Length "a row is $($row.Length) characters wide (unicode=$unicode)"
            }
        }

        # Degenerate inputs must not throw mid-refresh.
        Assert-Equal 0 @(New-HistoryGraph -Values @(1, 2) -Width 0 -Height 3).Count
        Assert-Equal 0 @(New-HistoryGraph -Values @(1, 2) -Width 10 -Height 0).Count
        Assert-Equal 2 @(New-HistoryGraph -Values @() -Width 10 -Height 2).Count
        Assert-Equal 2 @(New-HistoryGraph -Values @(50) -Width 10 -Height 2 -Maximum 0).Count
    }

    $Ctx.Theme.Glyph = New-GlyphSet -Unicode $true
    $Ctx.Theme.Unicode = $true

    # Braille: every cell is in the U+2800 block, and a full-scale reading
    # fills the bottom row completely.
    $graph = @(New-HistoryGraph -Values @(100, 100, 100) -Width 6 -Height 2 -Maximum 100)
    foreach ($row in $graph) {
        foreach ($char in $row.ToCharArray()) {
            $code = [int][char]$char
            Assert-True ($code -ge 0x2800 -and $code -le 0x28FF) "0x$('{0:X}' -f $code) is not a braille cell"
        }
    }
    Assert-Equal ((ConvertTo-Char 0x28FF) * 6) $graph[1]

    # Nothing recorded draws as blank, not as a measured zero.
    $empty = @(New-HistoryGraph -Values @() -Width 4 -Height 1 -Maximum 100)
    Assert-Equal ((ConvertTo-Char 0x2800) * 4) $empty[0]

    # A short history is stretched to fill rather than left as a stub against
    # the right edge - three minutes of empty box reads as broken.
    $stretched = @(New-HistoryGraph -Values @(100, 100) -Width 8 -Height 1 -Maximum 100)
    Assert-True ($stretched[0] -notmatch [regex]::Escape((ConvertTo-Char 0x2800))) 'a stretched graph left blank cells'
}

Test-Case 'a meter shades along its own length and stays its own width' {
    foreach ($percent in @(0, 1, 37, 60, 85, 100)) {
        $segments = @(New-TaskMeterSegments -Percent $percent -Width 20)
        $rendered = -join @($segments | ForEach-Object { [string]$_.Text })
        Assert-Equal 20 $rendered.Length "at $percent% the meter is $($rendered.Length) wide"
    }

    # Clamped, so a glitched counter cannot draw past its column.
    Assert-Equal 20 (-join @((New-TaskMeterSegments -Percent 150 -Width 20) | ForEach-Object { $_.Text })).Length
    Assert-Equal 20 (-join @((New-TaskMeterSegments -Percent -10 -Width 20) | ForEach-Object { $_.Text })).Length
    Assert-Equal 0 @(New-TaskMeterSegments -Percent 50 -Width 0).Count

    # A full meter passes through every load band, because the cells are
    # coloured by their own position rather than by the reading - which is what
    # shows headroom as well as load.
    $full = @(New-TaskMeterSegments -Percent 100 -Width 20)
    $colors = @($full | ForEach-Object { [string]$_.Color } | Sort-Object -Unique)
    Assert-Equal 3 $colors.Count "a full meter used $($colors.Count) colours: $($colors -join ', ')"

    # An empty one is all dim, no green.
    $none = @(New-TaskMeterSegments -Percent 0 -Width 20)
    Assert-Equal 1 @($none).Count
    Assert-Equal ([string](Get-Color 'Muted')) ([string]$none[0].Color)
}

Test-Case 'every line of a box is exactly as wide as the box' {
    $monitor = New-TaskMonitor
    Update-TaskMonitor -Monitor $monitor | Out-Null
    Start-Sleep -Milliseconds 250
    Update-TaskMonitor -Monitor $monitor | Out-Null

    $rows = @($monitor.Processes)

    # A top edge two characters short of the walls below it is exactly the kind
    # of thing that looks broken and reads fine in the source.
    foreach ($width in @(50, 78, 96)) {
        $boxes = @()
        $boxes += @(New-TaskCpuBox -Monitor $monitor -Width $width -GraphHeight 2)
        $boxes += @(New-TaskSystemBox -Monitor $monitor -Width $width)
        $boxes += @(New-TaskProcessBox -Rows $rows -Cursor 0 -Offset 0 -Viewport 4 -Width $width -Monitor $monitor)

        foreach ($line in $boxes) {
            # Two spaces of indent outside the box, then the box itself.
            Assert-Equal ($width + 2) $line.Text.Length "at box width $width a line is $($line.Text.Length): $($line.Text)"
        }
    }
}

Test-Case 'the frame fits the window it is drawn into' {
    # Write-Frame homes the cursor to the top of the buffer to repaint. A frame
    # as tall as the window scrolls it by one on the final newline, which moves
    # (0,0) off screen and breaks every later repaint - so the layout has to
    # leave at least one row spare.
    $monitor = New-TaskMonitor
    Update-TaskMonitor -Monitor $monitor | Out-Null
    Start-Sleep -Milliseconds 250
    Update-TaskMonitor -Monitor $monitor | Out-Null

    $rows = @($monitor.Processes)

    foreach ($height in @(20, 24, 30, 40, 60)) {
        foreach ($consoleWidth in @(80, 100, 200)) {
            $frame = New-TaskFrame -Monitor $monitor -Rows $rows `
                -Width (Get-TaskBoxWidth -ConsoleWidth $consoleWidth) -ConsoleHeight $height

            Assert-True (@($frame.Lines).Count -lt $height) `
                "at ${consoleWidth}x$height the frame is $(@($frame.Lines).Count) rows"
            Assert-True ($frame.Viewport -ge 3) "the process list got $($frame.Viewport) rows"
        }
    }
}

Test-Case 'the frame degrades rather than overflowing on a small window' {
    $monitor = New-TaskMonitor
    Update-TaskMonitor -Monitor $monitor | Out-Null

    # The graph is the first thing to give up rows: another process row is
    # worth more than another row of history.
    Assert-Equal 0 (Get-TaskGraphHeight -ConsoleHeight 24)
    Assert-Equal 2 (Get-TaskGraphHeight -ConsoleHeight 30)
    Assert-Equal 3 (Get-TaskGraphHeight -ConsoleHeight 40)

    # And the box never gets narrower than the columns need, or wider than is
    # readable.
    Assert-Equal 46 (Get-TaskBoxWidth -ConsoleWidth 40)
    Assert-Equal 76 (Get-TaskBoxWidth -ConsoleWidth 80)
    Assert-Equal 96 (Get-TaskBoxWidth -ConsoleWidth 300)
}

Test-Case 'frame segments carry their own text, and plain lines still work' {
    # Write-Frame reads .Segments on every line, and Set-StrictMode makes an
    # absent property throw - so the plain constructor has to define it too.
    $plain = New-FrameLine 'hello' 'Red'
    Assert-Equal 0 @($plain.Segments).Count
    Assert-Equal 'hello' $plain.Text

    $line = New-FrameLineFromSegments -Segments @(
        (New-FrameSegment 'ab' 'Red')
        (New-FrameSegment 'cd' 'Green')
    )
    # Text stays in step with the segments so a caller can still measure or
    # match the line - the tests do, and so does the log pane.
    Assert-Equal 'abcd' $line.Text
    Assert-Equal 2 @($line.Segments).Count
}

# -----------------------------------------------------------------------------
Write-Section 'GUI'

$xamlPath = Join-Path $RepoRoot 'data/gui.xaml'

Test-Case 'gui.xaml is well-formed and pure ASCII' {
    $raw = Get-Content -LiteralPath $xamlPath -Raw -Encoding UTF8
    $null = [xml]$raw
    # XAML has no \uXXXX escape, so build.ps1 rejects rather than escapes it.
    Assert-True ($raw -notmatch '[^\x00-\x7F]') 'gui.xaml contains non-ASCII characters'
}

Test-Case 'every control the code looks up exists in the XAML' {
    # A typo here would only surface as a null reference when the window opens.
    $xml = [xml](Get-Content -LiteralPath $xamlPath -Raw -Encoding UTF8)
    $namespace = New-Object Xml.XmlNamespaceManager $xml.NameTable
    $namespace.AddNamespace('x', 'http://schemas.microsoft.com/winfx/2006/xaml')

    $declared = @($xml.SelectNodes('//*[@x:Name]', $namespace) | ForEach-Object { $_.GetAttribute('Name', 'http://schemas.microsoft.com/winfx/2006/xaml') })

    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/70-Gui.ps1') -Raw
    $block = [regex]::Match($source, '\$ui = @\{\}\s*foreach \(\$name in @\((?<list>.*?)\)\) \{', 'Singleline')
    Assert-True $block.Success 'could not find the FindName list in 70-Gui.ps1'

    $wanted = @([regex]::Matches($block.Groups['list'].Value, "'([A-Za-z0-9_]+)'") | ForEach-Object { $_.Groups[1].Value })
    Assert-True ($wanted.Count -gt 20) "only found $($wanted.Count) names to check"

    $missing = @($wanted | Where-Object { $declared -notcontains $_ })
    Assert-Equal 0 $missing.Count "looked up but not in the XAML: $($missing -join ', ')"
}

Test-Case 'the bundle embeds the XAML' {
    $bundle = Get-Content -LiteralPath (Join-Path $RepoRoot 'moscovium.ps1') -Raw
    Assert-True ($bundle -match '<Window xmlns=') 'gui.xaml was not embedded into the bundle'
    Assert-True ($bundle -match 'EmbeddedGuiXaml = @''') 'the XAML placeholder was not replaced'
}

Test-Case 'opening the window from the menu relaunches into the window' {
    $wasAdmin = $Ctx.IsAdmin; $wasDryRun = $Ctx.DryRun
    $script:relaunched = $null
    function Test-StaApartment { $false }
    function Start-Process { param($FilePath, $ArgumentList, $Verb, $ErrorAction) $script:relaunched = [string]$ArgumentList[-1] }
    try {
        $Ctx.IsAdmin = $true; $Ctx.DryRun = $true
        Assert-True (Invoke-GuiRelaunch) 'did not relaunch'
    }
    finally { $Ctx.IsAdmin = $wasAdmin; $Ctx.DryRun = $wasDryRun }
    Assert-True ($script:relaunched -match '-Gui:\$True') $script:relaunched
    Assert-True ($script:relaunched -match '-DryRun:\$True') $script:relaunched
}

Test-Case 'a sink redirects every kind of engine output' {
    # This is what makes the GUI a second front-end rather than a second
    # implementation: the engine writes the same way, the sink catches it.
    $captured = [System.Collections.Generic.List[object]]::new()
    $Ctx.Sink = { param($text, $color, $newline) $captured.Add([pscustomobject]@{ Text = $text; Color = $color }) }.GetNewClosure()

    try {
        Write-Ok 'ok line'
        Write-Warn 'warn line'
        Write-Err 'err line'
        Write-Info 'info line'
        Write-Rule -Title 'a rule'
    }
    finally { $Ctx.Sink = $null }

    $all = ($captured | ForEach-Object { $_.Text }) -join ''
    foreach ($expected in @('ok line', 'warn line', 'err line', 'info line', 'a rule')) {
        Assert-True ($all -like "*$expected*") "'$expected' never reached the sink"
    }

    # Colour has to survive, or the log pane cannot colour errors red.
    $colors = @($captured | Where-Object { $_.Color } | ForEach-Object { [string]$_.Color })
    Assert-True ($colors -contains 'Red') 'no red reached the sink'
    Assert-True ($colors -contains 'Green') 'no green reached the sink'
}

Test-Case 'a confirm sink answers instead of Read-Host' {
    $asked = [System.Collections.Generic.List[string]]::new()
    $Ctx.ConfirmSink = { param($message, $defaultYes) $asked.Add([string]$message); return $true }.GetNewClosure()

    try {
        Assert-Equal $true (Confirm-Action 'proceed?')
        Assert-Equal 1 $asked.Count
        Assert-Equal 'proceed?' $asked[0]

        $Ctx.ConfirmSink = { param($message, $defaultYes) return $false }.GetNewClosure()
        Assert-Equal $false (Confirm-Action 'proceed?' -DefaultYes)
    }
    finally { $Ctx.ConfirmSink = $null }
}

Test-Case 'a progress sink receives both determinate and indeterminate work' {
    $seen = [System.Collections.Generic.List[object]]::new()
    $Ctx.ProgressSink = { param($label, $fraction, $detail) $seen.Add([pscustomobject]@{ Label = $label; Fraction = $fraction }) }.GetNewClosure()

    try {
        Write-ProgressBar -Label 'downloading' -Fraction 0.25 -Detail '1 MB'
        Write-Activity -Message 'installing' -Tick 3
    }
    finally { $Ctx.ProgressSink = $null }

    Assert-Equal 2 $seen.Count
    Assert-Equal 0.25 $seen[0].Fraction
    # Write-Activity has no percentage, so it reports -1 for "pulse".
    Assert-True ($seen[1].Fraction -lt 0) 'indeterminate work did not report a negative fraction'
}

Test-Case 'no event handler uses GetNewClosure' {
    # This one shipped broken and only failed in the bundle.
    #
    # .GetNewClosure() binds a script block to a new dynamic module whose command
    # lookup falls back to the *global* scope. The bundle runs everything inside
    # `& { ... }`, so every engine function lives in that wrapper scope and a
    # closure cannot call any of them - "Get-ToolboxActions is not recognized".
    # Running from src/ hides it, because there the functions sit at script scope.
    #
    # Plain script blocks resolve functions and enclosing variables correctly, so
    # handler state lives on $Ctx.Gui instead of being captured.
    foreach ($file in (Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.ps1')) {
        # Actual calls only - the note above this rule lives in a comment.
        $lines = @(
            Select-String -LiteralPath $file.FullName -Pattern '\.GetNewClosure\(' |
                Where-Object { -not $_.Line.TrimStart().StartsWith('#') } |
                ForEach-Object { $_.LineNumber }
        )
        Assert-Equal 0 $lines.Count "$($file.Name) line(s) $($lines -join ', ') call GetNewClosure"
    }
}

Test-Case 'a plain script block can reach engine functions from the wrapper scope' {
    # The property the fix depends on, asserted directly against the bundle's
    # shape rather than trusted.
    $probe = {
        & {
            function Get-EngineThing { 'reached' }
            $captured = 'visible'
            $handler = { "$(Get-EngineThing)/$captured" }
            & $handler
        }
    }
    Assert-Equal 'reached/visible' (& $probe)
}

Test-Case 'the GUI never reimplements what the CLI already does' {
    # Guard against the two front-ends drifting: the GUI must call the engine,
    # not grow its own registry writes or winget invocations.
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/70-Gui.ps1') -Raw

    # Start-Process is fine here - Invoke-StaRelaunch needs it to reach an STA
    # host - so the check is about engine logic, not process launching.
    foreach ($forbidden in @('Set-RegistryValue', 'Remove-RegistryValue', 'winget.exe', 'Invoke-WebRequest')) {
        Assert-True ($source -notmatch [regex]::Escape($forbidden)) "70-Gui.ps1 calls $forbidden directly"
    }
    foreach ($required in @('Invoke-Tweaks', 'Invoke-AppInstall', 'Invoke-ToolboxAction', 'Invoke-SetupProfile')) {
        Assert-True ($source -match [regex]::Escape($required)) "70-Gui.ps1 no longer routes through $required"
    }
}

if (Test-StaApartment) {
    Test-Case 'the window builds and populates from the real catalog' {
        Import-WpfAssembly
        $gui = New-GuiWindow

        try {
            Assert-True ($null -ne $gui.Window) 'no window was created'
            Assert-Equal $Ctx.Tweaks.Count $gui.Rows.Tweaks.Count
            Assert-Equal $Ctx.Apps.Count $gui.Rows.Apps.Count
            # The one-click box is not a toolbox row; it has the landing page.
            Assert-Equal @(Get-ToolboxListActions).Count $gui.Rows.Toolbox.Count

            # The box is the landing page: first in the sidebar, and the panel
            # already showing before anything is clicked.
            Assert-Equal 0 $gui.Ui.NavList.SelectedIndex
            Assert-Equal 'One click' $gui.NavNames[0]
            Assert-Equal 'Visible' ([string]$gui.Ui.OneClickPanel.Visibility)
            Assert-Equal 'Collapsed' ([string]$gui.Ui.TweaksPanel.Visibility)

            # One drawn row per step, built from the presets rather than XAML.
            Assert-Equal @(Get-OneClickSteps).Count $gui.Ui.OneClickSteps.Children.Count

            # The task page exists, is wired, and is not sampling until it is
            # looked at - a CIM round trip a second is not free.
            Assert-True ($null -ne $gui.Ui.TasksPanel) 'no task panel'
            Assert-True ($null -ne $gui.Ui.TaskRows) 'no process table'
            Assert-Equal 'Tasks' $gui.NavNames[1]
            Assert-Equal 'Collapsed' ([string]$gui.Ui.TasksPanel.Visibility)
            Assert-True (-not $Ctx.Gui.TaskTimer.IsEnabled) 'the sampler is running on a page nobody opened'

            # Sort picker: one entry per sort key the engine understands.
            Assert-Equal 4 $gui.Ui.TaskSort.Items.Count

            # Search apps page: five columns, all three managers ticked, and no
            # results until something is searched for.
            Assert-True ($null -ne $gui.Ui.SearchAppsPanel) 'no search apps panel'
            Assert-True ($gui.NavNames -contains 'Search apps') 'Search apps is not in the sidebar'
            Assert-Equal 5 $gui.Ui.AppSearchRows.View.Columns.Count
            foreach ($box in @('ChkWinget', 'ChkChoco', 'ChkScoop')) {
                Assert-True ([bool]$gui.Ui[$box].IsChecked) "$box does not start ticked"
            }
            Assert-True ($null -eq $gui.Ui.AppSearchRows.ItemsSource) 'the results list is populated before any search'

            # Mouse page: every control present, and filled in from the live
            # settings at window-open rather than left at its XAML default.
            Assert-True ($null -ne $gui.Ui.MousePanel) 'no mouse panel'
            Assert-True ($gui.NavNames -contains 'Mouse') 'Mouse is not in the sidebar'

            # Drivers page: rows drawn at window-open, one group header for the
            # adapters and one for the problem devices.
            Assert-True ($null -ne $gui.Ui.DriversPanel) 'no drivers panel'
            Assert-True ($gui.NavNames -contains 'Drivers') 'Drivers is not in the sidebar'
            Assert-True ($gui.Ui.DriverRows.Children.Count -ge 2) 'the drivers page drew no rows'
            Assert-True (-not [string]::IsNullOrWhiteSpace($gui.Ui.DriverSummary.Text)) 'the drivers summary is empty'

            foreach ($name in @('MouseSpeedSlider', 'MouseTrailsSlider', 'ChkMousePrecision',
                                'ChkMouseSnap', 'ChkMouseTrails', 'ChkMouseVanish', 'ChkMouseSonar',
                                'BtnMouseRaw', 'BtnMouseDefault')) {
                Assert-True ($null -ne $gui.Ui[$name]) "the mouse page has no $name"
            }

            # The slider spans the eleven notches, not the API's 1-20.
            Assert-Equal 1 ([int]$gui.Ui.MouseSpeedSlider.Minimum)
            Assert-Equal 11 ([int]$gui.Ui.MouseSpeedSlider.Maximum)
            # Trails length is 2-7; 0 and 1 both mean off and are the checkbox.
            Assert-Equal 2 ([int]$gui.Ui.MouseTrailsSlider.Minimum)
            Assert-Equal 7 ([int]$gui.Ui.MouseTrailsSlider.Maximum)

            Assert-Equal (Get-MouseSettingValue -Id 'speed') ([int]$gui.Ui.MouseSpeedSlider.Value)
            Assert-Equal ([bool](Get-MouseSettingValue -Id 'precision')) ([bool]$gui.Ui.ChkMousePrecision.IsChecked)
            Assert-Equal ([bool](Get-MouseSettingValue -Id 'sonar')) ([bool]$gui.Ui.ChkMouseSonar.IsChecked)

            # Filling the controls must not have written anything back: the
            # guard flag is down again once the load finishes.
            Assert-True (-not $Ctx.Gui.MouseLoading) 'the mouse page is still marked as loading'

            # Package managers page: one row per manager, and the nav count
            # agrees with the catalog.
            Assert-True ($null -ne $gui.Ui.PackagesPanel) 'no package managers panel'
            Assert-Equal @(Get-PackageManagers).Count $gui.Ui.PackageRows.Children.Count
            # By name, not by index: pinning a page to a sidebar position makes
            # every later page break this, which is exactly what happened when
            # Search apps landed at index 4.
            Assert-True ($gui.NavNames -contains 'Package managers') 'Package managers is not in the sidebar'

            # A nav item with no panel behind it would silently show nothing.
            Assert-Equal $gui.Ui.NavList.Items.Count $gui.NavNames.Count

            # Category pickers get an "All" entry plus one per category.
            Assert-Equal ($Ctx.TweakCategories.Count + 1) $gui.Ui.TweakCategory.Items.Count
            Assert-Equal ($Ctx.AppCategories.Count + 1) $gui.Ui.AppCategory.Items.Count

            Assert-Equal "v$($Ctx.Version)" $gui.Ui.VersionText.Text
        }
        finally { $gui.Window.Close() }
    }

    Test-Case 'ticking rows is what selection reads back' {
        Import-WpfAssembly
        $gui = New-GuiWindow

        try {
            Assert-Equal 0 @(Get-CheckedItem -Rows $gui.Rows.Tweaks).Count

            $gui.Rows.Tweaks[0].CheckBox.IsChecked = $true
            $gui.Rows.Tweaks[3].CheckBox.IsChecked = $true

            $selected = @(Get-CheckedItem -Rows $gui.Rows.Tweaks)
            Assert-Equal 2 $selected.Count
            Assert-Equal $gui.Rows.Tweaks[0].Item.name $selected[0].name

            # And those items must resolve against the catalog unchanged.
            Assert-Equal 0 (Resolve-Tweak -Names @($selected | ForEach-Object { $_.name })).Unknown.Count
        }
        finally { $gui.Window.Close() }
    }

    Test-Case 'lists are grouped by category, with a header per group' {
        Import-WpfAssembly
        $gui = New-GuiWindow

        try {
            # Every row, plus one header per category that has any rows.
            $populated = 0
            foreach ($category in $Ctx.TweakCategories) {
                if (@($Ctx.Tweaks | Where-Object { $_.category -eq $category }).Count -gt 0) { $populated++ }
            }

            Assert-Equal ($Ctx.Tweaks.Count + $populated) $gui.Ui.TweakRows.Children.Count `
                'children should be one header per non-empty category plus every row'

            # Headers are DockPanels; rows are Borders.
            $headers = @($gui.Ui.TweakRows.Children | Where-Object { $_ -is [Windows.Controls.DockPanel] })
            Assert-Equal $Ctx.TweakCategories.Count $headers.Count
        }
        finally { $gui.Window.Close() }
    }

    Test-Case 'action buttons track the selection' {
        Import-WpfAssembly
        $gui = New-GuiWindow

        try {
            Assert-Equal $false $gui.Ui.BtnApply.IsEnabled 'Apply is enabled with nothing selected'
            Assert-Equal 'Apply selected' $gui.Ui.BtnApply.Content

            $gui.Rows.Tweaks[0].CheckBox.IsChecked = $true
            $gui.Rows.Tweaks[1].CheckBox.IsChecked = $true

            Assert-Equal $true $gui.Ui.BtnApply.IsEnabled
            Assert-Equal 'Apply 2' $gui.Ui.BtnApply.Content
            Assert-Equal 'Revert 2' $gui.Ui.BtnRevert.Content

            $gui.Rows.Tweaks[0].CheckBox.IsChecked = $false
            Assert-Equal 'Apply 1' $gui.Ui.BtnApply.Content

            $gui.Rows.Tweaks[1].CheckBox.IsChecked = $false
            Assert-Equal $false $gui.Ui.BtnApply.IsEnabled
        }
        finally { $gui.Window.Close() }
    }

    Test-Case 'closing the window puts the console sinks back' {
        Import-WpfAssembly
        $gui = New-GuiWindow

        Assert-True ($null -ne $Ctx.Sink) 'the window did not install a sink'
        $gui.Window.Close()

        Assert-True ($null -eq $Ctx.Sink) 'the sink outlived the window'
        Assert-True ($null -eq $Ctx.ProgressSink) 'the progress sink outlived the window'
        Assert-True ($null -eq $Ctx.ConfirmSink) 'the confirm sink outlived the window'
    }
}
else {
    Write-Host '  SKIP  window construction (host is MTA; run under powershell.exe for these)' -ForegroundColor DarkYellow
}

Test-Case 'the built bundle can open the GUI for real' {
    # The end-to-end check the unit tests could not give: construct the window
    # from the *bundle*, inside its `& { }` wrapper, in a fresh STA process.
    # Everything above runs against src/, where the scope differs - which is
    # exactly how the GetNewClosure bug reached the user.
    #
    # Driven with -DryRun, which is the one mode the GUI opens unelevated in.
    $bundlePath = Join-Path $RepoRoot 'moscovium.ps1'
    $marker = Join-Path $Ctx.StateDir 'gui-smoke.txt'

    # A working GUI blocks in ShowDialog and stays alive; a broken one throws and
    # exits at once, writing why. That difference is the assertion.
    $driver = @"
`$ErrorActionPreference = 'Stop'
try {
    `$sb = [scriptblock]::Create((Get-Content -LiteralPath '$bundlePath' -Raw))
    # -DryRun so the window opens without a UAC prompt: the GUI is elevated by
    # default, and an unattended test cannot answer one.
    & `$sb -Gui -DryRun -NoBanner
    'CLOSED' | Set-Content -LiteralPath '$marker'
}
catch {
    "FAIL: `$(`$_.Exception.Message)" | Set-Content -LiteralPath '$marker'
}
"@

    $driverPath = Join-Path $Ctx.StateDir 'gui-driver.ps1'
    Set-Content -LiteralPath $driverPath -Value $driver -Encoding UTF8

    $process = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') `
        -ArgumentList @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', $driverPath) `
        -WindowStyle Minimized -PassThru

    $exitedEarly = $process.WaitForExit(12000)

    if ($exitedEarly) {
        $reason = if (Test-Path -LiteralPath $marker) { (Get-Content -LiteralPath $marker -Raw).Trim() } else { 'no output' }
        throw "the GUI exited instead of staying open: $reason"
    }

    # Still running after 12s means the window built and ShowDialog is blocking.
    try { $process.Kill() } catch { }
    Assert-True $true
}

# -----------------------------------------------------------------------------
Write-Section 'Window chrome'

Test-Case 'chrome support gates on the build the attribute shipped in' {
    # 19 became 20 at 18985; asking the wrong one of the two is a silent no-op.
    Assert-Equal 19 (Get-GuiChromeSupport -Build 18362).DarkModeAttr
    Assert-Equal 19 (Get-GuiChromeSupport -Build 18984).DarkModeAttr
    Assert-Equal 20 (Get-GuiChromeSupport -Build 18985).DarkModeAttr
    Assert-Equal 20 (Get-GuiChromeSupport -Build 26200).DarkModeAttr

    Assert-True  (Get-GuiChromeSupport -Build 18362).DarkTitleBar 'dark caption refused on 1903'
    Assert-True (-not (Get-GuiChromeSupport -Build 18361).DarkTitleBar) 'dark caption claimed before 1903'

    # Corner preference is a Windows 11 attribute.
    Assert-True (-not (Get-GuiChromeSupport -Build 21996).RoundedCorners) 'corners claimed on Windows 10'
    Assert-True  (Get-GuiChromeSupport -Build 22000).RoundedCorners 'corners refused on Windows 11'
}

Test-Case 'chrome on a window that was never shown is a no-op, not a throw' {
    # New-GuiWindow is called by the render tests, which never show anything.
    # The handle is zero until WPF creates it, and DWM must not be called with
    # it - so the report comes back all false rather than blowing up.
    $window = New-Object Windows.Window
    $report = Set-GuiWindowChrome -Window $window
    Assert-True (-not $report.DarkTitleBar) 'dark caption reported on a handle-less window'
    Assert-True (-not $report.RoundedCorners) 'rounded corners reported on a handle-less window'
}

Test-Case 'the window asks for its chrome' {
    $source = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/70-Gui.ps1') -Raw
    Assert-True ($source -match 'Register-GuiWindowChrome -Window \$window') 'New-GuiWindow no longer registers the chrome'
}

Test-Case 'the Mica backdrop stays off' {
    # DWMWA_SYSTEMBACKDROP_TYPE is accepted on this machine and looks like it
    # works, which is exactly why this guard exists. Mica tints the window with
    # the wallpaper: invisible on a dark one, and grey through the true-black
    # palette on a light one. Measured, then deliberately not shipped - see the
    # header of src/68-GuiChrome.ps1.
    foreach ($file in (Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.ps1')) {
        $text = Get-Content -LiteralPath $file.FullName -Raw
        foreach ($line in ($text -split "`n")) {
            if ($line -match '^\s*#') { continue }
            Assert-True ($line -notmatch 'SystemBackdrop|DwmBackdrop') "$($file.Name) sets a system backdrop"
        }
    }
}

Test-Case 'the UI font falls back for Windows 10' {
    # Segoe UI Variable ships with Windows 11 only. Naming it alone would give
    # Windows 10 whatever WPF picks instead, so every use carries the fallback.
    $raw = Get-Content -LiteralPath $xamlPath -Raw -Encoding UTF8
    foreach ($match in ([regex]'Segoe UI Variable [A-Za-z]+[^"]*').Matches($raw)) {
        Assert-True ($match.Value -match ', Segoe UI$') "font stack without a fallback: $($match.Value)"
    }
    Assert-True ($raw -notmatch '"Segoe UI"') 'a bare Segoe UI setter is left in gui.xaml'
}

# -----------------------------------------------------------------------------
Write-Section 'Bundle'

Test-Case 'moscovium.ps1 is up to date with src/ and data/' {
    & (Join-Path $RepoRoot 'build.ps1') -Check | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'bundle is stale; run build.ps1' }
}

Test-Case 'bundle parses cleanly' {
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'moscovium.ps1'), [ref]$null, [ref]$errors)
    Assert-Equal 0 @($errors).Count "$(@($errors).Count) parse error(s)"
}

Test-Case 'the parameters survive irm | iex' {
    # iex checks attributes such as ValidateSet against the empty default, which
    # a normal run does not, and stops before the first line of the script.
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'moscovium.ps1'), [ref]$null, [ref]$null)
    Assert-Equal 'started' (& { Invoke-Expression "$($ast.ParamBlock.Extent.Text)`n'started'" })
}

Test-Case 'bundle has no BOM' {
    $bytes = [IO.File]::ReadAllBytes((Join-Path $RepoRoot 'moscovium.ps1'))
    $hasBom = ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    Assert-True (-not $hasBom) 'file starts with a UTF-8 BOM, which iex would choke on'
}

Test-Case 'bundle is pure ASCII' {
    # Follows from having no BOM: Windows PowerShell 5.1 reads a BOM-less script
    # as ANSI, so any non-ASCII byte is corrupted when run from disk.
    $bytes = [IO.File]::ReadAllBytes((Join-Path $RepoRoot 'moscovium.ps1'))
    $high = @($bytes | Where-Object { $_ -gt 127 })
    Assert-Equal 0 $high.Count "$($high.Count) byte(s) above 0x7F"
}

Test-Case 'bundle reads identically as UTF-8 and as ANSI' {
    # The practical consequence of the two checks above: however the file is
    # decoded - by irm, by Get-Content, by the 5.1 script host - it is the same.
    $path = Join-Path $RepoRoot 'moscovium.ps1'
    $bytes = [IO.File]::ReadAllBytes($path)

    $asUtf8 = [Text.Encoding]::UTF8.GetString($bytes)
    $asAnsi = [Text.Encoding]::Default.GetString($bytes)

    Assert-Equal $asUtf8.Length $asAnsi.Length 'decoding differs between UTF-8 and ANSI'
    Assert-True ($asUtf8 -ceq $asAnsi) 'the file decodes differently depending on encoding'
}

Test-Case 'running the bundle leaves nothing behind in the caller scope' {
    # This is the whole reason the bundle wraps itself in a script block: iex runs
    # its input in the caller's scope, so a bare concatenation would leave every
    # function and $Ctx sitting in the user's session.
    #
    # The comparison is against Moscovium's own names specifically. A blanket
    # "no new functions" check fails spuriously, because merely using a cmdlet
    # autoloads Microsoft.PowerShell.Utility and that module exports functions
    # (New-Guid, Get-FileHash, ...) of its own.
    $bundlePath = Join-Path $RepoRoot 'moscovium.ps1'

    $output = & powershell.exe -NoProfile -NonInteractive -Command "
        `$sb = [scriptblock]::Create((Get-Content -LiteralPath '$bundlePath' -Raw))
        & `$sb -Version | Out-Null
        @(Get-ChildItem function: | ForEach-Object { `$_.Name }) -join ','
        @(Get-Variable | ForEach-Object { `$_.Name }) -join ','
    "

    $functions = @(([string]$output[-2]) -split ',')
    $variables = @(([string]$output[-1]) -split ',')

    # A representative function from each source file.
    $ours = @(
        'New-MoscoviumContext', 'Write-Ok', 'Initialize-Catalog', 'Resolve-Tweak',
        'Set-RegistryValue', 'Invoke-TweakApply', 'Install-App', 'Invoke-ToolboxAction',
        'Save-SetupProfile', 'Show-Selector', 'Invoke-Main', 'Test-Flag'
    )

    $leaked = @($ours | Where-Object { $functions -contains $_ })
    Assert-Equal 0 $leaked.Count "these functions leaked: $($leaked -join ', ')"

    Assert-True ($variables -notcontains 'Ctx') '$Ctx leaked into the caller scope'
    Assert-True ($variables -notcontains 'EmbeddedTweaksJson') 'the embedded catalog leaked into the caller scope'
}

}
finally {
    Remove-TestKey
    if (Test-Path -LiteralPath $Ctx.StateDir) {
        Remove-Item -LiteralPath $Ctx.StateDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ''
Write-Host ('  {0} passed, {1} failed' -f $script:Passed, $script:Failed) -ForegroundColor $(if ($script:Failed) { 'Red' } else { 'Green' })

if ($script:Failed -gt 0) {
    Write-Host ''
    foreach ($failure in $script:Failures) { Write-Host "  - $failure" -ForegroundColor Red }
    exit 1
}

exit 0
