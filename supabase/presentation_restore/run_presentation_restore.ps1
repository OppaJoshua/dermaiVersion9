# ==============================================================================
# DermAI Urgent Presentation Recovery Runner (REVIEW ONLY — NOT EXECUTED)
# ==============================================================================
# Target Project:    dermai-checkout-test-fresh (yxlxaipkeofmnlqkgllm) ONLY
# Forbidden Project: yxteeadjgavejpiriewj (paused production — NEVER TOUCHED)
# Source Backups:
#   DB:      C:\Users\julia\Downloads\db_cluster-01-12-2026@10-06-26.backup.gz
#   Storage: C:\Users\julia\Downloads\yxteeadjgavejpiriewj.storage.zip
#
# Execution Flow (Halts immediately on ANY error):
#   Stage 0: Verify target project identity (`yxlxaipkeofmnlqkgllm`, linked=true)
#   Stage 1: Capture read-only JSON recovery snapshot of current disposable rows
#            (zero Docker dependency; guaranteed to work with Supabase CLI)
#   Stage 2: Extract backup INSERT chunks to $env:TEMP (never stored in git repo)
#   Stage 3: Reset public + auth (atomic tx, target-ref guarded, preserves managed schemas)
#   Stage 4: Create schema (01 tables, 02 views, 03 core RPCs) — BEFORE triggers!
#   Stage 5: Load restored auth.users (22), auth.identities (22), & public data
#            in FK order — BEFORE triggers/RLS!
#   Stage 6: Apply 11 ordered feature/security migrations + triggers + RLS + compat patch
#   Stage 7: Recreate 7 Storage buckets/policies + rewrite 17 old project URLs
#   Stage 8: Upload 127 Storage files from zip (requires SUPABASE_SERVICE_ROLE_KEY env var)
#   Stage 9: Run read-only validation checks (06_validate_presentation_restore.sql)
# ==============================================================================

param(
  [switch]$DryRun,
  [switch]$SkipStorageUpload,
  [int]$MaxNotifications = 500,
  [string]$DbBackupPath = "C:\Users\julia\Downloads\db_cluster-01-12-2026@10-06-26.backup.gz",
  [string]$StorageZipPath = "C:\Users\julia\Downloads\yxteeadjgavejpiriewj.storage.zip",
  [string]$SnapshotDir = "C:\Users\julia\Downloads\pre_restore_snapshots"
)

$ErrorActionPreference = "Stop"

$ExpectedTargetRef  = "yxlxaipkeofmnlqkgllm"
$ExpectedTargetName = "dermai-checkout-test-fresh"
$ForbiddenProdRef   = "yxteeadjgavejpiriewj"
$RepoRoot = Resolve-Path (Join-Path $PSScriptRoot "..\..")

function Assert-TargetProjectRef {
  param([string]$StageLabel)

  Write-Host "`n[PREFLIGHT] Verifying target project before: $StageLabel" -ForegroundColor Cyan

  $refFile = Join-Path $RepoRoot "supabase\.temp\project-ref"
  if (-not (Test-Path $refFile)) {
    throw "STOP: Missing $refFile. Link $ExpectedTargetRef first."
  }
  $linkedRef = (Get-Content $refFile -Raw).Trim()
  if ($linkedRef -eq $ForbiddenProdRef) {
    throw "STOP: Linked project is FORBIDDEN paused production project ($ForbiddenProdRef)!"
  }
  if ($linkedRef -ne $ExpectedTargetRef) {
    throw "STOP: Linked project '$linkedRef' != expected '$ExpectedTargetRef'."
  }

  $rawLines = npx supabase projects list --output json 2>$null
  if ($LASTEXITCODE -ne 0) {
    throw "STOP: 'npx supabase projects list --output json' failed (exit $LASTEXITCODE)."
  }
  $jsonText = ($rawLines | Where-Object { $_ -match '^\s*[\{\[]' -or $_ -match '^\s*"' }) -join "`n"
  $parsed = $jsonText | ConvertFrom-Json
  $projects = if ($parsed.projects) { $parsed.projects } else { $parsed }
  $target = $projects | Where-Object { $_.ref -eq $ExpectedTargetRef }
  if (-not $target) { throw "STOP: Target $ExpectedTargetRef not found in CLI account." }
  if ($target.name -ne $ExpectedTargetName) { throw "STOP: Name mismatch ($($target.name))." }
  if ($target.status -ne "ACTIVE_HEALTHY") { throw "STOP: Target status is $($target.status)." }
  if (-not $target.linked) { throw "STOP: Target $ExpectedTargetRef is not linked." }

  $prod = $projects | Where-Object { $_.ref -eq $ForbiddenProdRef }
  if ($prod -and $prod.linked) { throw "STOP: Forbidden project $ForbiddenProdRef is linked!" }

  Write-Host "[OK] Target verified: $($target.name) ($($target.ref)) | $($target.status) | $($target.region)" -ForegroundColor Green
}

function Invoke-StepSql {
  param(
    [string]$FilePath,
    [string]$Label,
    [switch]$WithResetGuard,
    [switch]$ReadOnly
  )
  if (-not (Test-Path $FilePath)) { throw "STOP: Missing SQL file: $FilePath" }
  Assert-TargetProjectRef -StageLabel $Label

  if ($DryRun) {
    Write-Host "[DRY-RUN] Would run $FilePath on --remote=$ExpectedTargetRef" -ForegroundColor Yellow
    return
  }

  Write-Host "[EXEC] $Label" -ForegroundColor White
  if ($ReadOnly) {
    npx supabase db query --remote=$ExpectedTargetRef --read-only -f $FilePath
  } elseif ($WithResetGuard) {
    $body = Get-Content $FilePath -Raw
    $guarded = $body -replace '(?m)^BEGIN;\s*$', "BEGIN;`nSET LOCAL app.restore_target_ref = '$ExpectedTargetRef';"
    $tmp = Join-Path $env:TEMP ("dermai_reset_" + [guid]::NewGuid().ToString("N") + ".sql")
    try {
      Set-Content -Path $tmp -Value $guarded -Encoding UTF8
      npx supabase db query --remote=$ExpectedTargetRef --yes -f $tmp
    } finally {
      Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
  } else {
    npx supabase db query --remote=$ExpectedTargetRef --yes -f $FilePath
  }

  if ($LASTEXITCODE -ne 0) {
    throw "STOP: '$Label' failed (exit $LASTEXITCODE). Halting immediately."
  }
  Write-Host "[DONE] $Label" -ForegroundColor Green
}

# Validate source backup files exist locally before anything
if (-not (Test-Path $DbBackupPath)) { throw "STOP: Missing DB backup: $DbBackupPath" }
if (-not $SkipStorageUpload -and -not (Test-Path $StorageZipPath)) { throw "STOP: Missing Storage zip: $StorageZipPath" }

# Stage 1: Lightweight read-only recovery snapshot of disposable target (no Docker needed)
Assert-TargetProjectRef -StageLabel "Pre-Restore Disposable Snapshot"
$ts = Get-Date -Format "yyyyMMdd_HHmmss"
$snapFile = Join-Path $SnapshotDir "disposable_snapshot_${ExpectedTargetRef}_${ts}.json"
if ($DryRun) {
  Write-Host "[DRY-RUN] Would save read-only JSON snapshot of disposable target -> $snapFile" -ForegroundColor Yellow
} else {
  New-Item -ItemType Directory -Path $SnapshotDir -Force | Out-Null
  $snapSql = "SELECT jsonb_build_object('captured_at', now(), 'auth_users', (SELECT coalesce(jsonb_agg(u), '[]'::jsonb) FROM auth.users u), 'clinics', (SELECT coalesce(jsonb_agg(c), '[]'::jsonb) FROM public.clinic c), 'doctors', (SELECT coalesce(jsonb_agg(d), '[]'::jsonb) FROM public.clinic_doctor d), 'appointments', (SELECT coalesce(jsonb_agg(a), '[]'::jsonb) FROM public.patient_appointment a)) AS snapshot;"
  $snapOut = npx supabase db query --remote=$ExpectedTargetRef --read-only $snapSql
  if ($LASTEXITCODE -ne 0) { throw "STOP: Pre-restore snapshot failed." }
  Set-Content -Path $snapFile -Value $snapOut -Encoding UTF8
  if ((Get-Item $snapFile).Length -lt 50) { throw "STOP: Snapshot file unexpectedly empty." }
  Write-Host "[OK] Disposable target snapshot saved -> $snapFile" -ForegroundColor Green
}

# Stage 2: Extract INSERT SQL chunks from backup.gz into TEMP (never written into git repo)
$tempDataDir = Join-Path $env:TEMP ("dermai_restore_data_" + $ts)
try {
  Write-Host "`n[EXTRACT] Extracting backup data into temporary folder ($tempDataDir)..." -ForegroundColor Cyan
  python (Join-Path $PSScriptRoot "extract_backup_data.py") --backup $DbBackupPath --out-dir $tempDataDir --max-notifications $MaxNotifications
  if ($LASTEXITCODE -ne 0) { throw "STOP: Backup extraction failed." }

  # Stage 3: Reset public + auth on yxlxaipkeofmnlqkgllm
  Invoke-StepSql -FilePath (Join-Path $PSScriptRoot "01_reset_public_and_auth.sql") -Label "Step 01: Atomic Reset (public + auth)" -WithResetGuard

  # Stage 4: Create unified tables, views, and core functions (BEFORE triggers/RLS)
  Invoke-StepSql -FilePath (Join-Path $RepoRoot "supabase\rebuild\01_base_tables_constraints_indexes.sql") -Label "Step 02a: Base Tables, Constraints & Indexes"
  Invoke-StepSql -FilePath (Join-Path $RepoRoot "supabase\rebuild\02_views.sql")                           -Label "Step 02b: Compatibility Views"
  Invoke-StepSql -FilePath (Join-Path $RepoRoot "supabase\rebuild\03_core_functions_and_rpcs.sql")         -Label "Step 02c: Core Functions & Production RPCs"

  # Stage 5: Load restored Auth + Public data in FK order (triggers not yet attached!)
  Invoke-StepSql -FilePath (Join-Path $tempDataDir "data_01_auth.sql")                   -Label "Step 03a: Restore auth.users (22) & auth.identities (22)"
  Invoke-StepSql -FilePath (Join-Path $tempDataDir "data_02_core_public.sql")            -Label "Step 03b: Restore Core Public Data (Clinics, Doctors, Scans, Appointments, Payments)"
  Invoke-StepSql -FilePath (Join-Path $tempDataDir "data_03_audit_and_recent_notifs.sql") -Label "Step 03c: Restore Audit Logs & Recent Notifications ($MaxNotifications)"

  # Stage 6: Apply 11 ordered feature/security migrations + triggers + RLS + compat patch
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
  foreach ($m in $featureMigrations) {
    Invoke-StepSql -FilePath (Join-Path $RepoRoot $m) -Label "Step 04 Overlay: $(Split-Path $m -Leaf)"
  }
  Invoke-StepSql -FilePath (Join-Path $RepoRoot "supabase\rebuild\04_feature_overlay_order_and_extras.sql") -Label "Step 04 Extras: Test-Mode Payment RPC"
  Invoke-StepSql -FilePath (Join-Path $RepoRoot "supabase\rebuild\05_triggers.sql")                        -Label "Step 05: Attach Auth & Public Triggers"
  Invoke-StepSql -FilePath (Join-Path $RepoRoot "supabase\rebuild\06_rls_policies_and_grants.sql")         -Label "Step 06a: Hardened RLS & Grants"
  Invoke-StepSql -FilePath (Join-Path $PSScriptRoot "03b_fix_rls_compat.sql")                              -Label "Step 06b: RLS Compatibility & Lockdown Patch (F1/F2/F4)"

  # Stage 7: Storage buckets/policies + rewrite 17 old project URLs
  Invoke-StepSql -FilePath (Join-Path $RepoRoot "supabase\rebuild\07_storage_buckets_and_policies.sql")    -Label "Step 07a: Storage Buckets & Policies"
  Invoke-StepSql -FilePath (Join-Path $PSScriptRoot "04_rewrite_storage_urls.sql")                         -Label "Step 07b: Rewrite Stored Storage URLs -> yxlxaipkeofmnlqkgllm"

  # Stage 8: Upload 127 Storage files from zip via Storage API
  if (-not $SkipStorageUpload) {
    Assert-TargetProjectRef -StageLabel "Step 08: Upload 127 Storage Files"
    if ($DryRun) {
      python (Join-Path $PSScriptRoot "05_upload_storage_backup.py") --zip $StorageZipPath --dry-run
    } else {
      python (Join-Path $PSScriptRoot "05_upload_storage_backup.py") --zip $StorageZipPath
    }
    if ($LASTEXITCODE -ne 0) { throw "STOP: Storage upload failed." }
  }

  # Stage 9: Read-only validation
  Invoke-StepSql -FilePath (Join-Path $PSScriptRoot "06_validate_presentation_restore.sql") -Label "Step 09: Post-Restore Read-Only Validation" -ReadOnly
} finally {
  # Always remove temporary extracted auth/data SQL files from TEMP
  if (Test-Path $tempDataDir) {
    Remove-Item -Path $tempDataDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "[CLEANUP] Removed temporary extracted data folder." -ForegroundColor DarkGray
  }
}

Write-Host "`n[COMPLETE] Presentation recovery finished on $ExpectedTargetRef." -ForegroundColor Green
