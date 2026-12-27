# =============================================================================
# Tweak values that are not plain registry values.
#
# A tweak's "registry" list may also hold these types. They snapshot, compare
# and restore through the same three functions as registry values, so apply,
# revert and status need no special cases:
#
#   Service       path = service name       value = sc.exe start type
#   Task          path = full task path     value = Enabled | Disabled
#   PowerSetting  path = subgroup\setting   value = index, for the active plan
#   PowerPlan     path = ActivePowerPlan    value = plan GUID
#   Hibernation   path = Hibernation        value = on | off
#   DirectX       path = value name         value = one key of a packed string
#   GpuInterrupt  path = Gpu                value = 1 for MSI, 0 for line-based
#
# A snapshot's "scheme" pins what was changed when the path alone does not: the
# power plan, or the graphics card.
# =============================================================================

# Our own copy of the hidden Ultimate Performance plan. A fixed GUID, so
# applying twice does not leave two copies.
$UltimatePlanTemplate = 'e9a42b02-d5df-448d-aa00-03f14749eb61'
$UltimatePlanCopy     = 'd05c0b1e-7a11-4e5f-9c0d-4d6f73636f76'
$DirectXKey           = 'HKEY_CURRENT_USER\Software\Microsoft\DirectX\UserGpuPreferences'

function Test-SystemValueType {
    param([AllowNull()][string]$Type)
    return $Type -in @('Service', 'Task', 'PowerSetting', 'PowerPlan', 'Hibernation', 'DirectX', 'GpuInterrupt')
}

function Invoke-SystemTool {
    param([Parameter(Mandatory)][string]$Tool, [Parameter(Mandatory)][string[]]$Arguments)

    $output = & $Tool @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Tool $($Arguments -join ' ') exited with code $LASTEXITCODE." }
    return $output
}

function Get-ScheduledTaskObject {
    param([Parameter(Mandatory)][string]$Path)

    # The COM API: Get-ScheduledTask takes long enough per task to stall the list.
    $service = New-Object -ComObject 'Schedule.Service'
    $service.Connect()
    try { return $service.GetFolder((Split-Path -Parent $Path)).GetTask((Split-Path -Leaf $Path)) }
    catch { return $null }
}

# "A=1;B=0;" as an ordered table.
function Get-DirectXSetting {
    param([Parameter(Mandatory)][string]$ValueName)

    $settings = [ordered]@{}
    $raw = Get-RegistryValueSnapshot -Path $DirectXKey -Name $ValueName
    foreach ($pair in ([string]$raw.value -split ';')) {
        $name, $value = $pair -split '=', 2
        if ($name) { $settings[$name] = $value }
    }
    return $settings
}

function Save-DirectXSetting {
    param([Parameter(Mandatory)][string]$ValueName, [Parameter(Mandatory)]$Settings)

    if ($Settings.Count -eq 0) { Remove-RegistryValue -Path $DirectXKey -Name $ValueName; return }
    $packed = -join @($Settings.Keys | ForEach-Object { "$_=$($Settings[$_]);" })
    Set-RegistryValue -Path $DirectXKey -Name $ValueName -Type 'String' -Value $packed
}

function Get-GpuInterruptPath {
    param([Parameter(Mandatory)][string]$DeviceId)
    "HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Enum\$DeviceId\Device Parameters\Interrupt Management\MessageSignaledInterruptProperties"
}

# $null means this PC has no such service, task or setting.
function Get-TweakValueSnapshot {
    param([Parameter(Mandatory)]$Item)

    if (-not (Test-SystemValueType $Item.type)) {
        return (Get-RegistryValueSnapshot -Path $Item.path -Name $Item.name)
    }

    $current = $null
    $scheme = $null

    switch ($Item.type) {
        'Service' {
            $key = "HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services\$($Item.path)"
            $start = Get-RegistryValueSnapshot -Path $key -Name 'Start'
            if ($start.existed) {
                $delayed = Get-RegistryValueSnapshot -Path $key -Name 'DelayedAutostart'
                $current = switch ([int]$start.value) {
                    2 { if ($delayed.existed -and $delayed.value -eq 1) { 'delayed-auto' } else { 'auto' } }
                    3 { 'demand' }
                    4 { 'disabled' }
                }
            }
        }
        'Task' {
            $task = Get-ScheduledTaskObject -Path $Item.path
            if ($task) { $current = if ($task.Enabled) { 'Enabled' } else { 'Disabled' } }
        }
        'PowerSetting' {
            # The plan is recorded: reverting has to reach the one that was
            # changed, whichever is active by then.
            $scheme = Get-ActivePowerScheme
            if ($scheme) {
                $output = & powercfg.exe /qh $scheme @($Item.path -split '\\') 2>$null
                # The text is localised; the last two hex numbers are always the
                # plugged-in and battery values.
                $hex = @([regex]::Matches(($output -join "`n"), '0x[0-9a-fA-F]{8}') | ForEach-Object { $_.Value })
                if ($LASTEXITCODE -eq 0 -and $hex.Count -ge 2) {
                    $current = [Convert]::ToInt32($(if ($Item.name -eq 'AC') { $hex[-2] } else { $hex[-1] }), 16)
                }
            }
        }
        'PowerPlan' { $current = Get-ActivePowerScheme }
        'GpuInterrupt' {
            # shortcut: one card, the gaming one if there is a choice. Loop over
            # them when someone has two.
            $gpu = @(Get-GraphicsAdapter | Where-Object { $_.DeviceId -like 'PCI\*' } |
                Sort-Object { $_.Name -notmatch $GamingGpuPattern }) | Select-Object -First 1
            if ($gpu) {
                # Only where the driver put the value there. Forcing MSI on a
                # card without it can leave the PC with no display.
                $msi = Get-RegistryValueSnapshot -Path (Get-GpuInterruptPath $gpu.DeviceId) -Name $Item.name
                if ($msi.existed) { $current = [int]$msi.value; $scheme = $gpu.DeviceId }
            }
        }
        'Hibernation' {
            $state = Get-RegistryValueSnapshot -Path 'HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\Power' -Name 'HibernateEnabled'
            if ($state.existed) { $current = if ($state.value) { 'on' } else { 'off' } }
        }
        'DirectX' {
            $settings = Get-DirectXSetting -ValueName $Item.path
            $exists = $settings.Contains($Item.name)
            return [pscustomobject]@{
                path = $Item.path; name = $Item.name; keyExisted = $true; existed = $exists
                type = 'DirectX'; value = $(if ($exists) { $settings[$Item.name] }); scheme = $null
            }
        }
    }

    if ($null -eq $current) { return $null }

    [pscustomobject]@{
        path = $Item.path; name = $Item.name; keyExisted = $true; existed = $true
        type = $Item.type; value = $current; scheme = $scheme
    }
}

# Takes a catalog item or a snapshot; both carry path, name, type and value.
function Set-TweakValue {
    param([Parameter(Mandatory)]$Item)

    switch ($Item.type) {
        'Service' { Invoke-SystemTool 'sc.exe' @('config', $Item.path, 'start=', $Item.value) | Out-Null }
        'Task' {
            $task = Get-ScheduledTaskObject -Path $Item.path
            if (-not $task) { throw "Scheduled task '$($Item.path)' was not found." }
            $task.Enabled = ($Item.value -eq 'Enabled')
        }
        'PowerSetting' {
            $active = Get-ActivePowerScheme
            $scheme = Get-SnapshotScheme $Item
            if (-not $scheme) { $scheme = $active }
            $verb = if ($Item.name -eq 'AC') { '/setacvalueindex' } else { '/setdcvalueindex' }
            Invoke-SystemTool 'powercfg.exe' (@($verb, $scheme) + @($Item.path -split '\\') + @([string]$Item.value)) | Out-Null
            # A changed value is only picked up when its plan is activated.
            if ($scheme -eq $active) { Invoke-SystemTool 'powercfg.exe' @('/setactive', $scheme) | Out-Null }
        }
        'PowerPlan' {
            if ($Item.value -eq $UltimatePlanCopy -and
                -not ((Invoke-SystemTool 'powercfg.exe' @('/list')) -match $UltimatePlanCopy)) {
                Invoke-SystemTool 'powercfg.exe' @('/duplicatescheme', $UltimatePlanTemplate, $UltimatePlanCopy) | Out-Null
            }
            Invoke-SystemTool 'powercfg.exe' @('/setactive', $Item.value) | Out-Null
        }
        'GpuInterrupt' {
            $gpu = Get-SnapshotScheme $Item
            if (-not $gpu) { $gpu = (Get-TweakValueSnapshot -Item $Item).scheme }
            $path = Get-GpuInterruptPath $gpu
            if (-not (Get-RegistryValueSnapshot -Path $path -Name $Item.name).existed) { throw 'That graphics card is no longer in this PC.' }
            Set-RegistryValue -Path $path -Name $Item.name -Type 'DWord' -Value $Item.value
        }
        'Hibernation' { Invoke-SystemTool 'powercfg.exe' @('/hibernate', $Item.value) | Out-Null }
        'DirectX' {
            $settings = Get-DirectXSetting -ValueName $Item.path
            $settings[$Item.name] = $Item.value
            Save-DirectXSetting -ValueName $Item.path -Settings $settings
        }
        default { Set-RegistryValue -Path $Item.path -Name $Item.name -Type $Item.type -Value $Item.value }
    }
}

function Remove-TweakValue {
    param([Parameter(Mandatory)]$Item)

    if ($Item.type -ne 'DirectX') { Remove-RegistryValue -Path $Item.path -Name $Item.name; return }

    $settings = Get-DirectXSetting -ValueName $Item.path
    $settings.Remove($Item.name)
    Save-DirectXSetting -ValueName $Item.path -Settings $settings
}

# Snapshots written before power settings existed have no scheme property.
function Get-SnapshotScheme {
    param([Parameter(Mandatory)]$Item)
    if ($Item.PSObject.Properties['scheme']) { return [string]$Item.scheme }
    return ''
}
