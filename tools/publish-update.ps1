# Publishes your changes online. Every Phone Hub app gets the update next time it opens.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Set-Location $root

$app = Join-Path $root 'PhoneHub.ps1'
$verFile = Join-Path $root 'version.txt'

# Make sure the app still works before sending it to everyone
$err = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($app, [ref]$null, [ref]$err)
if ($err.Count -gt 0) {
    Write-Host "PhoneHub.ps1 has errors - fix them first:" -ForegroundColor Red
    $err | ForEach-Object { Write-Host "  line $($_.Extent.StartLineNumber): $($_.Message)" }
    exit 1
}

$old = [version]((Get-Content $verFile -Raw).Trim())
$suggest = '{0}.{1}.{2}' -f $old.Major, $old.Minor, ($old.Build + 1)
$in = Read-Host "Current version $old. New version [Enter = $suggest]"
if (-not $in) { $in = $suggest }
$new = [version]$in
if ($new -le $old) { Write-Host "New version must be bigger than $old" -ForegroundColor Red; exit 1 }
$note = Read-Host 'What changed? (short note)'
if (-not $note) { $note = 'update' }

$text = [System.IO.File]::ReadAllText($app)
$text = [regex]::Replace($text, "\`$AppVersion = '[^']*'", "`$AppVersion = '$new'")
[System.IO.File]::WriteAllText($app, $text, (New-Object System.Text.UTF8Encoding($false)))
[System.IO.File]::WriteAllText($verFile, "$new`n")

git add -A
git commit -m "v$new - $note"
git push
if ($LASTEXITCODE -ne 0) { Write-Host 'Push failed - check internet / GitHub login (gh auth login).' -ForegroundColor Red; exit 1 }
Write-Host ''
Write-Host "Published v$new. Apps will update within ~5 minutes (GitHub cache)." -ForegroundColor Green
