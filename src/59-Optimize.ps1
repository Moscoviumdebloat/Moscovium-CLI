# =============================================================================
# Optimization tools that are not tweaks: presets, the system scan, the
# before/after benchmark, ping, drive health, startup apps, per-game settings,
# DNS, cleanup and app removal.
# =============================================================================

# -----------------------------------------------------------------------------
# Presets and the system scan
# -----------------------------------------------------------------------------

function Invoke-Preset {
    param([Parameter(Mandatory)][string]$Id)

    $preset = $Ctx.Presets | Where-Object { $_.id -eq $Id } | Select-Object -First 1
    if (-not $preset) { throw "No preset '$Id'." }

    # In the preset's own order: the restore point comes first.
    $tweaks = @(foreach ($name in $preset.tweaks) { $Ctx.Tweaks | Where-Object { $_.name -eq $name } })

    Write-Info $preset.description
    foreach ($tweak in $tweaks) { Write-Info "- $($tweak.name)" }
    Write-TweakRisk -Tweaks $tweaks

    if (Confirm-Action "Apply these $($tweaks.Count) tweaks?" -DefaultYes) { Invoke-Tweaks -Tweaks $tweaks -Mode Apply }
}

# Integrated Intel and AMD graphics are not worth a gaming preset.
$GamingGpuPattern = 'GeForce|RTX|Radeon RX|Arc\W+[AB]\d'

function Get-SystemProfile {
    $media = 'unknown'
    try {
        $number = (Get-Partition -DriveLetter $env:SystemDrive[0] -ErrorAction Stop).DiskNumber
        $media = [string](Get-PhysicalDisk -ErrorAction Stop | Where-Object { $_.DeviceId -eq $number }).MediaType
    }
    catch { Write-Log "Could not read the system drive type: $($_.Exception.Message)" 'WARN' }

    [pscustomobject]@{
        Laptop  = @(Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue).Count -gt 0
        RamGB   = [Math]::Round((Get-MemorySample).Total / 1GB)
        Media   = $media
        Gpus    = @(Get-GraphicsAdapter | ForEach-Object { $_.Name })
        Gaming  = @(Get-GraphicsAdapter | Where-Object { $_.Name -match $GamingGpuPattern }).Count -gt 0
        Build   = [Environment]::OSVersion.Version.Build
    }
}

function Get-RecommendedPresetId {
    param([Parameter(Mandatory)]$System)

    if ($System.RamGB -le 8) { return 'lowend' }
    if ($System.Laptop)      { return 'laptop' }
    if ($System.Gaming)      { return 'gaming' }
    return 'safe'
}

# Some tweaks turn off things older Windows versions do not have.
function Test-TweakFitsBuild {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int]$Build)
    $needs = $Ctx.MinBuild.PSObject.Properties[$Name]
    return (-not $needs -or $Build -ge $needs.Value)
}

function Show-SystemScan {
    $system = Get-SystemProfile
    $kind = if ($system.Laptop) { 'laptop' } else { 'desktop' }
    Write-Info "$kind, $($system.RamGB) GB RAM, system drive: $($system.Media)"
    foreach ($gpu in $system.Gpus) { Write-Info $gpu }
    Write-Info "Windows $(if ($system.Build -ge 22000) { '11' } else { '10' }), build $($system.Build)"
    if ($system.Build -lt 22000) { Write-Warn 'Microsoft stopped supporting Windows 10 in October 2025. Windows 11 matters more than any tweak here.' }

    $id = Get-RecommendedPresetId -System $system
    $preset = $Ctx.Presets | Where-Object { $_.id -eq $id }
    $missing = @($Ctx.Tweaks | Where-Object { $preset.tweaks -contains $_.name -and (Test-TweakFitsBuild -Name $_.name -Build $system.Build) -and (Get-TweakStatus -Tweak $_) -in @('NotApplied', 'Partial') })

    Write-Line ''
    if ($missing.Count -eq 0) { Write-Ok "Everything in the $($preset.name) preset is already applied." }
    else {
        Write-Step "Best fit: the $($preset.name) preset. $($missing.Count) of its tweaks are not applied:"
        foreach ($tweak in $missing) { Write-Info "- $($tweak.name)" }
        Write-Info "Apply it with:  -Toolbox preset-$id"
    }

    if ($system.Media -eq 'HDD') { Write-Info "Windows runs from a hard drive: 'Disable SysMain' may help, an SSD would help far more." }
    $startup = @(Get-StartupApp | Where-Object { $_.Enabled -and -not $_.Task }).Count
    if ($startup -gt 8) { Write-Info "$startup apps start with Windows. Trim them with -Startup." }
}

# -----------------------------------------------------------------------------
# Benchmark
#
# What a debloat can plausibly change, and nothing more. Not a frame rate.
# -----------------------------------------------------------------------------

function Measure-Latency {
    param([Parameter(Mandatory)][string]$Address, [int]$Count = 20)

    $times = [System.Collections.Generic.List[double]]::new()
    $ping = New-Object Net.NetworkInformation.Ping
    try {
        for ($i = 0; $i -lt $Count; $i++) {
            try {
                $reply = $ping.Send($Address, 1000)
                if ($reply.Status -eq 'Success') { $times.Add($reply.RoundtripTime) }
                # Do not spend a second each on an address that never answers.
                elseif ($i -eq 2 -and $times.Count -eq 0) { break }
            }
            catch { Write-Log "Ping ${Address}: $($_.Exception.Message)" 'WARN'; break }
            Start-Sleep -Milliseconds 100
        }
    }
    finally { $ping.Dispose() }

    if ($times.Count -eq 0) { return $null }

    # Jitter is how much each reply differs from the one before it.
    $steps = @(for ($i = 1; $i -lt $times.Count; $i++) { [Math]::Abs($times[$i] - $times[$i - 1]) })
    [pscustomobject]@{
        Average = [Math]::Round(($times | Measure-Object -Average).Average, 1)
        Jitter  = $(if ($steps.Count) { [Math]::Round(($steps | Measure-Object -Average).Average, 1) } else { 0 })
        Loss    = [Math]::Round(100 * ($Count - $times.Count) / $Count)
    }
}

function Test-Ping {
    $router = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1 -ExpandProperty NextHop

    $results = @{}
    foreach ($target in @(@('router', $router), @('internet', '1.1.1.1'))) {
        if (-not $target[1] -or $target[1] -eq '0.0.0.0') { continue }
        $result = Measure-Latency -Address $target[1]
        $results[$target[0]] = $result
        $text = if ($result) { "$($result.Average) ms, jitter $($result.Jitter) ms, $($result.Loss)% lost" } else { 'no answer' }
        Write-Info ('{0,-10} {1,-16} {2}' -f $target[0], $target[1], $text)
    }

    # Routers answer pings when they get round to it, so a slow one only counts
    # when what lies behind it suffers too.
    $local, $far = $results['router'], $results['internet']
    if ($local -and $far -and (($local.Loss -gt 0 -and $far.Loss -gt 0) -or ($local.Average -gt 10 -and $far.Average -ge $local.Average))) {
        Write-Info 'The trouble starts between this PC and the router. Try a cable, or move closer.'
    }
    Write-Info 'A game server is further away than this. Compare runs with each other, not with your in-game ping.'
}

function Show-DriveHealth {
    foreach ($disk in @(Get-PhysicalDisk -ErrorAction Stop | Sort-Object DeviceId)) {
        $line = "$($disk.FriendlyName)  $($disk.MediaType), $(Format-Bytes $disk.Size): $($disk.HealthStatus)"
        if ($disk.HealthStatus -eq 'Healthy') { Write-Ok $line }
        else { Write-Err "$line - back up this drive now." }

        # Many drives report only some of these.
        $counter = $disk | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
        if (-not $counter) { continue }
        $parts = @(
            if ($null -ne $counter.Wear -and $disk.MediaType -eq 'SSD') { "$($counter.Wear)% worn" }
            if ($counter.Temperature) { "$($counter.Temperature) C" }
            if ($counter.PowerOnHours) { "$($counter.PowerOnHours) hours on" }
            if ($counter.ReadErrorsUncorrected) { "$($counter.ReadErrorsUncorrected) unreadable" }
        )
        if ($parts.Count) { Write-Info ($parts -join ', ') }
    }
}

function Get-BenchmarkSample {
    $first = Get-CpuRawSample
    Start-Sleep -Seconds 3
    $cpu = Get-CpuLoad -Previous $first -Current (Get-CpuRawSample)

    # Windows' own measurement of the last boot; the log needs administrator.
    $boot = $null
    try {
        $entry = Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-Diagnostics-Performance/Operational'; Id = 100 } -MaxEvents 1 -ErrorAction Stop
        $node = ([xml]$entry.ToXml()).Event.EventData.Data | Where-Object { $_.Name -eq 'BootTime' }
        $boot = [Math]::Round([double]$node.'#text' / 1000, 1)
    }
    catch { Write-Log "No boot time: $($_.Exception.Message)" }

    $ping = Measure-Latency -Address '1.1.1.1'

    [pscustomobject]@{
        taken     = (Get-Date).ToString('yyyy-MM-dd HH:mm')
        ramMB     = [Math]::Round((Get-MemorySample).Used / 1MB)
        processes = @(Get-Process).Count
        services  = @(Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Running' }).Count
        cpu       = [Math]::Round($cpu.Total, 1)
        bootSec   = $boot
        pingMs    = $(if ($ping) { $ping.Average })
        jitterMs  = $(if ($ping) { $ping.Jitter })
    }
}

function Invoke-Benchmark {
    Write-Step 'Measuring for a few seconds. Close your apps first for a fair comparison.'
    $now = Get-BenchmarkSample

    $path = Join-Path $Ctx.StateDir 'benchmark.json'
    $runs = @()
    if (Test-Path -LiteralPath $path) {
        $saved = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        $runs = @($saved)
    }

    $base = if ($runs.Count -gt 0) { $runs[0] }
    if ($base) { Write-Info "compared with the first run, $($base.taken)" }

    foreach ($row in @(
        @('RAM in use (MB)', 'ramMB'), @('Processes', 'processes'), @('Running services', 'services'),
        @('CPU load (%)', 'cpu'), @('Last boot (s)', 'bootSec'),
        @('Ping (ms)', 'pingMs'), @('Jitter (ms)', 'jitterMs')
    )) {
        $value = $now.($row[1])
        if ($null -eq $value) { Write-Info "$($row[0].PadRight(20)) $(if ($row[1] -eq 'bootSec') { 'needs administrator' } else { 'no answer' })"; continue }

        $change = ''
        # A first run from an older version has no ping.
        $before = if ($base -and $base.PSObject.Properties[$row[1]]) { $base.($row[1]) }
        if ($null -ne $before) { $change = '{0:+0.#;-0.#;no change}' -f ($value - $before) }
        Write-Info ('{0} {1,-10} {2}' -f $row[0].PadRight(20), $value, $change)
    }

    Initialize-State
    $json = ConvertTo-Json -InputObject @($runs + $now) -Depth 3
    [IO.File]::WriteAllText($path, $json, (New-Object Text.UTF8Encoding $false))
    if ($base) { Write-Info "Start over by deleting $path" }
    else { Write-Ok 'Saved. Apply your tweaks, restart, and run it again to compare.' }
}

# -----------------------------------------------------------------------------
# Startup apps
#
# On and off through StartupApproved, exactly as Task Manager does it, so the
# entry itself is never deleted and either tool can undo the other.
# shortcut: Store apps' startup tasks are not listed, add when someone needs them.
# -----------------------------------------------------------------------------

$StartupApprovedPath = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
$StartupSources = @(
    [pscustomobject]@{ Hive = 'HKEY_CURRENT_USER';  Run = 'Software\Microsoft\Windows\CurrentVersion\Run'; Approved = 'Run' }
    [pscustomobject]@{ Hive = 'HKEY_LOCAL_MACHINE'; Run = 'Software\Microsoft\Windows\CurrentVersion\Run'; Approved = 'Run' }
    [pscustomobject]@{ Hive = 'HKEY_LOCAL_MACHINE'; Run = 'Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Approved = 'Run32' }
    [pscustomobject]@{ Hive = 'HKEY_CURRENT_USER';  Run = ''; Approved = 'StartupFolder'; Folder = 'Startup' }
    [pscustomobject]@{ Hive = 'HKEY_LOCAL_MACHINE'; Run = ''; Approved = 'StartupFolder'; Folder = 'CommonStartup' }
)

# Programs' own scheduled tasks: updaters, mostly. Windows' are left out, since
# turning off the wrong one breaks things quietly.
function Get-ProgramTask {
    param($Folder)

    if (-not $Folder) {
        $service = New-Object -ComObject 'Schedule.Service'
        $service.Connect()
        $Folder = $service.GetFolder('\')
    }

    # 1 includes hidden tasks.
    foreach ($task in $Folder.GetTasks(1)) { [pscustomobject]@{ Name = $task.Name; Path = $task.Path; Enabled = $task.Enabled } }
    foreach ($child in $Folder.GetFolders(0)) {
        if ($child.Path -notin @('\Microsoft', '\SoftLanding')) { Get-ProgramTask -Folder $child }
    }
}

function Get-StartupApp {
    foreach ($source in $StartupSources) {
        $entries = @()
        if ($source.Run) {
            $target = Resolve-RegistryPath -FullPath "$($source.Hive)\$($source.Run)"
            $base = Open-RegistryBase -Hive $target.Hive
            try {
                $key = $base.OpenSubKey($target.SubPath, $false)
                if ($key) {
                    $entries = @($key.GetValueNames() | Where-Object { $_ } | ForEach-Object { @{ Name = $_; Command = [string]$key.GetValue($_) } })
                    $key.Dispose()
                }
            }
            finally { $base.Dispose() }
        }
        else {
            $folder = [Environment]::GetFolderPath($source.Folder)
            if ($folder) {
                $entries = @(Get-ChildItem -LiteralPath $folder -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -ne 'desktop.ini' } | ForEach-Object { @{ Name = $_.Name; Command = $_.FullName } })
            }
        }

        foreach ($entry in $entries) {
            $path = "$($source.Hive)\$StartupApprovedPath\$($source.Approved)"
            $state = Get-RegistryValueSnapshot -Path $path -Name $entry.Name
            [pscustomobject]@{
                Name = $entry.Name; Command = $entry.Command; Approved = $path
                NeedsAdmin = ($source.Hive -eq 'HKEY_LOCAL_MACHINE'); Task = $false
                # Absent means enabled; otherwise an odd first byte is off.
                Enabled = -not ($state.existed -and ([byte[]]$state.value)[0] % 2)
            }
        }
    }

    foreach ($task in @(Get-ProgramTask)) {
        [pscustomobject]@{ Name = $task.Name; Command = $task.Path; Approved = ''; NeedsAdmin = $true; Task = $true; Enabled = $task.Enabled }
    }
}

function Set-StartupApp {
    param([Parameter(Mandatory)]$App, [Parameter(Mandatory)][bool]$Enabled)

    $verb = if ($Enabled) { 'on' } else { 'off' }
    if ($App.Enabled -eq $Enabled) { Write-Info "$($App.Name) is already $verb."; return }
    if ($Ctx.DryRun) { Write-Info "would turn $($App.Name) $verb at startup"; return }
    if ($App.NeedsAdmin -and -not $Ctx.IsAdmin) { Write-Err "$($App.Name) is not just yours, so changing it needs administrator."; return }

    if ($App.Task) {
        try {
            Set-TweakValue -Item ([pscustomobject]@{ type = 'Task'; path = $App.Command; name = 'State'; value = $(if ($Enabled) { 'Enabled' } else { 'Disabled' }) })
            Write-Ok "Scheduled task $($App.Name) is $verb."
        }
        catch { Write-Err "$($App.Name) - $($_.Exception.Message)" }
        return
    }

    $bytes = New-Object byte[] 12
    $bytes[0] = if ($Enabled) { 2 } else { 3 }
    if (-not $Enabled) { [BitConverter]::GetBytes((Get-Date).ToFileTime()).CopyTo($bytes, 4) }

    try {
        Set-RegistryValue -Path $App.Approved -Name $App.Name -Type 'Binary' -Value $bytes
        Write-Ok "$($App.Name) is $verb at startup."
    }
    catch { Write-Err "$($App.Name) - $($_.Exception.Message)" }
}

function Set-StartupAppByName {
    param([Parameter(Mandatory)][string[]]$Names, [Parameter(Mandatory)][bool]$Enabled)

    $apps = @(Get-StartupApp)
    foreach ($name in $Names) {
        $found = @($apps | Where-Object { $_.Name -eq $name })
        if ($found.Count -eq 0) { $found = @($apps | Where-Object { Test-NameMatch -Value $_.Name -Pattern $name }) }
        if ($found.Count -eq 0) { Write-Err "No startup app matches '$name'."; continue }
        foreach ($app in $found) { Set-StartupApp -App $app -Enabled $Enabled }
    }
}

function Show-StartupApp {
    Write-SectionHeading 'Startup apps'
    foreach ($app in @(Get-StartupApp | Sort-Object Task, Name)) {
        $glyph, $color = if ($app.Enabled) { (Get-Glyph 'Checked'), (Get-Color 'Ok') } else { (Get-Glyph 'Unchecked'), (Get-Color 'Muted') }
        Write-Line "  $glyph " -Color $color -NoNewline
        Write-Line $app.Name
        Write-Info "$(if ($app.Task) { 'scheduled task: ' })$($app.Command)"
    }
    Write-Line ''
    Write-Info 'Change with:  -DisableStartup <names>   -EnableStartup <names>'
}

# -----------------------------------------------------------------------------
# Per-game settings
#
# Ordinary tweaks built around one .exe, so snapshots and undo come for free.
# -----------------------------------------------------------------------------

$GameSettings = [ordered]@{
    gpu        = 'Use the high-performance GPU'
    priority   = 'High CPU priority'
    fullscreen = 'Turn off fullscreen optimizations'
}

function Resolve-GamePath {
    param([Parameter(Mandatory)][string]$Path)

    $file = Get-Item -LiteralPath $Path.Trim('"') -ErrorAction SilentlyContinue
    if (-not $file -or $file.PSIsContainer -or $file.Extension -ne '.exe') { throw "'$Path' is not an .exe file." }
    return $file.FullName
}

function New-GameTweak {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Setting)

    $item = switch ($Setting) {
        'gpu' { @{ path = $Path; name = 'GpuPreference'; type = 'DirectX'; value = '2' } }
        'priority' {
            # Windows keys this by file name, so it covers every copy of the game.
            @{
                path = "HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\$(Split-Path -Leaf $Path)\PerfOptions"
                name = 'CpuPriorityClass'; type = 'DWord'; value = 3
            }
        }
        'fullscreen' {
            # One string shared with the other compatibility options: add to it.
            $layers = 'HKEY_CURRENT_USER\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'
            $flags = [string](Get-RegistryValueSnapshot -Path $layers -Name $Path).value
            if (($flags -split '\s+') -notcontains 'DISABLEDXMAXIMIZEDWINDOWEDMODE') {
                $flags = "$(if ($flags) { $flags } else { '~' }) DISABLEDXMAXIMIZEDWINDOWEDMODE"
            }
            @{ path = $layers; name = $Path; type = 'String'; value = $flags }
        }
        default { throw "No game setting '$Setting'. Known: $($GameSettings.Keys -join ', ')." }
    }

    [pscustomobject]@{
        name = "Game ${Setting}: $Path"; description = $GameSettings[$Setting]; category = 'Gaming & Performance'
        kind = 'Registry'; risk = 'Safe'; registry = @([pscustomobject]$item)
    }
}

function Set-GameSetting {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string[]]$Settings, [switch]$Revert)

    $full = Resolve-GamePath -Path $Path
    $tweaks = @(foreach ($setting in $Settings) { New-GameTweak -Path $full -Setting $setting })
    # Reverting a game means whatever was set on it, not all three.
    if ($Revert) { $tweaks = @($tweaks | Where-Object { Find-TweakBackup -TweakName $_.name }) }
    if ($tweaks.Count -eq 0) { Write-Warn "Moscovium has not changed anything for $(Split-Path -Leaf $full)."; return }

    Invoke-Tweaks -Tweaks $tweaks -Mode $(if ($Revert) { 'Revert' } else { 'Apply' })
}

# -----------------------------------------------------------------------------
# DNS
# -----------------------------------------------------------------------------

$DnsServers = @{
    cloudflare = @('1.1.1.1', '1.0.0.1', '2606:4700:4700::1111', '2606:4700:4700::1001')
    quad9      = @('9.9.9.9', '149.112.112.112', '2620:fe::fe', '2620:fe::9')
    google     = @('8.8.8.8', '8.8.4.4', '2001:4860:4860::8888', '2001:4860:4860::8844')
}

function Get-DnsBackupPath { Join-Path $Ctx.StateDir 'dns-previous.json' }

# Physical adapters only: a VPN sets its own DNS on purpose.
function Get-DnsAdapter { @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' }) }

# The servers typed in by hand. Empty means automatic, which is what has to be
# told apart from the addresses the router handed out.
function Get-StaticDns {
    param([Parameter(Mandatory)][string]$InterfaceGuid)

    @(foreach ($stack in @('Tcpip', 'Tcpip6')) {
        $value = Get-RegistryValueSnapshot -Name 'NameServer' `
            -Path "HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services\$stack\Parameters\Interfaces\$InterfaceGuid"
        [string]$value.value -split '[,\s]+' | Where-Object { $_ }
    })
}

function Set-DnsProvider {
    param([Parameter(Mandatory)][string]$Id)

    $adapters = @(Get-DnsAdapter)
    if ($adapters.Count -eq 0) { throw 'No connected network adapter.' }

    # Guid -> servers. The first change wins, so switching providers twice still
    # restores what was there before Moscovium.
    $path = Get-DnsBackupPath
    $previous = @{}
    if (Test-Path -LiteralPath $path) {
        (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json).PSObject.Properties |
            ForEach-Object { $previous[$_.Name] = @($_.Value) }
    }

    if ($Id -eq 'restore') {
        foreach ($adapter in $adapters) {
            # Servers set by hand are not ours to reset.
            if (-not $previous.ContainsKey($adapter.InterfaceGuid)) { Write-Info "$($adapter.Name) - not changed by Moscovium, left alone."; continue }
            $servers = @($previous[$adapter.InterfaceGuid] | Where-Object { $_ })
            if ($servers.Count -gt 0) { Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses $servers -ErrorAction Stop }
            else { Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ResetServerAddresses -ErrorAction Stop }
            Write-Ok "$($adapter.Name) - $(if ($servers.Count) { $servers -join ', ' } else { 'automatic' })"
            $previous.Remove($adapter.InterfaceGuid)
        }
        # An adapter that is unplugged right now keeps its entry.
        if ($previous.Count -eq 0) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue; return }
    }
    else {
        foreach ($adapter in $adapters) {
            if (-not $previous.ContainsKey($adapter.InterfaceGuid)) {
                $previous[$adapter.InterfaceGuid] = @(Get-StaticDns -InterfaceGuid $adapter.InterfaceGuid)
            }
        }
    }

    Initialize-State
    [IO.File]::WriteAllText($path, ($previous | ConvertTo-Json -Depth 3), (New-Object Text.UTF8Encoding $false))
    if ($Id -eq 'restore') { return }

    foreach ($adapter in $adapters) {
        Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses $DnsServers[$Id] -ErrorAction Stop
        Write-Ok "$($adapter.Name) - $($DnsServers[$Id][0])"
    }

    # Windows 11 knows all three providers' HTTPS endpoints; this lets it use them.
    if (Get-Command -Name 'Set-DnsClientDohServerAddress' -ErrorAction SilentlyContinue) {
        try {
            foreach ($server in $DnsServers[$Id]) {
                Set-DnsClientDohServerAddress -ServerAddress $server -AutoUpgrade $true -AllowFallbackToUdp $true -ErrorAction Stop | Out-Null
            }
            Write-Info 'Lookups are encrypted (DNS over HTTPS) where the server answers.'
        }
        catch { Write-Warn "DNS over HTTPS was not turned on: $($_.Exception.Message)" }
    }

    Clear-DnsClientCache -ErrorAction SilentlyContinue
    Write-Info 'Undo with:  -Toolbox dns-restore'
}

function Test-DnsSpeed {
    $servers = [ordered]@{}
    $current = @(Get-DnsAdapter | ForEach-Object { (Get-DnsClientServerAddress -InterfaceIndex $_.ifIndex -AddressFamily IPv4).ServerAddresses }) | Select-Object -First 1
    if ($current) { $servers['current'] = $current }
    foreach ($id in @('cloudflare', 'quad9', 'google')) { $servers[$id] = $DnsServers[$id][0] }

    $names = @('example.com', 'wikipedia.org', 'github.com', 'microsoft.com', 'mozilla.org')
    $results = foreach ($id in $servers.Keys) {
        $times = @(foreach ($name in $names) {
            $watch = [Diagnostics.Stopwatch]::StartNew()
            try {
                Resolve-DnsName -Name $name -Type A -Server $servers[$id] -DnsOnly -NoHostsFile -QuickTimeout -ErrorAction Stop | Out-Null
                $watch.Elapsed.TotalMilliseconds
            }
            catch { Write-Log "DNS test: $id did not resolve $name" 'WARN' }
        } ) | Sort-Object
        $times = @($times)
        [pscustomobject]@{
            Id = $id; Server = $servers[$id]; Answered = $times.Count
            Median = $(if ($times.Count) { $times[[int][Math]::Floor($times.Count / 2)] } else { [double]::MaxValue })
        }
    }

    foreach ($result in @($results | Sort-Object Median)) {
        $speed = if ($result.Answered) { '{0:N0} ms' -f $result.Median } else { 'no answer' }
        Write-Info ('{0,-12} {1,-18} {2}' -f $result.Id, $result.Server, $speed)
    }
    Write-Info 'Differences of a few milliseconds are noise. DNS speed does not change your ping in games.'
}

# -----------------------------------------------------------------------------
# Cleanup
# -----------------------------------------------------------------------------

# Returns the bytes deleted, or that would be. Links are never followed: some of
# these folders are writable by any program, and this may run as administrator.
function Clear-CacheItem {
    param([Parameter(Mandatory)][IO.FileSystemInfo]$Item, [switch]$MeasureOnly, [switch]$KeepRoot)

    if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return [long]0 }

    if ($Item -is [IO.FileInfo]) {
        $size = $Item.Length
        # In use is normal for a cache.
        if (-not $MeasureOnly) { try { $Item.Delete() } catch { return [long]0 } }
        return $size
    }

    $sum = [long]0
    foreach ($child in @(Get-ChildItem -LiteralPath $Item.FullName -Force -ErrorAction SilentlyContinue)) {
        $sum += Clear-CacheItem -Item $child -MeasureOnly:$MeasureOnly
    }
    if (-not $MeasureOnly -and -not $KeepRoot) { try { $Item.Delete() } catch { } }
    return $sum
}

function Get-CleanupItem {
    param([Parameter(Mandatory)][string]$Id)

    $patterns = switch ($Id) {
        'updates' { "$env:SystemRoot\SoftwareDistribution\Download" }
        'shaders' {
            "$env:LOCALAPPDATA\D3DSCache"
            "$env:LOCALAPPDATA\NVIDIA\DXCache"
            "$env:LOCALAPPDATA\NVIDIA\GLCache"
            "$env:LOCALAPPDATA\AMD\DxCache"
            "$env:LOCALAPPDATA\AMD\DxcCache"
        }
        'dumps' {
            "$env:SystemRoot\MEMORY.DMP"
            "$env:SystemRoot\Minidump"
            "$env:LOCALAPPDATA\CrashDumps"
            "$env:ProgramData\Microsoft\Windows\WER\ReportArchive"
            "$env:ProgramData\Microsoft\Windows\WER\ReportQueue"
        }
        'browsers' {
            foreach ($browser in @(
                @('chrome', 'Google\Chrome'), @('msedge', 'Microsoft\Edge'), @('brave', 'BraveSoftware\Brave-Browser')
            )) {
                if (Get-Process -Name $browser[0] -ErrorAction SilentlyContinue) { Write-Warn "$($browser[0]) is running - skipped. Close it first."; continue }
                foreach ($cache in @('Cache', 'Code Cache', 'GPUCache')) { "$env:LOCALAPPDATA\$($browser[1])\User Data\*\$cache" }
            }
            if (Get-Process -Name 'firefox' -ErrorAction SilentlyContinue) { Write-Warn 'firefox is running - skipped. Close it first.' }
            else { "$env:LOCALAPPDATA\Mozilla\Firefox\Profiles\*\cache2" }
        }
    }

    foreach ($pattern in $patterns) { Get-Item -Path $pattern -Force -ErrorAction SilentlyContinue }
}

function Invoke-Cleanup {
    param([Parameter(Mandatory)][string]$Id)

    if ($Id -eq 'components') {
        Write-Info 'Removes old versions of Windows components. Can take several minutes.'
        if (-not (Confirm-Action 'Clean the component store?' -DefaultYes)) { return }
        $code = Invoke-NativeCommand -FilePath 'dism.exe' -Arguments @('/Online', '/Cleanup-Image', '/StartComponentCleanup')
        if ($code -notin @(0, 3010)) { throw "DISM exited with code $code." }
        Write-Ok 'Component store cleaned.'
        return
    }

    $items = @(Get-CleanupItem -Id $Id)
    $total = [long]0
    foreach ($item in $items) {
        $size = Clear-CacheItem -Item $item -MeasureOnly
        $total += $size
        if ($size -gt 0) { Write-Info ('{0,10}  {1}' -f (Format-Bytes $size), $item.FullName) }
    }

    if ($total -eq 0) { Write-Ok 'Nothing to clean.'; return }
    if (-not (Confirm-Action "Permanently delete $(Format-Bytes $total)?")) { Write-Warn 'Skipped.'; return }

    # Windows Update holds its downloads open while it runs.
    $stopped = @()
    if ($Id -eq 'updates') {
        $stopped = @(Get-Service -Name 'wuauserv', 'bits' -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Running' })
        $stopped | Stop-Service -Force -ErrorAction SilentlyContinue
    }
    try {
        $freed = [long]0
        foreach ($item in $items) { $freed += Clear-CacheItem -Item $item -KeepRoot }
        Write-Ok "Freed $(Format-Bytes $freed)."
        if ($freed -lt $total) { Write-Info "$(Format-Bytes ($total - $freed)) was in use or protected, and was left alone." }
    }
    finally { $stopped | Start-Service -ErrorAction SilentlyContinue }
}

# -----------------------------------------------------------------------------
# Removing Windows apps
#
# Only names on this list, so the Store, codecs and system parts cannot be
# removed by a loose wildcard. Only for the current user, which leaves Windows'
# own copy in place to restore from.
# -----------------------------------------------------------------------------

$RemovableApps = [ordered]@{
    'Clipchamp.Clipchamp' = 'Clipchamp'
    'Microsoft.BingNews' = 'News'
    'Microsoft.BingWeather' = 'Weather'
    'Microsoft.Copilot' = 'Copilot'
    'Microsoft.GamingApp' = 'Xbox app'
    'Microsoft.GetHelp' = 'Get Help'
    'Microsoft.Getstarted' = 'Tips'
    'Microsoft.MicrosoftOfficeHub' = 'Microsoft 365'
    'Microsoft.MicrosoftSolitaireCollection' = 'Solitaire'
    'Microsoft.MicrosoftStickyNotes' = 'Sticky Notes'
    'Microsoft.OutlookForWindows' = 'Outlook (new)'
    'Microsoft.People' = 'People'
    'Microsoft.PowerAutomateDesktop' = 'Power Automate'
    'Microsoft.Todos' = 'To Do'
    'Microsoft.Windows.DevHome' = 'Dev Home'
    'Microsoft.WindowsAlarms' = 'Clock'
    'Microsoft.WindowsFeedbackHub' = 'Feedback Hub'
    'Microsoft.WindowsMaps' = 'Maps'
    'Microsoft.WindowsSoundRecorder' = 'Sound Recorder'
    'Microsoft.XboxGamingOverlay' = 'Game Bar'
    'Microsoft.YourPhone' = 'Phone Link'
    'Microsoft.ZuneMusic' = 'Media Player'
    'Microsoft.ZuneVideo' = 'Films & TV'
    'MicrosoftCorporationII.MicrosoftFamily' = 'Family'
    'MicrosoftCorporationII.QuickAssist' = 'Quick Assist'
    'MSTeams' = 'Teams'
}

function Get-RemovableApp {
    foreach ($package in @(Get-AppxPackage -ErrorAction Stop | Where-Object { $RemovableApps.Contains($_.Name) })) {
        [pscustomobject]@{
            Name = $RemovableApps[$package.Name]; Package = $package.Name
            FullName = $package.PackageFullName; Family = $package.PackageFamilyName
        }
    }
}

function Show-RemovableApp {
    Write-SectionHeading 'Windows apps you can remove'
    foreach ($app in @(Get-RemovableApp | Sort-Object Name)) { Write-Info ('{0,-18} {1}' -f $app.Name, $app.Package) }
    Write-Line ''
    Write-Info 'Remove with:  -RemoveApp <names>     bring back with:  -RestoreApp <names>'
}

# Name -> package family, for every app removed here.
function Get-RemovedApp { Get-StateTable -File 'removed-apps.json' }

function Remove-WindowsApp {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Apps)

    if ($Apps.Count -eq 0) { return }
    foreach ($app in $Apps) { Write-Info "$($app.Name)  ($($app.Package))" }
    if ($Ctx.DryRun) { Write-Info "would remove $($Apps.Count) app(s) for this user"; return }
    # In the question itself: the window shows only that, not the lines above.
    $names = @($Apps | ForEach-Object { $_.Name }) -join ', '
    if (-not (Confirm-Action "Remove $names for this user? Data kept inside, such as local notes or recordings, is deleted too.")) { Write-Warn 'Skipped.'; return }

    $removed = Get-RemovedApp
    foreach ($app in $Apps) {
        try {
            $removed[$app.Name] = $app.Family
            Save-StateTable -File 'removed-apps.json' -Table $removed
            Remove-AppxPackage -Package $app.FullName -ErrorAction Stop
            Write-Ok "$($app.Name) removed."
        }
        catch { Write-Err "$($app.Name) - $($_.Exception.Message)" }
    }
}

function Remove-WindowsAppByName {
    param([Parameter(Mandatory)][string[]]$Names)

    $installed = @(Get-RemovableApp)
    $chosen = @(foreach ($name in $Names) {
        $found = @($installed | Where-Object { $_.Name -eq $name -or $_.Package -eq $name })
        if ($found.Count -eq 0) { Write-Err "'$name' is not a removable app on this PC. See -List removable." }
        $found
    })
    Remove-WindowsApp -Apps $chosen
}

function Restore-WindowsApp {
    param([Parameter(Mandatory)][string[]]$Names)

    $removed = Get-RemovedApp
    foreach ($name in $Names) {
        if (-not $removed.ContainsKey($name)) { Write-Err "'$name' was not removed by Moscovium. Known: $(@($removed.Keys | Sort-Object) -join ', ')"; continue }
        if ($Ctx.DryRun) { Write-Info "would restore $name"; continue }
        try {
            Add-AppxPackage -RegisterByFamilyName -MainPackage $removed[$name] -ErrorAction Stop
            Write-Ok "$name restored."
        }
        catch {
            Write-Warn "Windows no longer has a local copy of $name. Opening its Store page instead."
            Start-Process "ms-windows-store://pdp/?PFN=$($removed[$name])"
        }
    }
}
