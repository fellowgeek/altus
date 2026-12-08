param([string]$OutputDirectory = (Join-Path $PSScriptRoot '..\dist'))

$ErrorActionPreference = 'Stop'
$project = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
$target = 'x86_64-pc-windows-msvc'
$stage = Join-Path ([System.IO.Path]::GetTempPath()) ("altus-package-" + [guid]::NewGuid())

Push-Location $project
try {
    $metadata = cargo metadata --locked --no-deps --format-version 1 | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw 'Could not read the Cargo package metadata.' }
    $version = ($metadata.packages | Where-Object name -eq 'altus-sync-windows').version

    cargo build --release --locked --target $target
    if ($LASTEXITCODE -ne 0) { throw 'The Altus Sync release build failed.' }

    New-Item -ItemType Directory -Force $destination, $stage | Out-Null
    $executable = Join-Path $stage 'Altus Sync.exe'
    $license = Join-Path $stage 'LICENSE'
    Copy-Item -LiteralPath (Join-Path $metadata.target_directory "$target\release\altus-sync.exe") -Destination $executable
    Copy-Item -LiteralPath '..\..\LICENSE' -Destination $license
    $archive = Join-Path $destination "altus-sync-windows_${version}_x64.zip"
    Compress-Archive -LiteralPath $executable, $license -DestinationPath $archive -Force
    Get-FileHash -Algorithm SHA256 -LiteralPath $archive
}
finally {
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
    Pop-Location
}
