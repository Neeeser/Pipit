#Requires -Version 5.1
# Pass an extracted package. Only a fresh test folder is modified. The desktop
# app, shortcuts, browser registrations, login settings and real archive stay closed.
param([Parameter(Mandatory = $true)][string]$Package)

$source = (Resolve-Path -LiteralPath $Package).ProviderPath
. (Join-Path $source 'WindowsPackage.ps1')
$root = [IO.Path]::Combine($PSScriptRoot, ".package-test-$([Guid]::NewGuid().ToString('N'))")
$target = [IO.Path]::Combine($root, 'Programs', 'Pipit')
$profile = [IO.Path]::Combine($root, 'Pipit', 'Desktop')
$archive = [IO.Path]::Combine($root, 'meeting files', 'Meetings')
$settings = [IO.Path]::Combine($profile, 'settings.json')
$existing = [IO.Path]::Combine($root, 'other tool', 'pipit.exe')
$priorPath = $env:PATH
function Assert-PipitRefusal([scriptblock]$Operation) {
    try { & $Operation }
    catch { return }
    throw 'An unsafe update or removal was accepted.'
}

$null = [IO.Directory]::CreateDirectory($root)
try {
    foreach ($folder in $target, $profile, $archive, ([IO.Path]::GetDirectoryName($existing))) {
        $null = [IO.Directory]::CreateDirectory($folder)
    }
    [IO.File]::WriteAllText($existing, 'existing CLI')
    [IO.File]::WriteAllText($settings, '{"setupComplete":true}')
    $foreign = [IO.Path]::Combine($target, 'unrelated.txt')
    [IO.File]::WriteAllText($foreign, 'preserve')
    Assert-PipitRefusal { Install-PipitFiles -Source $source -Destination $target }
    Assert-PipitRefusal { Remove-PipitFiles -Destination $target }
    if ([IO.File]::ReadAllText($foreign) -ne 'preserve') { throw 'A foreign folder changed.' }
    [IO.File]::Delete($foreign)
    [IO.Directory]::Delete($target)

    Install-PipitFiles -Source $source -Destination $target
    $cli = [IO.Path]::Combine($target, 'cli', 'pipit.exe')
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        $report = & $cli root --root $archive --json | Out-String | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0 -or $report.root -ne $archive) { throw 'The CLI read another archive.' }
        $list = & $cli meetings list --root $archive --json | Out-String | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0 -or $list.schemaVersion -ne 1 -or $list.meetings.Count -ne 0) {
            throw 'The CLI could not list the empty test archive.'
        }
        Write-Output 'The packaged Windows CLI opened only the test archive.'
    }
    Install-PipitFiles -Source $source -Destination $target
    [IO.File]::WriteAllText($foreign, 'extra data')
    Assert-PipitRefusal { Remove-PipitFiles -Destination $target }
    if ([IO.File]::ReadAllText($foreign) -ne 'extra data') { throw 'An extra file was deleted.' }
    [IO.File]::Delete($foreign)
    $original = [IO.File]::ReadAllBytes($cli)
    [IO.File]::WriteAllText($cli, 'changed')
    Assert-PipitRefusal { Remove-PipitFiles -Destination $target }
    [IO.File]::WriteAllBytes($cli, $original)
    # Opening a shell from Explorer inside the installation can leave Windows
    # holding a directory handle even after Set-Location changes the prompt.
    $originalShell = Get-Location
    $originalDirectory = [Environment]::CurrentDirectory
    try {
        Set-Location -LiteralPath $target
        [Environment]::CurrentDirectory = [IO.Path]::GetDirectoryName($cli)
        Remove-PipitFiles -Destination $target
        $parent = [IO.Path]::GetDirectoryName($target)
        if ((Get-Location).ProviderPath -ne $parent -or [Environment]::CurrentDirectory -ne $parent) {
            throw 'The uninstaller left the shell or process in a removed folder.'
        }
    }
    finally {
        [Environment]::CurrentDirectory = $originalDirectory
        Set-Location -LiteralPath $originalShell.Path
    }
    if ([IO.Directory]::Exists($target) -or [IO.File]::ReadAllText($settings) -ne '{"setupComplete":true}' -or
        [IO.File]::ReadAllText($existing) -ne 'existing CLI' -or $priorPath -cne $env:PATH) {
        throw 'The staging check changed a setting or left the app installed.'
    }
    Write-Output 'Staging, update, safe removal and file ownership checks passed in an isolated folder.'
}
finally {
    [IO.Directory]::Delete($root, $true)
}
