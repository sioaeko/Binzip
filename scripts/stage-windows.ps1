# Builds Binzip for Windows (C# engine, WinUI 3 app, CLI) and stages the files the installer
# needs into dist\windows:
#   Binzip.exe and its self-contained .NET / Windows App SDK runtime, Assets\ (icons),
#   cli\binzip.exe (single-file CLI), LICENSE.txt and THIRD_PARTY_NOTICES.md.
# Usage (from the repository root; needs the .NET 8 SDK or newer):
#   powershell -ExecutionPolicy Bypass -File scripts\stage-windows.ps1
# -NativeCli produces a native executable with the Visual C++ build tools.
# -SkipTests skips the engine tests, -Runtime win-arm64 builds for ARM64.
param([switch]$SkipTests, [ValidateSet("win-x64", "win-arm64")][string]$Runtime = "win-x64",
      [switch]$NativeCli, [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_-]*$')][string]$StageName = "windows")
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$src = Join-Path $root "Apps\Windows\src"
$out = Join-Path (Join-Path $root "dist") $StageName
$platform = if ($Runtime -eq "win-arm64") { "ARM64" } else { "x64" }

function Invoke-Dotnet {
  & dotnet @args
  if ($LASTEXITCODE -ne 0) { throw "dotnet $args failed (exit $LASTEXITCODE)" }
}

# Start from an empty folder so nothing from an earlier build ends up in the installer.
if (Test-Path -LiteralPath $out) {
  if ($StageName -ne "windows") { throw "Stage already exists: $out" }
  $stage = Get-Item -LiteralPath $out -Force
  if (!$stage.PSIsContainer -or ($stage.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
      $stage.FullName -ne [IO.Path]::GetFullPath((Join-Path $root "dist\windows"))) {
    throw "Unexpected staging directory: $out"
  }
  Remove-Item -LiteralPath $stage.FullName -Recurse -Force
}
New-Item -ItemType Directory -Force -Path (Join-Path $out "cli") | Out-Null

if (!$SkipTests) {
  Write-Host "==> Engine tests"
  Invoke-Dotnet test (Join-Path $root "Apps\Windows\tests\Binzip.Engine.Tests\Binzip.Engine.Tests.csproj") -c Release --nologo
}

Write-Host "==> App ($Runtime)"
# Quote MSBuild properties so PowerShell 7 passes each through the wrapper as one argument.
Invoke-Dotnet publish (Join-Path $src "Binzip.App\Binzip.App.csproj") -c Release -r $Runtime "-p:Platform=$platform" `
  --self-contained true -o $out --nologo

Write-Host "==> CLI ($Runtime)"
if ($NativeCli) {
  $cliFlags = @("-p:PublishAot=true", "-p:IlcOptimizationPreference=Speed")
} else {
  $cliFlags = @("-p:PublishSingleFile=true", "-p:IncludeNativeLibrariesForSelfExtract=true", "-p:EnableCompressionInSingleFile=true")
}
Invoke-Dotnet publish (Join-Path $src "Binzip.Cli\Binzip.Cli.csproj") -c Release -r $Runtime --self-contained true `
  @cliFlags `
  "-p:DebugType=none" -o (Join-Path $out "cli") --nologo

Get-ChildItem $out -Recurse -Filter *.pdb | Remove-Item -Force
Copy-Item (Join-Path $root "LICENSE") (Join-Path $out "LICENSE.txt") -Force
Copy-Item (Join-Path $root "THIRD_PARTY_NOTICES.md") $out -Force
Write-Host "Staged into $out"
