"""
DermAI Presentation Recovery — Local Backup Data Extractor (Zero Secrets Stored in Repo)
========================================================================================
Reads C:\\Users\\julia\\Downloads\\db_cluster-01-12-2026@10-06-26.backup.gz in STRICT
READ-ONLY mode and emits pure, transaction-wrapped SQL INSERT statements into a
caller-specified temporary output directory (e.g. $env:TEMP), split into small
chunks safe for `npx supabase db query -f`.

- Preserves auth.users (22 rows, incl. bcrypt hash) & auth.identities (22 rows).
- Skips auth.sessions / auth.refresh_tokens / auth.flow_state (old JWTs invalid).
- Skips cron.job & cron.job_run_details (old project URLs & secrets).
- Skips storage.objects (populated cleanly via Storage API upload of the 127 files).
- Loads all 22 core public tables in strict foreign-key dependency order BEFORE
  triggers/RLS are enabled (no superuser `session_replication_role` required!).
- Caps public.user_notification to the most recent N rows (default 500, ordered by
  created_at DESC) instead of 71,420 legacy rows (~76 MB) so recovery finishes in
  seconds and presentation UI stays fast.
"""

import argparse
import gzip
import os
import re
import sys

# Strict FK-safe topological order for populated tables in the Dec 1 production backup
ORDERED_TABLES = [
    # 1. Auth (triggers dropped in Step 01)
    'auth.users',
    'auth.identities',
    # 2. Reference / lookup tables
    'public.skin_condition',
    'public.specializations',
    'public.plan',
    'public.plan_feature',
    # 3. Users & Clinics
    'public."user"',
    'public.clinic',
    'public.clinic_operating_hours',
    'public.clinic_photo',
    'public.clinic_service_offered',
    'public.clinic_doctor',
    'public.doctor_specializations',
    # 4. Clinical AI scans & Appointments
    'public.ai_scan_result',
    'public.ai_skin_answer',
    'public.patient_appointment',
    # 5. Subscriptions, Payments & Support
    'public.user_plan_subscription',
    'public.subscription_expiry_delivery',
    'public.subscription_expiry_reminder',
    'public.user_payment',
    'public.checkout_attempt_log',
    'public.paymongo_webhook_event',
    'public.email_outbox',
    'public.user_support_ticket',
    # 6. Audit logs & recent notifications
    'public.system_audit_log',
    'public.user_notification',
]

def unescape_copy_field(val: str):
    if val == r'\N':
        return None
    out = []
    i = 0
    n = len(val)
    while i < n:
        ch = val[i]
        if ch == '\\' and i + 1 < n:
            nxt = val[i + 1]
            mapping = {
                'b': '\b', 'f': '\f', 'n': '\n', 'r': '\r',
                't': '\t', 'v': '\v', '\\': '\\',
            }
            if nxt in mapping:
                out.append(mapping[nxt])
                i += 2
                continue
        out.append(ch)
        i += 1
    return ''.join(out)

def sql_literal(val):
    if val is None:
        return 'NULL'
    # Escape single quotes and NUL bytes safely
    safe = val.replace('\x00', '').replace("'", "''")
    return f"'{safe}'"

def extract_backup(gz_path: str, out_dir: str, max_notifications: int = 500):
    if not os.path.isfile(gz_path):
        raise FileNotFoundError(f"Backup file not found: {gz_path}")
    os.makedirs(out_dir, exist_ok=True)

    target_set = set(ORDERED_TABLES)
    table_cols = {}
    table_rows = {}
    in_copy = None

    with gzip.open(gz_path, 'rt', encoding='utf-8', errors='replace') as f:
        for line in f:
            if in_copy is not None:
                if line.strip() == r'\.':
                    in_copy = None
                else:
                    table_rows[in_copy].append(line.rstrip('\n').split('\t'))
                continue
            m = re.match(r'^COPY\s+([^\s(]+)\s*\(([^)]+)\)\s+FROM stdin;', line)
            if m and m.group(1) in target_set:
                in_copy = m.group(1)
                table_cols[in_copy] = [c.strip() for c in m.group(2).split(',')]
                table_rows[in_copy] = []

    # Cap user_notification to latest `max_notifications` rows by created_at DESC
    if 'public.user_notification' in table_rows and max_notifications >= 0:
        cols = [c.strip('"') for c in table_cols['public.user_notification']]
        if 'created_at' in cols:
            idx_ct = cols.index('created_at')
            table_rows['public.user_notification'].sort(
                key=lambda r: '' if r[idx_ct] == r'\N' else r[idx_ct],
                reverse=True,
            )
        table_rows['public.user_notification'] = table_rows['public.user_notification'][:max_notifications]

    # Split into 3 clean SQL files so every file stays well under Management API payload limits
    groups = [
        ('data_01_auth.sql', ['auth.users', 'auth.identities']),
        ('data_02_core_public.sql', [
            'public.skin_condition', 'public.specializations', 'public.plan', 'public.plan_feature',
            'public."user"', 'public.clinic', 'public.clinic_operating_hours', 'public.clinic_photo',
            'public.clinic_service_offered', 'public.clinic_doctor', 'public.doctor_specializations',
            'public.ai_scan_result', 'public.ai_skin_answer', 'public.patient_appointment',
            'public.user_plan_subscription', 'public.subscription_expiry_delivery',
            'public.subscription_expiry_reminder', 'public.user_payment',
            'public.checkout_attempt_log', 'public.paymongo_webhook_event',
            'public.email_outbox', 'public.user_support_ticket',
        ]),
        ('data_03_audit_and_recent_notifs.sql', [
            'public.system_audit_log', 'public.user_notification',
        ]),
    ]

    summary = []
    for fname, tbl_list in groups:
        out_path = os.path.join(out_dir, fname)
        with open(out_path, 'w', encoding='utf-8', newline='\n') as out:
            out.write('BEGIN;\n')
            for tbl in tbl_list:
                rows = table_rows.get(tbl, [])
                if not rows:
                    continue
                cols_sql = ', '.join(table_cols[tbl])
                out.write(f'-- {tbl}: {len(rows)} rows\n')
                for r in rows:
                    vals = [sql_literal(unescape_copy_field(v)) for v in r]
                    out.write(f'INSERT INTO {tbl} ({cols_sql}) VALUES ({", ".join(vals)}) ON CONFLICT DO NOTHING;\n')
                summary.append((fname, tbl, len(rows)))
            out.write('COMMIT;\n')

    for fname, tbl, cnt in summary:
        print(f'  [{fname}] {tbl}: {cnt} rows')

if __name__ == '__main__':
    ap = argparse.ArgumentParser()
    ap.add_argument('--backup', default=r'C:\Users\julia\Downloads\db_cluster-01-12-2026@10-06-26.backup.gz')
    ap.add_argument('--out-dir', required=True)
    ap.add_argument('--max-notifications', type=int, default=500)
    args = ap.parse_args()
    extract_backup(args.backup, args.out_dir, args.max_notifications)
