#Requires -Version 5.1
. (Join-Path $PSScriptRoot 'WindowsPackage.ps1')
$paths = Get-PipitPaths
if (-not [IO.Directory]::Exists($paths.Application)) {
    Write-Output 'Pipit is not installed for this account.'
    return
}
$executable = [IO.Path]::Combine($paths.Application, 'Pipit.exe')
Remove-PipitFiles -Destination $paths.Application
Write-Output 'Removed Pipit. Your meetings, settings, voices and downloaded models are still on this computer.'

# Keep shortcuts and browser registrations belonging to another copy.
if ([IO.File]::Exists($paths.Shortcut)) {
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($paths.Shortcut)
    if ($shortcut.TargetPath -eq $executable -and -not $shortcut.Arguments) {
        [IO.File]::Delete($paths.Shortcut)
    }
}
$startup = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software\Microsoft\Windows\CurrentVersion\Run', $true)
if ($null -ne $startup) {
    try {
        if ($startup.GetValue('Pipit') -eq ('"' + $executable + '" --background')) {
            $startup.DeleteValue('Pipit', $false)
        }
    }
    finally { $startup.Dispose() }
}

foreach ($browser in 'Google\Chrome', 'Chromium', 'Microsoft\Edge', 'Mozilla', 'BraveSoftware\Brave-Browser', 'Vivaldi') {
    $type = if ($browser -eq 'Mozilla') { 'Firefox' } else { 'Chrome' }
    $manifest = [IO.Path]::Combine($paths.Profile, $type, 'com.pipit.sensor.json')
    if (-not [IO.File]::Exists($manifest)) { continue }
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("Software\$browser\NativeMessagingHosts\com.pipit.sensor", $true)
    if ($null -eq $key) { continue }
    try {
        if ($key.GetValue('') -ne $manifest) { continue }
        $hostInfo = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($manifest))
        if ($hostInfo.path -eq $executable) { $key.DeleteValue('', $false) }
    }
    catch { Write-Warning 'Pipit could not verify a browser registration and left it in place.' }
    finally { $key.Dispose() }
}
