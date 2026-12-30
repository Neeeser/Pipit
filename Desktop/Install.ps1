#Requires -Version 5.1
. (Join-Path $PSScriptRoot 'WindowsPackage.ps1')
$paths = Get-PipitPaths
$executable = [IO.Path]::Combine($paths.Application, 'Pipit.exe')
Install-PipitFiles -Source $PSScriptRoot -Destination $paths.Application
Write-Output "Pipit is installed at $executable"
if ([IO.File]::Exists($paths.Shortcut)) {
    Write-Output 'Kept the existing Start menu shortcut.'
}
else {
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($paths.Shortcut)
    $shortcut.TargetPath = $executable
    $shortcut.WorkingDirectory = $paths.Application
    $shortcut.IconLocation = "$executable,0"
    $shortcut.Save()
    Write-Output 'Open Pipit from your Start menu.'
}
