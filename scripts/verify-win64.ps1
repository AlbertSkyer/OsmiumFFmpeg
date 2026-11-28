[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$PackageDir,

    [switch]$RegenerateMsvcLibs = $true
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$pkgDir = (Resolve-Path $PackageDir).Path
$binDir = Join-Path $pkgDir "bin"
$libDir = Join-Path $pkgDir "lib"
$incDir = Join-Path $pkgDir "include"

$expectedDlls = @(
    @{ Name = "avcodec";    Dll = "avcodec-62.dll";    Def = "avcodec-62.def" },
    @{ Name = "avutil";     Dll = "avutil-60.dll";     Def = "avutil-60.def" },
    @{ Name = "swscale";    Dll = "swscale-9.dll";     Def = "swscale-9.def" },
    @{ Name = "swresample"; Dll = "swresample-6.dll";  Def = "swresample-6.def" }
)

Write-Host "=== Verifying OsmiumFFmpeg package: $pkgDir ==="

foreach ($entry in $expectedDlls) {
    $dllPath = Join-Path $binDir $entry.Dll
    if (-not (Test-Path $dllPath)) {
        throw "Missing required runtime DLL: $dllPath"
    }
    $sizeMb = [Math]::Round((Get-Item $dllPath).Length / 1MB, 2)
    Write-Host "Found $($entry.Dll) ($sizeMb MB)"
}

# Verify required MSVC tools are on PATH (provided by ilammy/msvc-dev-cmd or VS Developer Prompt)
foreach ($tool in @("cl.exe", "lib.exe", "dumpbin.exe")) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        throw "Required MSVC tool '$tool' not found in PATH. Run from a x64 VS Developer environment."
    }
}

# Regenerate MSVC COFF import libraries from FFmpeg's .def files so MSVC /GL + /LTCG links cleanly
if ($RegenerateMsvcLibs) {
    Write-Host ""
    Write-Host ">>> Regenerating MSVC import libraries (.lib) via lib.exe"
    foreach ($entry in $expectedDlls) {
        $defPath = Join-Path $libDir $entry.Def
        if (-not (Test-Path $defPath)) {
            throw "Missing .def file required to generate MSVC import library: $defPath"
        }
        $outLib = Join-Path $libDir "$($entry.Name).lib"
        $outExp = Join-Path $libDir "$($entry.Name).exp"
        & lib.exe /nologo /machine:x64 "/def:$defPath" "/name:$($entry.Dll)" "/out:$outLib"
        if ($LASTEXITCODE -ne 0) {
            throw "lib.exe failed for $($entry.Def)"
        }
        if (Test-Path $outExp) { Remove-Item -Force $outExp }
        Write-Host "Generated $outLib"
    }
}

# Strict PE import whitelist audit via dumpbin /dependents
Write-Host ""
Write-Host ">>> Auditing DLL import tables (dumpbin /dependents)"
$allowedPattern = '^(kernel32|ntdll|user32|gdi32|advapi32|ole32|oleaut32|shell32|shlwapi|bcrypt|bcryptprimitives|cfgmgr32|ws2_32|iphlpapi|rpcrt4|userenv|d3d11|dxgi|mfplat|mfuuid|ucrtbase|msvcrt|avutil-60|swresample-6|api-ms-win-crt-[a-z0-9-]+|api-ms-win-core-[a-z0-9-]+)\.dll$'

foreach ($entry in $expectedDlls) {
    $dllPath = Join-Path $binDir $entry.Dll
    $dumpLines = & dumpbin.exe /nologo /dependents $dllPath
    if ($LASTEXITCODE -ne 0) {
        throw "dumpbin failed for $dllPath"
    }

    $imports = @()
    $inSection = $false
    foreach ($line in $dumpLines) {
        $trim = $line.Trim()
        if ($trim -eq "Image has the following dependencies:") {
            $inSection = $true
            continue
        }
        if ($inSection) {
            if ($trim -eq "Summary") { break }
            if ($trim -match '^[A-Za-z0-9._-]+\.dll$') {
                $imports += $trim
            }
        }
    }

    Write-Host "  $($entry.Dll): $($imports -join ', ')"
    foreach ($dep in $imports) {
        if ($dep.ToLowerInvariant() -notmatch $allowedPattern) {
            throw "Disallowed DLL dependency '$dep' found in $($entry.Dll)!"
        }
    }
}

# Compile and link smoke_test.cpp with real MSVC (/MT /O2 /GL + /LTCG, matching OsmiumEngine.vcxproj)
Write-Host ""
Write-Host ">>> Compiling & linking MSVC smoke test (/MT /O2 /GL /LTCG)"
$testWorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ("osmium-ffmpeg-smoke-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $testWorkDir | Out-Null

try {
    $smokeSrc = Join-Path $repoRoot "tests\smoke_test.cpp"
    $smokeExe = Join-Path $testWorkDir "smoke_test.exe"
    $smokeObj = Join-Path $testWorkDir "smoke_test.obj"

    & cl.exe /nologo /std:c++20 /EHsc /W3 /MT /O2 /GL /utf-8 `
        "/I$incDir" `
        "/Fo:$smokeObj" `
        "/Fe:$smokeExe" `
        $smokeSrc `
        /link /LTCG "/LIBPATH:$libDir" avcodec.lib avutil.lib swscale.lib swresample.lib
    if ($LASTEXITCODE -ne 0) {
        throw "MSVC compilation/linking of smoke_test.cpp failed"
    }

    foreach ($entry in $expectedDlls) {
        Copy-Item -Path (Join-Path $binDir $entry.Dll) -Destination (Join-Path $testWorkDir $entry.Dll) -Force
    }

    # Execute in an isolated PATH containing ONLY Windows system directories (no MSYS2/MinGW!)
    Write-Host ""
    Write-Host ">>> Running smoke_test.exe with clean Windows-only PATH"
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $smokeExe
    $psi.WorkingDirectory = $testWorkDir
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables["PATH"] = "$env:SystemRoot\System32;$env:SystemRoot"

    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $stdout = $proc.StandardOutput.ReadToEnd()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        $proc.WaitForExit()
        $exitCode = $proc.ExitCode
    }
    finally {
        $proc.Dispose()
    }

    if ($stdout) { Write-Host $stdout.TrimEnd() }
    if ($stderr) {
        if ($exitCode -ne 0) {
            Write-Error $stderr.TrimEnd() -ErrorAction Continue
        } else {
            Write-Host $stderr.TrimEnd()
        }
    }

    if ($exitCode -ne 0) {
        throw "smoke_test.exe exited with code $exitCode"
    }
}
finally {
    if (Test-Path $testWorkDir) {
        Remove-Item -Recurse -Force $testWorkDir -ErrorAction SilentlyContinue
    }
}

Write-Host ""
Write-Host "=== Verification SUCCEEDED ==="
