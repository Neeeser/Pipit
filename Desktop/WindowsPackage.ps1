# Shared file operations for installation, removal and the isolated staging check.
# Loading this file does not change the user's system.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-PipitPaths {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or
        -not [Environment]::Is64BitOperatingSystem -or [Environment]::OSVersion.Version.Build -lt 22000) {
        throw 'Pipit needs Windows 11 or later.'
    }
    $local = [Environment]::GetFolderPath('LocalApplicationData')
    $programs = [Environment]::GetFolderPath('Programs')
    if (-not $local -or -not $programs) { throw 'Sign in to Windows before installing Pipit.' }
    [PSCustomObject]@{
        Application = [IO.Path]::Combine($local, 'Programs', 'Pipit')
        Shortcut = [IO.Path]::Combine($programs, 'Pipit.lnk')
        Profile = [IO.Path]::Combine($local, 'Pipit', 'Desktop')
    }
}

function Assert-PipitOrdinaryPath([string]$Path) {
    if ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) {
        throw "Pipit found a link at $Path. Choose an ordinary folder."
    }
}

function Get-PipitPackage([string]$Directory, [switch]$Installed) {
    $folder = [IO.Path]::GetFullPath($Directory).TrimEnd([IO.Path]::DirectorySeparatorChar)
    Assert-PipitOrdinaryPath $folder
    $manifest = [IO.Path]::Combine($folder, 'pipit-package.json')
    $marker = [IO.Path]::Combine($folder, '.pipit-installed')
    if (-not [IO.File]::Exists($manifest) -or ($Installed -and -not [IO.File]::Exists($marker))) {
        throw "Pipit could not verify the files in $folder. Move that folder aside before installing."
    }
    Assert-PipitOrdinaryPath $manifest
    $digest = (Get-FileHash -Algorithm SHA256 -LiteralPath $manifest).Hash
    $package = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($manifest))
    if ($package.product -cne 'Pipit' -or $package.schema -ne 1) {
        throw 'This version of Setup cannot read the package. Extract a new copy of the ZIP.'
    }
    if ($Installed) {
        Assert-PipitOrdinaryPath $marker
        if ([IO.File]::ReadAllText($marker) -ne $digest) {
            throw "The installed file list changed. Move $folder aside before installing again."
        }
    }

    # Use only paths found on disk. A manifest entry can never direct a copy
    # or deletion outside this folder.
    $expected = @{}
    foreach ($record in $package.files) {
        if (-not $record.name -or $expected.ContainsKey($record.name) -or $record.sha256 -notmatch '^[0-9a-f]{64}$') {
            throw 'The package file list is damaged. Extract a new copy of the ZIP.'
        }
        $expected[$record.name] = $record.sha256
    }
    foreach ($name in 'Pipit.exe', 'cli/pipit.exe', 'Install.ps1', 'Uninstall.ps1', 'WindowsPackage.ps1') {
        if (-not $expected.ContainsKey($name)) { throw "The package is missing $name. Extract the ZIP again." }
    }
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($folder)
    $folders = [Collections.Generic.Stack[string]]::new()
    $files = [Collections.Generic.List[string]]::new()
    while ($pending.Count) {
        $current = $pending.Pop()
        $folders.Push($current)
        foreach ($item in [IO.Directory]::EnumerateFileSystemEntries($current)) {
            Assert-PipitOrdinaryPath $item
            if ([IO.Directory]::Exists($item)) {
                $pending.Push($item)
                continue
            }
            if ($item -eq $manifest -or ($Installed -and $item -eq $marker)) { continue }
            $relative = $item.Substring($folder.Length + 1)
            $name = $relative.Replace([IO.Path]::DirectorySeparatorChar, '/')
            if (-not $expected.ContainsKey($name)) {
                if ($Installed) { throw "Move the extra file $item out of the program folder and try again." }
                continue
            }
            if ((Get-FileHash -Algorithm SHA256 -LiteralPath $item).Hash -ne $expected[$name]) {
                throw "The file $item changed. Move the old program folder aside and extract the ZIP again."
            }
            $files.Add($relative)
            $expected.Remove($name)
        }
    }
    if ($expected.Count) { throw "The package in $folder is incomplete. Extract the ZIP again." }
    $files.Add('pipit-package.json')
    if ($Installed) { $files.Add('.pipit-installed') }
    [PSCustomObject]@{ Files = $files; Directories = $folders; Digest = $digest }
}

function Assert-PipitClosed([string]$Destination) {
    $app = [IO.Path]::Combine($Destination, 'Pipit.exe')
    $cli = [IO.Path]::Combine($Destination, 'cli', 'pipit.exe')
    foreach ($process in Get-Process -Name Pipit -ErrorAction SilentlyContinue) {
        if ($process.Path -eq $app -or $process.Path -eq $cli) {
            throw 'Quit Pipit from the system tray, finish any Pipit commands and close browsers using the Pipit extension. Then try again.'
        }
    }
}

function Exit-PipitDirectory([string]$Destination) {
    # PowerShell and the process can hold separate working directories.
    # Windows will refuse to remove or replace one that is still in use.
    $separator = [IO.Path]::DirectorySeparatorChar
    $folder = [IO.Path]::GetFullPath($Destination).TrimEnd($separator)
    $parent = [IO.Path]::GetDirectoryName($folder)
    $prefix = $folder + $separator
    $comparison = [StringComparison]::OrdinalIgnoreCase
    if (((Get-Location).ProviderPath + $separator).StartsWith($prefix, $comparison)) {
        Set-Location -LiteralPath $parent
    }
    if (([Environment]::CurrentDirectory + $separator).StartsWith($prefix, $comparison)) {
        [Environment]::CurrentDirectory = $parent
    }
}

function Remove-PipitFiles([string]$Destination) {
    $package = Get-PipitPackage $Destination -Installed
    Assert-PipitClosed $Destination
    Exit-PipitDirectory $Destination
    foreach ($file in $package.Files) {
        [IO.File]::Delete([IO.Path]::Combine($Destination, $file))
    }
    # Delete only the inspected files, followed by empty directories.
    foreach ($directory in $package.Directories) {
        [IO.Directory]::Delete($directory, $false)
    }
}

function Install-PipitFiles([string]$Source, [string]$Destination) {
    if ($Source -eq $Destination) { throw 'Pipit is already installed here. Run Install.ps1 from a new ZIP to update it.' }
    $sourceFiles = Get-PipitPackage $Source
    $updating = [IO.Directory]::Exists($Destination)
    if ($updating) {
        $null = Get-PipitPackage $Destination -Installed
        Assert-PipitClosed $Destination
        Exit-PipitDirectory $Destination
    }
    $parent = [IO.Path]::GetDirectoryName($Destination)
    $null = [IO.Directory]::CreateDirectory($parent)
    Assert-PipitOrdinaryPath $parent
    $id = [Guid]::NewGuid().ToString('N')
    $stage = [IO.Path]::Combine($parent, ".pipit-new-$id")
    $backup = [IO.Path]::Combine($parent, ".pipit-previous-$id")
    $null = [IO.Directory]::CreateDirectory($stage)
    try {
        foreach ($file in $sourceFiles.Files) {
            $target = [IO.Path]::Combine($stage, $file)
            $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
            [IO.File]::Copy([IO.Path]::Combine($Source, $file), $target)
        }
        [IO.File]::WriteAllText([IO.Path]::Combine($stage, '.pipit-installed'), $sourceFiles.Digest)
        $null = Get-PipitPackage $stage -Installed
        if ($updating) { [IO.Directory]::Move($Destination, $backup) }
        try { [IO.Directory]::Move($stage, $Destination) }
        catch {
            if ($updating) { [IO.Directory]::Move($backup, $Destination) }
            throw
        }
        if ($updating) { Remove-PipitFiles $backup }
    }
    finally {
        if ([IO.Directory]::Exists($stage)) { [IO.Directory]::Delete($stage, $true) }
    }
}
