<#
Builds dist\JL-Engine-Setup-<version>.exe from the last commit.
Only committed files go in, so .env, chats and browser logins on this machine never can.

  powershell -ExecutionPolicy Bypass -File packaging\windows\build-installer.ps1 -Version 0.2.0-beta.1

Needs git, Julia, Python 3.12 and Inno Setup 6 (winget install JRSoftware.InnoSetup --scope user).
#>
param(
    [string]$Version = '0.2.0-beta.1',
    [string]$JuliaRoot,
    [string]$PythonRoot,
    [string]$Iscc
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path "$PSScriptRoot\..\..").Path
$dist = "$repo\dist"; $stage = "$dist\stage"
function Step($what) { "[{0:HH:mm:ss}] {1}" -f (Get-Date), $what }
function Check($what) { if ($LASTEXITCODE) { throw "$what failed with exit code $LASTEXITCODE" } }
function Copy-Tree($from, $to, $skip) {
    robocopy $from $to /E /NFL /NDL /NJH /NJS /NP /MT:16 /XD $skip | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "Copying $from failed" }
    $global:LASTEXITCODE = 0
}

if (!$JuliaRoot) { $JuliaRoot = Split-Path (& julia --startup-file=no -e 'print(Sys.BINDIR)') }
if (!$PythonRoot) { $PythonRoot = & python -c 'import sys; print(sys.base_prefix)' }
if (!$Iscc) {
    $Iscc = "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe", "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe" |
        Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (!$Iscc) { throw 'Inno Setup 6 is missing.' }

Step 'Engine files from the last commit'
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Force $stage | Out-Null
Push-Location $repo
git archive --format=tar -o "$dist\app.tar" HEAD; Check 'git archive'
Pop-Location
& "$env:WINDIR\System32\tar.exe" -xf "$dist\app.tar" -C $stage; Check 'Unpacking'; Remove-Item "$dist\app.tar"
foreach ($extra in '.github', '.claude', '.agents', 'web', 'test', 'tests', 'docs\testing', 'packaging', 'Dockerfile', 'DOCKER.md', 'compose.yaml',
                   'requirements.txt', 'requirements.docker.txt', 'install.bat', 'start.bat') {
    if (Test-Path "$stage\$extra") { Remove-Item "$stage\$extra" -Recurse -Force }
}
# The engine runs these two. The other scripts are odd jobs from this machine.
Get-ChildItem "$stage\scripts" | Where-Object { $_.Name -notin 'crush.jl', 'restart_engine.ps1' } | Remove-Item -Recurse -Force
# Nothing in the engine uses the image packages, and they are most of the download.
# Manifest.toml here is the engine's lock file without them.
[IO.File]::WriteAllLines("$stage\Project.toml", @([IO.File]::ReadAllLines("$stage\Project.toml") -notmatch '^(Colors|FileIO|ImageIO|Images)\s*='))
Copy-Item "$PSScriptRoot\Manifest.toml" "$stage\Manifest.toml"

Step 'Julia'
Copy-Tree $JuliaRoot "$stage\runtime" @("$JuliaRoot\include", "$JuliaRoot\share\doc", "$JuliaRoot\share\man")
# Julia's own tests aren't needed, except testhelpers: if a PC ever turns down the shipped
# REPL cache, Julia rebuilds it from FakePTYs.jl in there, and the engine can't load without REPL.
Get-ChildItem "$stage\runtime\share\julia\test" -Force | Where-Object { $_.Name -ne 'testhelpers' } | Remove-Item -Recurse -Force

Step 'Python and its packages'
Copy-Tree $PythonRoot "$stage\python" @("$PythonRoot\Lib\site-packages", "$PythonRoot\Lib\test", "$PythonRoot\Doc", "$PythonRoot\Tools", "$PythonRoot\Scripts", '__pycache__')
$py = "$stage\python\python.exe"
& $py -I -m ensurepip | Out-Null; Check 'ensurepip'
& $py -I -m pip install --quiet --no-warn-script-location --disable-pip-version-check -r "$PSScriptRoot\python-packages.txt"; Check 'pip install'
Remove-Item "$stage\python\Scripts" -Recurse -Force   # their paths point at this machine; use python -m pip

Step 'Julia packages, compiled for any 64-bit PC (the slow part)'
$env:JULIA_DEPOT_PATH = "$stage\depot;"
$env:JULIA_CPU_TARGET = 'generic;sandybridge,-xsaveopt,clone_all;haswell,-rdrnd,base(1);x86-64-v4,-rdrnd,base(1)'
$env:JULIA_CONDAPKG_BACKEND = 'Null'
$env:JULIA_PYTHONCALL_EXE = $py
$env:PYTHONNOUSERSITE = '1'
& "$stage\runtime\bin\julia.exe" --startup-file=no "--project=$stage" -e 'using Pkg; Pkg.instantiate(); using JLEngine; println(\"engine loads\")'; Check 'Julia packages'
# These two remember the folder they were compiled in, so they must never ship compiled.
# The installer compiles them again on the person's own PC.
function Remove-TiedCaches($root) { Get-ChildItem "$root\depot\compiled\*" -Directory | Get-ChildItem -Directory |
    Where-Object { $_.Name -in 'JLEngine', 'PythonCall' } | Remove-Item -Recurse -Force }
Remove-TiedCaches $stage
Get-ChildItem "$stage\depot\packages\*\*" -Directory | Get-ChildItem -Directory -Force |
    Where-Object { $_.Name -in 'docs', '.github', 'benchmark', 'benchmarks' } | Remove-Item -Recurse -Force
foreach ($junk in 'registries', 'logs', 'clones') { if (Test-Path "$stage\depot\$junk") { Remove-Item "$stage\depot\$junk" -Recurse -Force } }

Step 'JL Engine.exe'
$csc = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
& $csc /nologo /target:winexe /platform:x64 /optimize+ "/win32icon:$PSScriptRoot\jl-engine.ico" "/out:$stage\JL Engine.exe" `
    /r:System.dll /r:System.Drawing.dll /r:System.Windows.Forms.dll "$PSScriptRoot\Launcher.cs"; Check 'Launcher'

Step 'Does it still work when this build folder is gone?'
$moved = "$dist\moved check"
if (Test-Path $moved) { Remove-Item $moved -Recurse -Force }
Move-Item $stage $moved
$try = Start-Process "$moved\JL Engine.exe" -ArgumentList '--prepare' -Wait -PassThru
if ($try.ExitCode) { Get-Content "$env:LOCALAPPDATA\JL Engine\prepare.log" -TotalCount 12; throw 'It only works in the folder it was built in.' }
Remove-TiedCaches $moved
Move-Item $moved $stage

Step 'Installer'
$n = [regex]::Matches($Version, '\d+') | ForEach-Object Value
$fileVersion = (@($n) + 0, 0, 0, 0)[0..3] -join '.'
# A virus scanner can still have the new file open when Inno Setup goes to finish it, so give it another go.
foreach ($try in 1..3) {
    & $Iscc /Qp "/DAppVersion=$Version" "/DFileVersion=$fileVersion" "$PSScriptRoot\JL-Engine.iss"
    if (!$LASTEXITCODE) { break }
    Start-Sleep 5
}
Check 'Inno Setup'
$out = Get-Item "$dist\JL-Engine-Setup-$Version.exe"
Step ("DONE {0} ({1:N0} MB)" -f $out.FullName, ($out.Length / 1MB))
