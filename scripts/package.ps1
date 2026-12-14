param([switch]$SkipBuild, [string]$Binary)
$ErrorActionPreference = 'Stop'
$ayaRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
Set-Location -LiteralPath $ayaRoot
. (Join-Path $PSScriptRoot 'toolchain.ps1')
Initialize-AyaEncoding
$ayaTools = Get-AyaToolchain
if (-not $SkipBuild) { & (Join-Path $PSScriptRoot 'build.ps1') -Release -Tests }
$ayaRuntime = & (Join-Path $PSScriptRoot 'prepare-release-runtime.ps1') -Root $ayaRoot
$ayaBinarySource = if ($Binary) { [System.IO.Path]::GetFullPath($Binary) } else { Join-Path $ayaRoot '.work\release-bin\aya.exe' }
$ayaBinaryDirectory = Split-Path $ayaBinarySource -Parent
$ayaBinaries = [ordered]@{'aya.exe'=$ayaBinarySource;'aya-score.exe'=(Join-Path $ayaBinaryDirectory 'aya-score.exe')}
$ayaPackageVersion = [regex]::Match(
  (Get-Content -LiteralPath (Join-Path $ayaRoot 'aya.cabal') -Raw -Encoding UTF8),
  '(?m)^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\s*$').Groups[1].Value
if (-not $ayaPackageVersion) { throw 'Aya Cabal version could not be read.' }
$ayaGmpSource = Join-Path $ayaBinaryDirectory 'libgmp-10.dll'
if (-not (Test-Path -LiteralPath $ayaGmpSource)) { throw 'Use a -Release build; replaceable GMP DLL is missing beside the executable.' }
if ((Get-FileHash -LiteralPath $ayaGmpSource -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $ayaRuntime.Dll -Algorithm SHA256).Hash) {
  throw 'Release GMP DLL differs from the pinned corresponding-source runtime.'
}
$ayaAudits = @{}
foreach ($ayaName in $ayaBinaries.Keys) {
  if (-not (Test-Path -LiteralPath $ayaBinaries[$ayaName] -PathType Leaf)) { throw "Release executable $ayaName is missing. Build both executables with -Release." }
  $ayaAuditText = & python (Join-Path $PSScriptRoot 'audit-pe.py') $ayaBinaries[$ayaName] --nm $ayaTools.Nm
  if ($LASTEXITCODE -ne 0) { throw "$ayaName did not pass replaceable-GMP auditing." }
  $ayaAudits[$ayaName] = ($ayaAuditText -join "`n") | ConvertFrom-Json
}
$ayaScoreVersion = & ($ayaBinaries['aya-score.exe']) --version
if ($LASTEXITCODE -ne 0 -or $ayaScoreVersion -cne $ayaPackageVersion) {
  throw 'The score executable must be rebuilt for the current Aya version.'
}
$ayaStage = Join-Path $ayaRoot 'dist\Aya'
if ((Test-Path -LiteralPath (Join-Path $ayaStage '.work')) -or (Test-Path -LiteralPath (Join-Path $ayaStage 'node_modules'))) {
  throw 'Distribution folder contains runtime state. Use a fresh dist/Aya directory.'
}
if (Test-Path -LiteralPath $ayaStage) {
  $ayaResolved = (Resolve-Path -LiteralPath $ayaStage).ProviderPath
  $ayaExpected = [System.IO.Path]::GetFullPath((Join-Path $ayaRoot 'dist\Aya'))
  if ($ayaResolved -ne $ayaExpected -or -not $ayaResolved.StartsWith($ayaRoot+[System.IO.Path]::DirectorySeparatorChar)) {
    throw 'Distribution cleanup target is outside this project.'
  }
  if ((Get-Item -LiteralPath $ayaStage).Attributes -band [System.IO.FileAttributes]::ReparsePoint) { throw 'Refusing to clean a linked distribution folder.' }
  Remove-Item -LiteralPath $ayaResolved -Recurse -Force
}
New-Item -ItemType Directory -Path $ayaStage -Force | Out-Null
foreach ($ayaFolder in @('web','examples','scripts','docs','docs\releases','licenses','third-party\sources')) { New-Item -ItemType Directory -Path (Join-Path $ayaStage $ayaFolder) -Force | Out-Null }
foreach ($ayaName in $ayaBinaries.Keys) { Copy-Item -LiteralPath $ayaBinaries[$ayaName] -Destination (Join-Path $ayaStage $ayaName) -Force }
Copy-Item -LiteralPath $ayaGmpSource -Destination $ayaStage -Force
foreach ($ayaName in @('Launch.cmd','Close.cmd','README.md','README.ja.md','LICENSE','THIRD-PARTY.md')) { Copy-Item -LiteralPath (Join-Path $ayaRoot $ayaName) -Destination $ayaStage -Force }
foreach ($ayaFolder in @('web','examples')) { Get-ChildItem -LiteralPath (Join-Path $ayaRoot $ayaFolder) -File -Recurse | Where-Object { $ayaFolder -ne 'examples' -or $_.Extension -eq '.json' } | ForEach-Object {
  $ayaRelative = $_.FullName.Substring((Join-Path $ayaRoot $ayaFolder).Length + 1)
  $ayaTarget = Join-Path (Join-Path $ayaStage $ayaFolder) $ayaRelative
  New-Item -ItemType Directory -Path (Split-Path $ayaTarget -Parent) -Force | Out-Null
  Copy-Item -LiteralPath $_.FullName -Destination $ayaTarget -Force
} }
foreach ($ayaName in @('launch.ps1','stop.ps1')) { Copy-Item -LiteralPath (Join-Path $PSScriptRoot $ayaName) -Destination (Join-Path $ayaStage 'scripts') -Force }
Get-ChildItem -LiteralPath (Join-Path $ayaRoot 'docs') -File -Filter '*.md' |
  Where-Object { $_.Name -ne 'PRODUCT.md' } |
  Copy-Item -Destination (Join-Path $ayaStage 'docs') -Force
Copy-Item -LiteralPath (Join-Path $ayaRoot "docs\releases\v$ayaPackageVersion.md") -Destination (Join-Path $ayaStage 'docs\releases') -Force
foreach ($ayaName in @('runtime-lock.json','GMP-REPLACEMENT.md')) { Copy-Item -LiteralPath (Join-Path $ayaRoot ('third-party\'+$ayaName)) -Destination (Join-Path $ayaStage 'third-party') -Force }
Copy-Item -LiteralPath $ayaRuntime.Source -Destination (Join-Path $ayaStage 'third-party\sources') -Force
$ayaPending = [System.Collections.Generic.Queue[string]]::new()
$ayaSeen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
foreach ($ayaName in $ayaBinaries.Keys) { $ayaPending.Enqueue((Join-Path $ayaStage $ayaName)) }
while ($ayaPending.Count -gt 0) {
  $ayaFile = $ayaPending.Dequeue()
  $ayaImports = & $ayaTools.Inspector --coff-imports $ayaFile
  if ($LASTEXITCODE -ne 0) { throw ('Could not inspect runtime imports: '+$ayaFile) }
  foreach ($ayaLine in $ayaImports) {
    if ($ayaLine -match '^\s+Name: (.+\.dll)$') {
      $ayaDll = $Matches[1]
      if (-not $ayaSeen.Add($ayaDll)) { continue }
      if ((Test-Path -LiteralPath (Join-Path $env:SystemRoot ('System32\' + $ayaDll))) -or $ayaDll -like 'api-ms-win-*' -or $ayaDll -like 'ext-ms-*') { continue }
      $ayaSource = @((Join-Path $ayaBinaryDirectory $ayaDll),(Join-Path $ayaTools.MingwBin $ayaDll),(Join-Path $ayaTools.GhcRoot ('bin\' + $ayaDll))) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
      if (-not $ayaSource) { throw ('Missing runtime DLL: ' + $ayaDll) }
      $ayaTarget = Join-Path $ayaStage $ayaDll
      Copy-Item -LiteralPath $ayaSource -Destination $ayaTarget -Force
      $ayaPending.Enqueue($ayaTarget)
    }
  }
}
& python (Join-Path $PSScriptRoot 'package-licenses.py') (Join-Path $ayaStage 'licenses') --plan (Join-Path $ayaRoot '.work\release-build\cache\plan.json') --cache $ayaTools.Cache --ghc-libdir $ayaTools.GhcLibDir
if ($LASTEXITCODE -ne 0) { throw 'Could not collect dependency notices.' }
$clapNotices = Join-Path $ayaStage 'plugins\vendor\clap'
New-Item -ItemType Directory -Path $clapNotices -Force | Out-Null
foreach ($notice in @('LICENSE','NOTICE.md')) {
  Copy-Item -LiteralPath (Join-Path $ayaRoot "plugins\vendor\clap\$notice") -Destination $clapNotices
}
$ayaCommit = 'source-archive'
$ayaSourceModified = $null
if (Get-Command git -ErrorAction SilentlyContinue) {
  $ayaGitRoot = & git rev-parse --show-toplevel 2>$null
  if ($LASTEXITCODE -eq 0 -and [System.IO.Path]::GetFullPath(([string]$ayaGitRoot).Trim()) -eq $ayaRoot) {
    $ayaCommit = & git rev-parse HEAD 2>$null
    if ($LASTEXITCODE -ne 0) { $ayaCommit = 'uncommitted' }
    $ayaChanges = & git --no-optional-locks status --porcelain 2>$null
    if ($LASTEXITCODE -eq 0) { $ayaSourceModified = [bool]$ayaChanges }
  }
}
$ayaAudit = $ayaAudits['aya.exe']
$ayaBuildInfo = [ordered]@{version=$ayaPackageVersion;packageVersion=$ayaPackageVersion;source='https://github.com/M-simplifier/aya-daw';commit=([string]$ayaCommit).Trim();sourceModified=$ayaSourceModified;compiler=(& $ayaTools.Ghc --numeric-version).Trim();binaryAudit=$ayaAudit;scoreBinaryAudit=$ayaAudits['aya-score.exe'];gmp=$ayaRuntime.Lock.gmp}
[System.IO.File]::WriteAllText((Join-Path $ayaStage 'BUILD-INFO.json'),($ayaBuildInfo | ConvertTo-Json -Depth 8),[System.Text.UTF8Encoding]::new($false))
$ayaPackagedScore = Join-Path $ayaStage 'aya-score.exe'
$ayaDemoScore = Join-Path $ayaStage 'examples\synth-patches.score.json'
$ayaDemoProject = Join-Path $ayaStage 'examples\fold-and-bronze.aya'
$ayaDemoWave = Join-Path $ayaStage 'examples\Fold-and-Bronze.wav'
$ayaDemoBuild = & $ayaPackagedScore build $ayaDemoScore $ayaDemoProject
if ($LASTEXITCODE -ne 0) { throw "Could not build the synth example: $ayaDemoBuild" }
$ayaDemoResult = & $ayaPackagedScore render $ayaDemoProject $ayaDemoWave
if ($LASTEXITCODE -ne 0) { throw "Could not render the synth example: $ayaDemoResult" }
$ayaDemoReport = $ayaDemoResult | ConvertFrom-Json
if ($ayaDemoReport.clippedSamples -ne 0 -or $ayaDemoReport.peak -le 0) { throw 'The example render clipped or was silent.' }
$scoreExamples = Join-Path $ayaStage 'examples'
$straight = Join-Path $scoreExamples 'straight.aya'
$orbit = Join-Path $scoreExamples 'orbit.aya'
& $ayaPackagedScore build (Join-Path $scoreExamples 'orbit.score.json') $straight
if ($LASTEXITCODE -ne 0) { throw 'Could not build the two-piano score.' }
& $ayaPackagedScore weave $straight (Join-Path $scoreExamples 'orbit.weave.json') $orbit
if ($LASTEXITCODE -ne 0) { throw 'Could not apply the two piano clocks.' }
& $ayaPackagedScore build (Join-Path $scoreExamples 'growl.score.json') (Join-Path $scoreExamples 'growl.aya')
if ($LASTEXITCODE -ne 0) { throw 'Could not build the Fracture example.' }
$aurora = Join-Path $ayaStage 'examples\aurora.aya'
$ayaReleaseWave = Join-Path $ayaRoot 'dist\aurora.wav'
$ayaReleaseProject = Join-Path $ayaRoot 'dist\aurora.aya'
& $ayaPackagedScore build (Join-Path $ayaStage 'examples\aurora.score.json') $aurora
if ($LASTEXITCODE -ne 0) { throw 'Could not compile Aurora.' }
$auroraResult = & $ayaPackagedScore render $aurora $ayaReleaseWave
if ($LASTEXITCODE -ne 0) { throw 'Could not render Aurora.' }
$auroraReport = $auroraResult | ConvertFrom-Json
if ($auroraReport.clippedSamples -ne 0 -or $auroraReport.peak -le 0) { throw 'Aurora clipped or was silent.' }
Copy-Item -LiteralPath $aurora -Destination $ayaReleaseProject -Force
$prismProject = Join-Path $scoreExamples 'prism.aya'
$prismRequest = Join-Path $scoreExamples 'prism.loop.json'
$prismMixes = Join-Path $scoreExamples 'prism-mixes'
& $ayaPackagedScore build (Join-Path $scoreExamples 'prism.score.json') $prismProject
if ($LASTEXITCODE -ne 0) { throw 'Could not build Prism.' }
$prismPlan = & $ayaPackagedScore loop $prismProject $prismRequest | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) { throw 'Could not plan the Prism loop.' }
$prism = & $ayaPackagedScore loop $prismProject $prismRequest $prismMixes | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or $prism.lengthFrames -ne 768000 -or $prism.files.Count -ne 3) {
  throw 'Expected three 16-second Prism mixes.'
}
$delivered = (Get-ChildItem -LiteralPath $prismMixes -File -Filter '*.wav' | Measure-Object -Sum Length).Sum
if ($prismPlan.wavBytes -ne $delivered) { throw 'Prism WAV size differs from its plan.' }
$prismWave = Join-Path $ayaRoot 'dist\Prism.wav'
$prismScore = Join-Path $ayaRoot 'dist\prism.aya'
$prismSettings = Join-Path $ayaRoot 'dist\prism.loop.json'
Copy-Item -LiteralPath (Join-Path $prismMixes 'preview.wav') -Destination $prismWave -Force
Copy-Item -LiteralPath $prismProject -Destination $prismScore -Force
Copy-Item -LiteralPath $prismRequest -Destination $prismSettings -Force
$ayaZip = Join-Path $ayaRoot 'dist\Aya-Windows-x64.zip'
Compress-Archive -LiteralPath $ayaStage -DestinationPath $ayaZip -Force
$ayaReleaseDemoWave = Join-Path $ayaRoot 'dist\Fold-and-Bronze.wav'
$ayaReleaseDemoProject = Join-Path $ayaRoot 'dist\fold-and-bronze.aya'
Copy-Item -LiteralPath $ayaDemoWave -Destination $ayaReleaseDemoWave -Force
Copy-Item -LiteralPath $ayaDemoProject -Destination $ayaReleaseDemoProject -Force
$ayaChecksums = @()
foreach ($ayaAsset in @($ayaZip,$ayaReleaseWave,$ayaReleaseProject,$ayaReleaseDemoWave,$ayaReleaseDemoProject,$prismWave,$prismScore,$prismSettings)) {
  $ayaChecksums += ((Get-FileHash -LiteralPath $ayaAsset -Algorithm SHA256).Hash.ToLowerInvariant()+'  '+(Split-Path $ayaAsset -Leaf))
}
[System.IO.File]::WriteAllText((Join-Path $ayaRoot 'dist\SHA256SUMS.txt'),($ayaChecksums -join "`n")+"`n",[System.Text.UTF8Encoding]::new($false))
[pscustomobject]@{Path=$ayaZip;Bytes=(Get-Item -LiteralPath $ayaZip).Length;SHA256=(Get-FileHash -LiteralPath $ayaZip -Algorithm SHA256).Hash;GmpThunks=$ayaAudit.gmpFunctionThunks;SourceCommit=$ayaBuildInfo.commit}
