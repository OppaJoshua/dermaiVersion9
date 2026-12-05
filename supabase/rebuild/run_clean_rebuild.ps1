# ==============================================================================
# DermAI Fresh Schema-Only Rebuild — Mandatory CLI Preflight & Ordered Runner
# ==============================================================================
# STATUS: REVIEW ONLY — DO NOT RUN WITHOUT EXPLICIT APPROVAL.
# TARGET: dermai-checkout-test-fresh (yxlxaipkeofmnlqkgllm) ONLY.
# FORBIDDEN: yxteeadjgavejpiriewj (paused original production project).
#
# Safety guarantees:
#   1. Stops immediately on ANY failed command ($ErrorActionPreference = 'Stop'
#      plus explicit $LASTEXITCODE check after every step).
#   2. Verifies target project identity immediately before the pre-reset
#      recoverable backup AND immediately before every SQL step.
#   3. Uses atomic BEGIN; SET LOCAL app.rebuild_target_ref = 'yxlxaipkeofmnlqkgllm'; ... COMMIT;
#      for Step 00 and does NOT run forbidden SQL `DELETE FROM storage.objects`.
#   4. Creates and verifies a GENUINE recoverable SQL backup of the disposable
#      target BEFORE Step 00 (`public` schema DDL + `public` data + `auth` data
#      excluding `auth.schema_migrations` — NEVER dumping/restoring managed
#      `auth`/`storage`/`vault` DDL wholesale). Halts if Docker/pg_dump is
#      unavailable and no pre-verified `-ExistingBackupDir` is provided.
#   5. Restores ZERO old operational data — seeds ONLY the 36 reference rows.
# ==============================================================================

param(
  [switch]$DryRun,
  [string]$BackupDir = "C:\Users\julia\Downloads\pre_reset_backups",
  [string]$ExistingBackupDir = ""
)

$ErrorActionPreference = "Stop"

$ExpectedTargetRef  = "yxlxaipkeofmnlqkgllm"
$ExpectedTargetName = "dermai-checkout-test-fresh"
$ForbiddenProdRef   = "yxteeadjgavejpiriewj"
$RepoRoot = Resolve-Path (Join-Path $PSScriptRoot "..\..")

function Assert-TargetProjectRef {
  param([string]$StageLabel)

  Write-Host "`n[PREFLIGHT] Verifying target project identity before: $StageLabel" -ForegroundColor Cyan

  $refFile = Join-Path $RepoRoot "supabase\.temp\project-ref"
  if (-not (Test-Path $refFile)) {
    throw "STOP: Missing $refFile. Link target project $ExpectedTargetRef before proceeding."
  }
  $linkedRef = (Get-Content $refFile -Raw).Trim()
  if ($linkedRef -eq $ForbiddenProdRef) {
    throw "STOP: Linked project ref is the FORBIDDEN paused production project ($ForbiddenProdRef)!"
  }
  if ($linkedRef -ne $ExpectedTargetRef) {
    throw "STOP: Linked project ref '$linkedRef' does NOT match expected target '$ExpectedTargetRef'."
  }

  $rawLines = npx supabase projects list --output json 2>$null
  if ($LASTEXITCODE -ne 0) {
    throw "STOP: 'npx supabase projects list --output json' failed (exit $LASTEXITCODE). CLI may not be authenticated."
  }
  $startIdx = -1
  for ($i = 0; $i -lt $rawLines.Count; $i++) {
    if ($rawLines[$i] -match '^\s*[\{\[]') { $startIdx = $i; break }
  }
  if ($startIdx -lt 0) {
    throw "STOP: Unable to locate JSON payload in 'npx supabase projects list --output json' output."
  }
  $jsonText = ($rawLines[$startIdx..($rawLines.Count - 1)]) -join "`n"
  $parsed = $jsonText | ConvertFrom-Json
  $projects = if ($parsed -is [array]) {
    $parsed
  } elseif ($parsed.PSObject.Properties['projects']) {
    $parsed.projects
  } else {
    @($parsed)
  }

  $target = $projects | Where-Object { $_.ref -eq $ExpectedTargetRef }
  if (-not $target) { throw "STOP: Project $ExpectedTargetRef not found in authenticated CLI account." }
  if ($target.name -ne $ExpectedTargetName) { throw "STOP: Name mismatch. Expected '$ExpectedTargetName', got '$($target.name)'." }
  if ($target.status -ne "ACTIVE_HEALTHY") { throw "STOP: Target status is '$($target.status)' (expected ACTIVE_HEALTHY)." }
  if (-not $target.linked) { throw "STOP: Target $ExpectedTargetRef is not marked linked=true." }

  $prod = $projects | Where-Object { $_.ref -eq $ForbiddenProdRef }
  if ($prod -and $prod.linked) {
    throw "STOP: Forbidden paused production project $ForbiddenProdRef is marked linked=true!"
  }

  Write-Host "[OK] Verified target: $($target.name) ($($target.ref)) | $($target.status) | $($target.region)" -ForegroundColor Green
}

function Invoke-VerifiedSqlFile {
  param(
    [string]$RelativePath,
    [string]$StepLabel,
    [switch]$WithResetGuard,
    [switch]$ReadOnly
  )

  $fullPath = Join-Path $RepoRoot $RelativePath
  if (-not (Test-Path $fullPath)) {
    throw "STOP: Required SQL file not found: $fullPath"
  }

  Assert-TargetProjectRef -StageLabel $StepLabel

  if ($DryRun) {
    Write-Host "[DRY-RUN] Would execute $RelativePath against --remote=$ExpectedTargetRef" -ForegroundColor Yellow
    return
  }

  Write-Host "[EXEC] $StepLabel -> $RelativePath" -ForegroundColor White
  if ($ReadOnly) {
    npx supabase db query --remote=$ExpectedTargetRef --read-only -f $fullPath
  } elseif ($WithResetGuard) {
    $body = Get-Content $fullPath -Raw
    $guarded = $body -replace '(?m)^BEGIN;\s*$', "BEGIN;`nSET LOCAL app.rebuild_target_ref = '$ExpectedTargetRef';"
    $tmpFile = Join-Path $env:TEMP ("dermai_step00_" + [guid]::NewGuid().ToString("N") + ".sql")
    try {
      Set-Content -Path $tmpFile -Value $guarded -Encoding UTF8
      npx supabase db query --remote=$ExpectedTargetRef --yes -f $tmpFile
    } finally {
      Remove-Item -Path $tmpFile -Force -ErrorAction SilentlyContinue
    }
  } else {
    npx supabase db query --remote=$ExpectedTargetRef --yes -f $fullPath
  }

  if ($LASTEXITCODE -ne 0) {
    throw "STOP: Step '$StepLabel' failed (exit $LASTEXITCODE). Halting immediately (do NOT rerun Step 00 as rollback; inspect error or restore pre-reset snapshot)."
  }
  Write-Host "[DONE] $StepLabel" -ForegroundColor Green
}

# ------------------------------------------------------------------------------
# STAGE 1: Mandatory Recoverable SQL Backup of yxlxaipkeofmnlqkgllm
#          Dumps ONLY application `public` schema+data and `auth` data (excluding
#          `auth.schema_migrations`) so recovery NEVER attempts wholesale DDL
#          restore of Supabase-managed schemas (`auth`, `storage`, `vault`).
#          Stops immediately if Docker is unavailable and no pre-verified
#          `-ExistingBackupDir` containing all 3 SQL backup files is supplied.
# ------------------------------------------------------------------------------
function Assert-RecoverableBackupFiles {
  param(
    [string]$SchemaFile,
    [string]$PublicDataFile,
    [string]$AuthDataFile
  )

  foreach ($f in @($SchemaFile, $PublicDataFile, $AuthDataFile)) {
    if (-not (Test-Path $f)) {
      throw "STOP: Required recoverable backup file missing: $f. Aborting before Step 00."
    }
    if ((Get-Item $f).Length -lt 100) {
      throw "STOP: Backup file is unexpectedly small/empty ($((Get-Item $f).Length) bytes): $f. Aborting before Step 00."
    }
  }

  $schemaText = Get-Content -Path $SchemaFile -Raw
  if ($schemaText -notmatch 'CREATE TABLE') {
    throw "STOP: Schema backup $SchemaFile does not contain CREATE TABLE DDL. Aborting before Step 00."
  }
  if ($schemaText -match 'CREATE SCHEMA\s+(IF NOT EXISTS\s+)?"?(auth|storage|vault)"?\b') {
    throw "STOP: Schema backup $SchemaFile contains Supabase-managed schema DDL (auth/storage/vault). Refusing unsafe wholesale backup."
  }

  Write-Host "[OK] Verified recoverable SQL backup files:" -ForegroundColor Green
  Write-Host "     Schema (`public` DDL): $SchemaFile ($((Get-Item $SchemaFile).Length) bytes)" -ForegroundColor Green
  Write-Host "     Data (`public` rows):  $PublicDataFile ($((Get-Item $PublicDataFile).Length) bytes)" -ForegroundColor Green
  Write-Host "     Data (`auth` rows):    $AuthDataFile ($((Get-Item $AuthDataFile).Length) bytes)" -ForegroundColor Green
}

Assert-TargetProjectRef -StageLabel "Mandatory Pre-Reset Recoverable SQL Backup"

$timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
if ($ExistingBackupDir) {
  $schemaSqlFile     = Join-Path $ExistingBackupDir "pre_reset_${ExpectedTargetRef}_public_schema.sql"
  $publicDataSqlFile = Join-Path $ExistingBackupDir "pre_reset_${ExpectedTargetRef}_public_data.sql"
  $authDataSqlFile   = Join-Path $ExistingBackupDir "pre_reset_${ExpectedTargetRef}_auth_data.sql"
  Assert-RecoverableBackupFiles -SchemaFile $schemaSqlFile -PublicDataFile $publicDataSqlFile -AuthDataFile $authDataSqlFile
} else {
  $runBackupDir      = Join-Path $BackupDir "${ExpectedTargetRef}_${timestamp}"
  $schemaSqlFile     = Join-Path $runBackupDir "pre_reset_${ExpectedTargetRef}_public_schema.sql"
  $publicDataSqlFile = Join-Path $runBackupDir "pre_reset_${ExpectedTargetRef}_public_data.sql"
  $authDataSqlFile   = Join-Path $runBackupDir "pre_reset_${ExpectedTargetRef}_auth_data.sql"

  $dockerCmd = Get-Command docker -ErrorAction SilentlyContinue
  if (-not $dockerCmd) {
    throw "STOP [BLOCKER]: Neither Docker Desktop (required by 'npx supabase db dump') nor a pre-verified '-ExistingBackupDir' is available. Install & start Docker Desktop or create a verified pg_dump backup of $ExpectedTargetRef (public schema + public data + auth data excluding auth.schema_migrations) before running destructive Step 00."
  }

  if ($DryRun) {
    Write-Host "[DRY-RUN] Would create recoverable SQL backup in $runBackupDir via 'npx supabase db dump --remote=$ExpectedTargetRef':" -ForegroundColor Yellow
    Write-Host "          1) --schema public -> $schemaSqlFile" -ForegroundColor Yellow
    Write-Host "          2) --data-only --schema public -> $publicDataSqlFile" -ForegroundColor Yellow
    Write-Host "          3) --data-only --schema auth -x auth.schema_migrations -> $authDataSqlFile" -ForegroundColor Yellow
  } else {
    docker info *> $null
    if ($LASTEXITCODE -ne 0) {
      throw "STOP [BLOCKER]: Docker is installed but the Docker daemon is not running. Start Docker Desktop before creating the mandatory pre-reset backup."
    }

    New-Item -ItemType Directory -Path $runBackupDir -Force | Out-Null
    Write-Host "[BACKUP] Dumping recoverable 'public' schema DDL from $ExpectedTargetRef..." -ForegroundColor Cyan
    npx supabase db dump --remote=$ExpectedTargetRef --schema public -f $schemaSqlFile
    if ($LASTEXITCODE -ne 0) { throw "STOP: 'public' schema dump failed (exit $LASTEXITCODE). Aborting before Step 00." }

    Write-Host "[BACKUP] Dumping recoverable 'public' data from $ExpectedTargetRef..." -ForegroundColor Cyan
    npx supabase db dump --remote=$ExpectedTargetRef --data-only --schema public -f $publicDataSqlFile
    if ($LASTEXITCODE -ne 0) { throw "STOP: 'public' data dump failed (exit $LASTEXITCODE). Aborting before Step 00." }

    Write-Host "[BACKUP] Dumping recoverable 'auth' data (excluding auth.schema_migrations) from $ExpectedTargetRef..." -ForegroundColor Cyan
    npx supabase db dump --remote=$ExpectedTargetRef --data-only --schema auth --exclude auth.schema_migrations -f $authDataSqlFile
    if ($LASTEXITCODE -ne 0) { throw "STOP: 'auth' data dump failed (exit $LASTEXITCODE). Aborting before Step 00." }

    Assert-RecoverableBackupFiles -SchemaFile $schemaSqlFile -PublicDataFile $publicDataSqlFile -AuthDataFile $authDataSqlFile
  }
}

# ------------------------------------------------------------------------------
# STAGE 2: Ordered Fresh Schema-Only Rebuild (Halts Immediately on Any Error)
# ------------------------------------------------------------------------------
Invoke-VerifiedSqlFile -RelativePath "supabase\rebuild\00_preflight_extensions_and_reset.sql"      -StepLabel "Step 00: Atomic Extensions & Reset (DESTRUCTIVE)" -WithResetGuard
Invoke-VerifiedSqlFile -RelativePath "supabase\rebuild\01_base_tables_constraints_indexes.sql"     -StepLabel "Step 01: Base Tables, Constraints, Indexes & Realtime"
Invoke-VerifiedSqlFile -RelativePath "supabase\rebuild\02_views.sql"                               -StepLabel "Step 02: Compatibility Views (security_invoker)"
Invoke-VerifiedSqlFile -RelativePath "supabase\rebuild\03_core_functions_and_rpcs.sql"             -StepLabel "Step 03: Core Functions & Security-Hardened RPCs"

# Step 04: Ordered Reviewed Feature & Security Migrations (Excludes rollback_phase_a_b_safe.sql)
$featureMigrations = @(
  "supabase\migrations\20261026_admin_skin_scan_distribution.sql",
  "supabase\migrations\20261026_cebu_skin_condition_distribution.sql",
  "supabase\migrations\20261102_clinic_events_admin_notification_trigger.sql",
  "supabase\migrations\20261102_doctor_completed_review_notification_trigger.sql",
  "supabase\migrations\20261114220000_restore_email_outbox_system.sql",
  "supabase\migrations\20261115_phase_a_b_notification_persistence_idempotency.sql",
  "supabase\migrations\20261121_doctor_self_duty_schedule_management.sql",
  "supabase\migrations\20261125120000_notification_security_lockdown.sql",
  "supabase\migrations\20261126110000_add_doctor_professional_profile_fields.sql",
  "supabase\migrations\20261126120000_grant_doctor_professional_profile_column_privileges.sql",
  "supabase\migrations\20261127100000_get_in_demand_doctor_ids_rpc.sql"
)
foreach ($mig in $featureMigrations) {
  Invoke-VerifiedSqlFile -RelativePath $mig -StepLabel "Step 04 Overlay: $(Split-Path $mig -Leaf)"
}
Invoke-VerifiedSqlFile -RelativePath "supabase\rebuild\04_feature_overlay_order_and_extras.sql"    -StepLabel "Step 04 Extras: Test-Mode Payment RPC"

Invoke-VerifiedSqlFile -RelativePath "supabase\rebuild\05_triggers.sql"                            -StepLabel "Step 05: Auth, Role, Profile & Integrity Triggers"
Invoke-VerifiedSqlFile -RelativePath "supabase\rebuild\06_rls_policies_and_grants.sql"             -StepLabel "Step 06: Hardened RLS Policies & Least-Privilege Grants"
Invoke-VerifiedSqlFile -RelativePath "supabase\rebuild\07_storage_buckets_and_policies.sql"        -StepLabel "Step 07: Storage Buckets (8) & Ownership Policies"
Invoke-VerifiedSqlFile -RelativePath "supabase\rebuild\08_seed_reference_data.sql"                 -StepLabel "Step 08: Reference Seed Data ONLY (36 rows)"

# ------------------------------------------------------------------------------
# STAGE 3: Post-Rebuild Read-Only Validation
# ------------------------------------------------------------------------------
Invoke-VerifiedSqlFile -RelativePath "supabase\rebuild\10_validation_checks.sql"                   -StepLabel "Step 10: Post-Rebuild Read-Only Validation" -ReadOnly

Write-Host "`n[COMPLETE] Fresh schema-only rebuild finished cleanly on $ExpectedTargetRef." -ForegroundColor Green
Write-Host "Next manual owner steps:" -ForegroundColor Cyan
Write-Host "  1. Create first admin in Supabase Dashboard -> Auth -> Users (Auto Confirm) and run Step 08b template." -ForegroundColor Cyan
Write-Host "  2. Empty any remaining legacy objects in Storage buckets via Dashboard/Storage API if present." -ForegroundColor Cyan
Write-Host "  3. Deploy Edge Functions (PayMongo TEST MODE secrets), configure Auth/OAuth, store Vault cron secrets, then run Step 09." -ForegroundColor Cyan
