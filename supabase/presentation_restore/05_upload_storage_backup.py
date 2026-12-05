"""
DermAI Presentation Recovery — Storage Backup Uploader (127 Files via Storage API)
==================================================================================
Reads C:\\Users\\julia\\Downloads\\yxteeadjgavejpiriewj.storage.zip (READ-ONLY) and
uploads all 127 files into https://yxlxaipkeofmnlqkgllm.supabase.co Storage buckets
via the official Supabase Storage REST API so both S3 objects and storage.objects
metadata stay 100% consistent.

Requires environment variable at runtime (never hardcoded):
  SUPABASE_SERVICE_ROLE_KEY  (service_role key for yxlxaipkeofmnlqkgllm ONLY)
"""

import argparse
import mimetypes
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
import zipfile

ALLOWED_TARGET_REF = 'yxlxaipkeofmnlqkgllm'
TARGET_BASE_URL = f'https://{ALLOWED_TARGET_REF}.supabase.co'

def upload_storage_zip(zip_path: str, dry_run: bool = False):
    if not os.path.isfile(zip_path):
        raise FileNotFoundError(f'Storage backup zip not found: {zip_path}')

    service_key = os.environ.get('SUPABASE_SERVICE_ROLE_KEY', '').strip()
    if not dry_run and not service_key:
        raise RuntimeError('Missing SUPABASE_SERVICE_ROLE_KEY environment variable for yxlxaipkeofmnlqkgllm.')

    uploaded = 0
    failed = []
    with zipfile.ZipFile(zip_path, 'r') as zf:
        infos = [i for i in zf.infolist() if not i.is_dir()]
        print(f'Found {len(infos)} files in {zip_path} -> target {TARGET_BASE_URL}')
        for info in infos:
            parts = info.filename.split('/')
            # Archive layout: yxteeadjgavejpiriewj/<bucket>/<object_path>
            if len(parts) < 3 or parts[0] != 'yxteeadjgavejpiriewj':
                print(f'  [SKIP] Unexpected path format: {info.filename}')
                continue
            bucket = parts[1]
            obj_path = '/'.join(parts[2:])
            ctype = mimetypes.guess_type(obj_path)[0] or 'application/octet-stream'

            if dry_run:
                uploaded += 1
                continue

            encoded_path = '/'.join(urllib.parse.quote(seg, safe='') for seg in parts[2:])
            url = f'{TARGET_BASE_URL}/storage/v1/object/{bucket}/{encoded_path}'
            data = zf.read(info.filename)
            req = urllib.request.Request(
                url,
                data=data,
                method='POST',
                headers={
                    'Authorization': f'Bearer {service_key}',
                    'apikey': service_key,
                    'Content-Type': ctype,
                    'x-upsert': 'true',
                },
            )
            try:
                with urllib.request.urlopen(req, timeout=60) as resp:
                    if resp.status in (200, 201):
                        uploaded += 1
                    else:
                        failed.append((f'{bucket}/{obj_path}', f'HTTP {resp.status}'))
            except urllib.error.HTTPError as e:
                body = e.read().decode('utf-8', errors='replace')[:200]
                failed.append((f'{bucket}/{obj_path}', f'HTTP {e.code}: {body}'))
            except Exception as e:
                failed.append((f'{bucket}/{obj_path}', str(e)))

    mode = 'DRY-RUN' if dry_run else 'UPLOADED'
    print(f'[{mode}] {uploaded}/{len(infos)} files processed. Failures: {len(failed)}')
    for path, err in failed[:20]:
        print(f'  FAIL: {path} -> {err}')
    if failed:
        sys.exit(1)

if __name__ == '__main__':
    ap = argparse.ArgumentParser()
    ap.add_argument('--zip', default=r'C:\Users\julia\Downloads\yxteeadjgavejpiriewj.storage.zip')
    ap.add_argument('--dry-run', action='store_true')
    args = ap.parse_args()
    upload_storage_zip(args.zip, dry_run=args.dry_run)
