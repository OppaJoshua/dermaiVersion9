# ==============================================================================
# DermAI Pre-Reset Recoverable SQL Backup (Native PostgreSQL 17 pg_dump)
# ==============================================================================
# TARGET:    dermai-checkout-test-fresh (yxlxaipkeofmnlqkgllm) ONLY
# FORBIDDEN: yxteeadjgavejpiriewj (paused original production project)
#
# Creates the exact 3 SQL backup files required by run_clean_rebuild.ps1:
#   1. pre_reset_yxlxaipkeofmnlqkgllm_public_schema.sql  (public DDL only)
#   2. pre_reset_yxlxaipkeofmnlqkgllm_public_data.sql    (public data only)
#   3. pre_reset_yxlxaipkeofmnlqkgllm_auth_data.sql      (ONLY auth.users & auth.identities)
#
# Password security:
#   - Prompted interactively via Read-Host -AsSecureString (never echoed).
#   - Held only in $env:PGPASSWORD during pg_dump execution; zeroed & removed in finally.
#   - Never written to disk, logs, or CLI arguments.
# ==============================================================================

param(
  [string]$PgDumpPath = "C:\Tools\pgsql17\pgsql\bin\pg_dump.exe",
  [string]$BackupRoot = "C:\Users\julia\Downloads\pre_reset_backups",
  [string]$OutputMarkerFile = ""
)

$ErrorActionPreference = "Stop"

$ExpectedTargetRef  = "yxlxaipkeofmnlqkgllm"
$ExpectedTargetName = "dermai-checkout-test-fresh"
$ForbiddenProdRef   = "yxteeadjgavejpiriewj"
$RepoRoot = Resolve-Path (Join-Path $PSScriptRoot "..\..")

Write-Host "`n=== DermAI Pre-Reset Recoverable Backup (Target: $ExpectedTargetRef) ===" -ForegroundColor Cyan

# 1. Verify linked project ref strictly matches yxlxaipkeofmnlqkgllm
$refFile = Join-Path $RepoRoot "supabase\.temp\project-ref"
if (-not (Test-Path $refFile)) {
  throw "STOP: Missing $refFile. Link $ExpectedTargetRef before running backup."
}
$linkedRef = (Get-Content $refFile -Raw).Trim()
if ($linkedRef -eq $ForbiddenProdRef) {
  throw "STOP: Linked project is FORBIDDEN paused production project ($ForbiddenProdRef)."
}
if ($linkedRef -ne $ExpectedTargetRef) {
  throw "STOP: Linked project '$linkedRef' does not match expected target '$ExpectedTargetRef'."
}

# 2. Verify PostgreSQL 17 pg_dump executable
if (-not (Test-Path $PgDumpPath)) {
  throw "STOP: pg_dump not found at '$PgDumpPath'."
}
$pgVer = (& $PgDumpPath --version) 2>&1
if ($LASTEXITCODE -ne 0 -or ($pgVer -notmatch '17\.')) {
  throw "STOP: Expected PostgreSQL 17 pg_dump, got: $pgVer"
}
Write-Host "[OK] $pgVer" -ForegroundColor Green
Write-Host "[OK] Target project guard verified: $ExpectedTargetName ($ExpectedTargetRef)" -ForegroundColor Green

# 3. Prepare backup directory & exact filenames expected by run_clean_rebuild.ps1
$timestamp      = Get-Date -Format "yyyyMMdd_HHmmss"
$backupDir      = Join-Path $BackupRoot "${ExpectedTargetRef}_${timestamp}"
$schemaFile     = Join-Path $backupDir "pre_reset_${ExpectedTargetRef}_public_schema.sql"
$publicDataFile = Join-Path $backupDir "pre_reset_${ExpectedTargetRef}_public_data.sql"
$authDataFile   = Join-Path $backupDir "pre_reset_${ExpectedTargetRef}_auth_data.sql"

New-Item -ItemType Directory -Path $backupDir -Force | Out-Null

# 4. Scope connection strictly to yxlxaipkeofmnlqkgllm (IPv4 Session Pooler)
$env:PGHOST     = "aws-0-ap-southeast-1.pooler.supabase.com"
$env:PGPORT     = "5432"
$env:PGDATABASE = "postgres"
$env:PGUSER     = "postgres.yxlxaipkeofmnlqkgllm"
$env:PGSSLMODE  = "require"

Write-Host "`nConnection target: postgres.yxlxaipkeofmnlqkgllm@aws-0-ap-southeast-1.pooler.supabase.com:5432/postgres (SSL required)" -ForegroundColor Yellow
$securePw = Read-Host "Enter Supabase DB password for $ExpectedTargetRef (input hidden)" -AsSecureString
$bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($securePw)

try {
  $plainPw = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
  if ([string]::IsNullOrWhiteSpace($plainPw)) {
    throw "STOP: Empty password entered. Aborting backup."
  }
  $env:PGPASSWORD = $plainPw
  $plainPw = $null

  Write-Host "`n[1/3] Dumping public schema structure..." -ForegroundColor Cyan
  & $PgDumpPath --schema-only --schema=public --no-owner --quote-all-identifiers --file=$schemaFile
  if ($LASTEXITCODE -ne 0) { throw "STOP: public schema dump failed (exit $LASTEXITCODE)." }

  Write-Host "[2/3] Dumping public application data..." -ForegroundColor Cyan
  & $PgDumpPath --data-only --schema=public --inserts --column-inserts --quote-all-identifiers --file=$publicDataFile
  if ($LASTEXITCODE -ne 0) { throw "STOP: public data dump failed (exit $LASTEXITCODE)." }

  Write-Host "[3/3] Dumping ONLY auth.users and auth.identities data..." -ForegroundColor Cyan
  & $PgDumpPath --data-only --table=auth.users --table=auth.identities --inserts --column-inserts --quote-all-identifiers --file=$authDataFile
  if ($LASTEXITCODE -ne 0) { throw "STOP: auth.users/auth.identities data dump failed (exit $LASTEXITCODE)." }

  if ($OutputMarkerFile) {
    Set-Content -Path $OutputMarkerFile -Value $backupDir -Encoding UTF8
  }

  Write-Host "`n[OK] All 3 backup files created in:" -ForegroundColor Green
  Write-Host "     $backupDir" -ForegroundColor Green
} finally {
  if ($bstr -ne [IntPtr]::Zero) {
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
  }
  Remove-Item Env:PGPASSWORD, Env:PGHOST, Env:PGPORT, Env:PGDATABASE, Env:PGUSER, Env:PGSSLMODE -ErrorAction SilentlyContinue
}
