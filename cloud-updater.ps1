<#
.SYNOPSIS
  Install/update OpenShift & cloud CLIs (oc ocm tkn kn helm rosa aws az) on Windows.
  Linux/macOS: use cloud-updater.sh.

.DESCRIPTION
  Works with Windows PowerShell 5.1 and PowerShell 7+. No admin rights needed for
  oc/ocm/tkn/kn/helm/rosa (installed under %LOCALAPPDATA%\Programs\cloud-clients
  unless the client already exists elsewhere). aws/az use their official MSI
  (msiexec), which asks for elevation (UAC) when not already admin.

.PARAMETER Client
  oc, ocm, tkn, kn, helm, rosa, aws, az, all (default). Comma-separated.
.PARAMETER Dest
  Install directory for the direct-download clients.
.PARAMETER DryRun
  Show what would be done, change nothing.
.PARAMETER Force
  Reinstall even when already up to date.
.PARAMETER Log
  Also write all output to a transcript file in %TEMP%.
.PARAMETER List
  Show installed clients and versions, then exit.

.EXAMPLE
  .\cloud-updater.ps1 -Client oc,rosa -DryRun
#>
[CmdletBinding()]
param(
  [string[]]$Client = @('all'),
  [string]$Dest = '',
  [switch]$DryRun,
  [switch]$Force,
  [switch]$Log,
  [switch]$List
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest is very slow in 5.1 otherwise
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

$AllClients = @('oc', 'ocm', 'tkn', 'kn', 'helm', 'rosa', 'aws', 'az')
$Mirror = 'https://mirror.openshift.com/pub/openshift-v4/clients'
$Results = New-Object System.Collections.ArrayList
$DefaultDest = Join-Path $env:LOCALAPPDATA 'Programs\cloud-clients'
$StateDir = Join-Path $env:LOCALAPPDATA 'cloud-updater\state'

function Write-Log($m)  { Write-Host $m }
function Write-Warn($m) { Write-Warning $m }
function Add-Result($c, $s) { [void]$Results.Add([pscustomobject]@{ Client = $c; Status = $s }) }

# ------------------------------------------------------------ platform

function Get-Arch {
  $a = $null
  try { $a = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString() } catch { }
  if (-not $a) { $a = $env:PROCESSOR_ARCHITEW6432; if (-not $a) { $a = $env:PROCESSOR_ARCHITECTURE } }
  switch -Regex ($a) {
    'Arm64|ARM64' { return 'arm64' }
    'X64|AMD64'   { return 'amd64' }
    default       { throw "Unsupported architecture: $a" }
  }
}

function Test-Admin {
  $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
  return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-Existing($name) {
  if ($Dest) {
    $p = Join-Path $Dest "$name.exe"
    if (Test-Path $p) { return $p }
    return $null
  }
  $cmd = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($cmd) { return $cmd.Source }
  return $null
}

function Add-ToUserPath($dir) {
  $user = [Environment]::GetEnvironmentVariable('Path', 'User')
  $parts = @()
  if ($user) { $parts = $user.Split(';') | Where-Object { $_ } }
  if ($parts -notcontains $dir) {
    [Environment]::SetEnvironmentVariable('Path', (($parts + $dir) -join ';'), 'User')
    Write-Log "Added $dir to your user PATH (open a new terminal to pick it up)."
  }
  if (($env:Path.Split(';')) -notcontains $dir) { $env:Path = "$env:Path;$dir" }
}

# ------------------------------------------------------------ network helpers

function Get-Text($url) {
  $r = Invoke-WebRequest -Uri $url -UseBasicParsing
  if ($r.Content -is [byte[]]) { return [Text.Encoding]::UTF8.GetString($r.Content) }
  return [string]$r.Content
}

function Get-FinalUrl($url) {
  $req = [System.Net.HttpWebRequest]::Create($url)
  $req.AllowAutoRedirect = $true
  $resp = $req.GetResponse()
  try { return $resp.ResponseUri.AbsoluteUri } finally { $resp.Close() }
}

# Returns the expected sha256 for $name from a checksum document (or $null).
function Get-ExpectedSha($shaUrl, $name) {
  try { $txt = Get-Text $shaUrl } catch { return $null }
  foreach ($line in ($txt -split "`r?`n")) {
    $f = $line.Trim() -split '\s+'
    if ($f.Count -eq 1 -and $f[0] -match '^[0-9a-fA-F]{64}$') { return $f[0].ToLower() }
    if ($f.Count -ge 2 -and ($f[1].TrimStart('*') -eq $name)) { return $f[0].ToLower() }
  }
  return $null
}

# ------------------------------------------------------------ specs

# Returns @{Name; Url; Kind (exe|zip); ShaUrl; Payload} or $null when unsupported.
function Get-Spec($c, $arch) {
  switch ($c) {
    'oc' {
      $b = "$Mirror/ocp/stable"
      return @{ Name = 'openshift-client-windows.zip'; Url = "$b/openshift-client-windows.zip"; Kind = 'zip'; ShaUrl = "$b/sha256sum.txt"; Payload = @('oc', 'kubectl') }
    }
    'tkn' {
      $b = "$Mirror/pipelines/latest"; $n = "tkn-windows-$arch.zip"
      return @{ Name = $n; Url = "$b/$n"; Kind = 'zip'; ShaUrl = "$b/sha256sum.txt"; Payload = @('tkn') }
    }
    'kn' {
      $b = "$Mirror/serverless/latest"; $n = 'kn-windows-amd64.exe'   # no arm64 build: runs emulated
      return @{ Name = $n; Url = "$b/$n"; Kind = 'exe'; ShaUrl = "$b/sha256sum.txt"; Payload = @('kn') }
    }
    'helm' {
      $b = "$Mirror/helm/latest"; $n = 'helm-windows-amd64.exe'
      return @{ Name = $n; Url = "$b/$n"; Kind = 'exe'; ShaUrl = "$b/sha256sum.txt"; Payload = @('helm') }
    }
    'rosa' {
      $b = "$Mirror/rosa/latest"; $n = 'rosa-windows.exe'
      return @{ Name = $n; Url = "$b/$n"; Kind = 'exe'; ShaUrl = "$b/sha256sum.txt"; Payload = @('rosa') }
    }
    'ocm' {
      $tag = (Get-FinalUrl 'https://github.com/openshift-online/ocm-cli/releases/latest').Split('/')[-1]
      if ($tag -notlike 'v*') { Write-Warn 'ocm: cannot determine latest release'; return $null }
      $n = 'ocm-windows-amd64'
      $u = "https://github.com/openshift-online/ocm-cli/releases/download/$tag/$n"
      return @{ Name = $n; Url = $u; Kind = 'exe'; ShaUrl = "$u.sha256"; Payload = @('ocm') }
    }
  }
  return $null
}

# ------------------------------------------------------------ install helpers

function Install-Payload($name, $src, $destDir, $existingPath) {
  $target = Join-Path $destDir "$name.exe"
  if ((Test-Path $target) -and -not $Force) {
    if ((Get-FileHash $src -Algorithm SHA256).Hash -eq (Get-FileHash $target -Algorithm SHA256).Hash) {
      Write-Log "${name}: installed binary already identical"; return
    }
  }
  if (-not (Test-Path $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
  $tmp = Join-Path $destDir ".$name.new"
  Copy-Item $src $tmp -Force
  Move-Item $tmp $target -Force
  Write-Log "${name}: installed in $destDir"
}

function Update-Direct($c, $arch) {
  $spec = Get-Spec $c $arch
  if (-not $spec) { Write-Warn "${c}: no build available for windows/$arch"; Add-Result $c "skipped (unsupported windows/$arch)"; return }
  $existing = Get-Existing $c
  if ($Dest) { $destDir = $Dest } elseif ($existing) { $destDir = Split-Path $existing -Parent } else { $destDir = $DefaultDest }

  $expected = Get-ExpectedSha $spec.ShaUrl $spec.Name
  if (-not $expected) { Write-Warn "${c}: no published checksum found, download will not be verified" }
  $stateFile = Join-Path $StateDir "$c.sha256"

  if ($existing -and $expected -and -not $Force -and (Test-Path $stateFile) -and ((Get-Content $stateFile -Raw).Trim() -eq $expected)) {
    Write-Log "${c}: already up to date ($existing)"; Add-Result $c 'up-to-date'; return
  }
  if ($DryRun) { Write-Log "[dry-run] ${c}: would download $($spec.Url) -> $destDir"; Add-Result $c 'dry-run'; return }

  $work = Join-Path $WorkDir $c
  New-Item -ItemType Directory -Path $work -Force | Out-Null
  $file = Join-Path $work $spec.Name
  Write-Log "${c}: downloading $($spec.Name)"
  Invoke-WebRequest -Uri $spec.Url -OutFile $file -UseBasicParsing
  if ($expected) {
    $actual = (Get-FileHash $file -Algorithm SHA256).Hash.ToLower()
    if ($actual -ne $expected) { throw "checksum mismatch (expected $expected, got $actual)" }
  }

  if ($spec.Kind -eq 'zip') {
    $x = Join-Path $work 'x'
    Expand-Archive -Path $file -DestinationPath $x -Force
    foreach ($p in $spec.Payload) {
      $f = Get-ChildItem -Path $x -Recurse -Filter "$p.exe" | Select-Object -First 1
      if (-not $f) { if ($p -eq $c) { throw "$p.exe not found in archive" } else { continue } }
      Install-Payload $p $f.FullName $destDir $existing
    }
  } else {
    Install-Payload $c $file $destDir $existing
  }

  if ($expected) {
    New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
    Set-Content -Path $stateFile -Value $expected
  }
  if (-not $existing -and -not $Dest) { Add-ToUserPath $destDir }
  if ($existing) { Add-Result $c "updated ($destDir\$c.exe)" } else { Add-Result $c "installed ($destDir\$c.exe)" }
}

# ------------------------------------------------------------ MSI clients

function Install-Msi($c, $url) {
  $file = Join-Path $WorkDir "$c.msi"
  Write-Log "${c}: downloading $url"
  Invoke-WebRequest -Uri $url -OutFile $file -UseBasicParsing
  $msiArgs = "/i `"$file`" /qn /norestart"
  if (Test-Admin) {
    $p = Start-Process msiexec.exe -ArgumentList $msiArgs -Wait -PassThru
  } else {
    Write-Log "${c}: msiexec needs elevation, a UAC prompt will appear"
    $p = Start-Process msiexec.exe -ArgumentList $msiArgs -Wait -PassThru -Verb RunAs
  }
  if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) { throw "msiexec exit code $($p.ExitCode)" }
}

function Update-Aws {
  $existing = Get-Existing 'aws'
  $remote = $null
  try { $remote = ((Get-Text 'https://raw.githubusercontent.com/aws/aws-cli/v2/CHANGELOG.rst') -split "`r?`n" | Where-Object { $_ -match '^\d+\.\d+\.\d+$' } | Select-Object -First 1) } catch { }
  if ($existing -and $remote -and -not $Force) {
    $v = (& $existing --version 2>&1 | Select-Object -First 1) -replace '^aws-cli/(\d+\.\d+\.\d+).*', '$1'
    if ($v -eq $remote) { Write-Log "aws: already up to date ($v)"; Add-Result 'aws' 'up-to-date'; return }
  }
  if ($DryRun) { Write-Log "[dry-run] aws: would install/update via MSI"; Add-Result 'aws' 'dry-run'; return }
  Install-Msi 'aws' 'https://awscli.amazonaws.com/AWSCLIV2.msi'
  Add-Result 'aws' 'installed/updated (MSI)'
}

function Update-Az {
  $existing = Get-Existing 'az'
  $remote = $null
  try { $remote = (Get-FinalUrl 'https://github.com/Azure/azure-cli/releases/latest').Split('/')[-1] -replace '^azure-cli-', '' } catch { }
  if ($existing -and $remote -and -not $Force) {
    $v = $null
    try { $v = (& $existing version --query '"azure-cli"' -o tsv 2>$null | Select-Object -First 1) } catch { }
    if ($v -eq $remote) { Write-Log "az: already up to date ($v)"; Add-Result 'az' 'up-to-date'; return }
  }
  if ($DryRun) { Write-Log "[dry-run] az: would install/update via MSI"; Add-Result 'az' 'dry-run'; return }
  # x64 MSI also runs on Windows ARM64 (emulation)
  Install-Msi 'az' 'https://aka.ms/installazurecliwindowsx64'
  Add-Result 'az' 'installed/updated (MSI)'
}

# ------------------------------------------------------------ list / main

function Show-Installed($c) {
  $p = Get-Existing $c
  if (-not $p) { '{0,-5} not installed' -f $c; return }
  try {
    switch ($c) {
      'oc'   { $v = (& $p version --client 2>&1 | Select-Object -First 1) }
      'helm' { $v = (& $p version --short 2>&1 | Select-Object -First 1) }
      { $_ -in 'aws', 'az' } { $v = (& $p --version 2>&1 | Select-Object -First 1) }
      default { $v = (& $p version 2>&1 | Select-Object -First 1) }
    }
  } catch { $v = '?' }
  '{0,-5} {1}  [{2}]' -f $c, $p, $v
}

# Normalize -Client (supports "a,b" and "a","b")
$Selected = @()
foreach ($item in $Client) {
  foreach ($p in ($item -split ',')) {
    $p = $p.Trim().ToLower()
    if (-not $p) { continue }
    if ($p -eq 'all') { $Selected += $AllClients; continue }
    if ($AllClients -notcontains $p) { Write-Error "'$p' is not a valid client (valid: $($AllClients -join ' ') all)"; exit 2 }
    $Selected += $p
  }
}
if ($Selected.Count -eq 0) { $Selected = $AllClients }
$Selected = $Selected | Select-Object -Unique

if ($Log) {
  $logFile = Join-Path $env:TEMP ("cloud-updater_{0}.log" -f (Get-Date -Format 'yyyy.MM.dd-HH.mm.ss'))
  Start-Transcript -Path $logFile | Out-Null
  Write-Log "Logging to $logFile"
}

if ($List) {
  foreach ($c in $Selected) { Show-Installed $c }
  if ($Log) { Stop-Transcript | Out-Null }
  exit 0
}

$arch = Get-Arch
Write-Log "Platform: windows/$arch"
$WorkDir = Join-Path ([IO.Path]::GetTempPath()) ("cloud-updater." + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null

try {
  foreach ($c in $Selected) {
    try {
      switch ($c) {
        'aws' { Update-Aws }
        'az'  { Update-Az }
        default { Update-Direct $c $arch }
      }
    } catch {
      Write-Warn "${c}: $($_.Exception.Message)"
      Add-Result $c 'FAILED'
    }
  }
} finally {
  Remove-Item -Recurse -Force $WorkDir -ErrorAction SilentlyContinue
}

Write-Log ''
Write-Log 'Summary'
foreach ($r in $Results) { '  {0,-5} {1}' -f $r.Client, $r.Status | Write-Host }
if ($Log) { Stop-Transcript | Out-Null }
if ($Results | Where-Object { $_.Status -like 'FAILED*' }) { exit 1 }
exit 0
