#!/usr/bin/env python3
"""Export only the locally approved accounts; publish a dedicated Pages branch."""
import argparse
import datetime as dt
import fcntl
import json
import math
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
CONFIG = Path.home() / '.config/usage-bar'
CACHE = Path.home() / 'Library/Caches/TokenDeck-preview'
REPO = 'https://github.com/NBStarry/TokenDeck.git'

ALLOWED_ROOT_FILES = frozenset({
    'index.html',
    'favicon.ico',
    'favicon.png',
    'favicon.svg',
    'robots.txt',
})
ALLOWED_STATIC_DIRS = frozenset({'assets', '_app', 'icons'})
ALLOWED_ASSET_SUFFIXES = frozenset({
    '.js', '.mjs', '.css', '.svg', '.png', '.ico', '.webp', '.woff', '.woff2', '.ttf',
})
APPROVED_PUBLIC_IDS = frozenset({'codex-1', 'deepseek'})
APPROVED_TOP_KEYS = frozenset({'schemaVersion', 'mode', 'capturedAt', 'publishedAt', 'services'})
FORBIDDEN_TOKENS = ('"routing"', 'antigravity', 'openrouter')


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise ValueError(f'Unexpected redirect ({code})')


def parse_stamp(value):
    if not isinstance(value, str):
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.replace('Z', '+00:00'))
        if parsed.tzinfo is None:
            return None
        utc = parsed.astimezone(dt.timezone.utc)
        return utc, utc.isoformat().replace('+00:00', 'Z')
    except ValueError:
        return None


def stamp(value):
    parsed = parse_stamp(value)
    return parsed[1] if parsed is not None else None


def number(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise ValueError('Invalid numeric usage')
    return value


def count(value):
    result = number(value)
    if result < 0 or int(result) != result:
        raise ValueError('Invalid count')
    return int(result)


def clean_usage(raw, kind):
    if not isinstance(raw, dict):
        raise ValueError('Invalid usage object')
    result = {'windows': [], 'plan': None, 'balance': None}
    if kind == 'codexWham':
        if raw.get('plan') in ('Free', 'Plus', 'Pro', 'Team', 'Business', 'Enterprise', 'Edu'):
            result['plan'] = raw['plan']
        for window in raw.get('windows', []):
            if not isinstance(window, dict) or window.get('label') not in ('周', '5 小时'):
                continue
            result['windows'].append({
                'label': window['label'],
                'pct': number(window['pct']),
                'resetAt': stamp(window.get('resetAt')),
            })
        credits = raw.get('resetCredits')
        if isinstance(credits, dict):
            safe = {'availableCount': count(credits['availableCount'])}
            if credits.get('applicableCount') is not None:
                safe['applicableCount'] = count(credits['applicableCount'])
            if isinstance(credits.get('credits'), list):
                safe['credits'] = [
                    {'expiresAt': stamp(c.get('expiresAt')), 'applicable': c.get('applicable') is True}
                    for c in credits['credits']
                    if isinstance(c, dict)
                ]
            result['resetCredits'] = safe
    else:
        info = raw.get('apiInfo', {})
        if not isinstance(info, dict):
            raise ValueError('Missing DeepSeek apiInfo')
        balances = []
        for balance in info.get('balances', []):
            if not isinstance(balance, dict) or balance.get('currency') not in ('CNY', 'USD'):
                raise ValueError('Unsupported currency')
            balances.append({
                'currency': balance['currency'],
                **{k: number(balance[k]) for k in ('total', 'toppedUp', 'granted')},
            })
        if not balances:
            raise ValueError('Missing DeepSeek balance')
        result['apiInfo'] = {'balances': balances}
        if isinstance(info.get('isAvailable'), bool):
            result['apiInfo']['isAvailable'] = info['isAvailable']
    return result


def assert_safe_public_payload(payload):
    """Fail-closed invariant ensuring routing and antigravity-* never leak into public exports."""
    if not isinstance(payload, dict):
        raise ValueError('Public payload must be an object')
    if 'routing' in payload or not set(payload.keys()).issubset(APPROVED_TOP_KEYS):
        raise ValueError('Forbidden top-level key in public payload')
    services = payload.get('services')
    if not isinstance(services, list) or len(services) != len(APPROVED_PUBLIC_IDS):
        raise ValueError('Public payload must contain exactly two approved services')
    exported_ids = set()
    for svc in services:
        if not isinstance(svc, dict) or 'routing' in svc:
            raise ValueError('Invalid service entry in public payload')
        cfg = svc.get('config')
        if not isinstance(cfg, dict):
            raise ValueError('Missing service config in public payload')
        sid = cfg.get('id')
        if not isinstance(sid, str) or sid not in APPROVED_PUBLIC_IDS or sid.lower().startswith('antigravity'):
            raise ValueError('Unapproved service ID in public payload')
        exported_ids.add(sid)
        usage = (svc.get('status') or {}).get('usage') or {}
        if not isinstance(usage, dict) or 'routing' in usage:
            raise ValueError('Invalid usage in public payload')
        api_info = usage.get('apiInfo')
        if isinstance(api_info, dict) and 'openRouter' in api_info:
            raise ValueError('Forbidden openRouter field in public payload')
    if exported_ids != APPROVED_PUBLIC_IDS:
        raise ValueError('Approved public service set mismatch')
    encoded = json.dumps(payload, ensure_ascii=False, allow_nan=False).lower()
    for token in FORBIDDEN_TOKENS:
        if token in encoded:
            raise ValueError(f'Forbidden token detected in public payload: {token}')


def sanitize(snapshot, selection):
    if not isinstance(snapshot, dict) or not isinstance(snapshot.get('services'), list):
        raise ValueError('Invalid relay snapshot')
    if not isinstance(selection, dict):
        raise ValueError('Invalid preview selection')
    codex_id = selection.get('codexServiceID')
    if not isinstance(codex_id, str) or not codex_id or codex_id.lower().startswith('antigravity'):
        raise ValueError('Invalid codexServiceID selection')

    selected = [
        ('codexWham', codex_id, 'codex-1', 'Codex · 个人账号', '#10A37F'),
        ('deepseek', 'deepseek', 'deepseek', 'DeepSeek', '#4D6BFE'),
    ]
    services, dates = [], []
    for kind, source_id, public_id, title, accent in selected:
        matches = [
            s for s in snapshot['services']
            if isinstance(s, dict)
            and isinstance(s.get('config'), dict)
            and s['config'].get('id') == source_id
            and not str(s['config'].get('id', '')).lower().startswith('antigravity')
            and s['config'].get('fetcher') == kind
        ]
        if len(matches) != 1:
            raise ValueError('Approved service missing or ambiguous; no fallback allowed')
        raw = matches[0].get('status')
        if not isinstance(raw, dict):
            raise ValueError('Approved service status invalid')
        state = raw.get('kind')
        if state not in ('ok', 'stale'):
            raise ValueError('Approved service has no usage; keep previously published snapshot')
        date_key = 'fetchedAt' if state == 'ok' else 'cachedAt'
        parsed_date = parse_stamp(raw.get(date_key))
        if parsed_date is None:
            raise ValueError('Missing usage timestamp')
        dates.append(parsed_date)
        status = {'kind': state, date_key: parsed_date[1], 'usage': clean_usage(raw.get('usage'), kind)}
        if state == 'stale':
            status['error'] = '上次数据'
        display = {
            k: True
            for k in ('plan', 'fiveHour', 'weekly', 'resetCountdown', 'updatedAt', 'balance', 'used', 'requestCount')
        }
        display['models'] = False
        services.append({
            'config': {
                'id': public_id,
                'title': title,
                'accent': accent,
                'fetcher': kind,
                'category': 'subscription' if kind == 'codexWham' else 'apiUsage',
                'enabled': True,
                'credentialFile': None,
                'display': display,
            },
            'status': status,
            'isCurrentAccount': False,
        })

    # 按真实 UTC datetime 比较而非字符串字典序,修复小数秒(.500000Z < Z)误判。
    captured_at = min(dates, key=lambda item: item[0])[1]
    published_at = dt.datetime.now(dt.timezone.utc).isoformat().replace('+00:00', 'Z')
    output = {
        'schemaVersion': 1,
        'mode': 'live',
        'capturedAt': captured_at,
        'publishedAt': published_at,
        'services': services,
    }
    assert_safe_public_payload(output)
    return output


def copy_preview_assets(build: Path, target: Path):
    """Copy only whitelisted static preview files; reject symlinks, dotfiles, JSON, and source maps."""
    build_root = build.resolve()
    if not build_root.is_dir():
        raise ValueError('Build the preview first')
    index_src = build_root / 'index.html'
    if not index_src.is_file() or index_src.is_symlink():
        raise ValueError('Build the preview first')

    target.mkdir(parents=True, exist_ok=True)
    for entry in sorted(build_root.iterdir()):
        if entry.is_symlink() or entry.name.startswith('.'):
            continue
        if entry.is_file():
            if entry.name in ALLOWED_ROOT_FILES:
                shutil.copyfile(entry, target / entry.name)
            continue
        if entry.is_dir() and entry.name in ALLOWED_STATIC_DIRS:
            for dirpath, dirnames, filenames in os.walk(entry, followlinks=False):
                cur_dir = Path(dirpath)
                # 剪枝隐藏目录与符号链接目录
                dirnames[:] = sorted(
                    d for d in dirnames
                    if not d.startswith('.') and not (cur_dir / d).is_symlink()
                )
                for fname in sorted(filenames):
                    if fname.startswith('.'):
                        continue
                    src = cur_dir / fname
                    if src.is_symlink() or not src.is_file():
                        continue
                    resolved = src.resolve()
                    try:
                        resolved.relative_to(build_root)
                    except ValueError:
                        continue
                    if src.suffix.lower() not in ALLOWED_ASSET_SUFFIXES:
                        continue
                    rel = src.relative_to(build_root)
                    dst = target / rel
                    dst.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copyfile(src, dst)

    if not (target / 'index.html').is_file():
        raise ValueError('Missing index.html after whitelisted asset copy')


def read_local():
    relay = json.loads((CONFIG / 'relay.json').read_text())
    port = relay['port']
    if type(port) is not int or not 1 <= port <= 65535:
        raise ValueError('Invalid relay port')
    request = urllib.request.Request(
        f'http://127.0.0.1:{port}/usage',
        headers={'Authorization': 'Bearer ' + relay['secret']},
    )
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirectHandler())
    with opener.open(request, timeout=10) as response:
        snapshot = json.load(response)
    return sanitize(snapshot, json.loads((CONFIG / 'preview.json').read_text()))


def run(*args, cwd=None, input=None):
    result = subprocess.run(args, cwd=cwd, input=input, text=True, capture_output=True, timeout=90)
    if result.returncode:
        # Git/HTTP output is deliberately not copied to public files or scheduler logs.
        raise RuntimeError('Command failed: ' + args[0])
    return result.stdout.strip()


def publish(data):
    assert_safe_public_payload(data)
    build = ROOT / 'tauri/build-preview'
    if not (build / 'index.html').is_file():
        raise ValueError('Build the preview first')
    # Copy only whitelisted files from this dedicated static build. Never copy arbitrary files or symlinks.
    with tempfile.TemporaryDirectory(prefix='publish-', dir=CACHE) as directory:
        target = Path(directory)
        copy_preview_assets(build, target)
        (target / 'usage.json').write_text(json.dumps(data, ensure_ascii=False, allow_nan=False) + '\n')
        (target / '.nojekyll').touch()
        run('git', 'init', '-q', '-b', 'gh-pages', cwd=target)
        run('git', 'remote', 'add', 'origin', REPO, cwd=target)
        existing = run('git', 'ls-remote', 'origin', 'refs/heads/gh-pages', cwd=target)
        parent = None
        if existing:
            run('git', 'fetch', '--quiet', '--depth=1', 'origin', 'gh-pages', cwd=target)
            parent = run('git', 'rev-parse', 'FETCH_HEAD', cwd=target)
            old_text = run('git', 'show', f'{parent}:usage.json', cwd=target)
            old = json.loads(old_text)
            old.pop('publishedAt', None)
            comparable = dict(data)
            comparable.pop('publishedAt', None)
            # The same sample may recur while the app sleeps; don't repeatedly publish it as fresh.
            if old == comparable:
                old_tree = run('git', 'rev-parse', f'{parent}^{{tree}}', cwd=target)
                (target / 'usage.json').write_text(old_text + '\n')
            else:
                old_tree = None
        else:
            old_tree = None
        run('git', 'add', '--all', cwd=target)
        tree = run('git', 'write-tree', cwd=target)
        if tree == old_tree:
            return 'Snapshot unchanged'
        args = ['git', '-c', 'user.name=TokenDeck Preview', '-c', 'user.email=preview@users.noreply.github.com', 'commit-tree', tree]
        if parent:
            args += ['-p', parent]
        commit = run(*args, input='Update approved usage preview\n', cwd=target)
        run('git', 'update-ref', 'refs/heads/gh-pages', commit, cwd=target)
        # Fast-forward only. A concurrent publisher cannot overwrite a newer branch head.
        run('git', 'push', '--quiet', 'origin', 'gh-pages:gh-pages', cwd=target)
        return 'Published approved preview snapshot'


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--output', type=Path, help='Write a sanitized local snapshot instead of publishing')
    args = parser.parse_args()
    CACHE.mkdir(parents=True, exist_ok=True)
    with (CACHE / 'publish.lock').open('w') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print('Publisher already running')
            return
        try:
            data = read_local()
            if args.output:
                assert_safe_public_payload(data)
                args.output.parent.mkdir(parents=True, exist_ok=True)
                tmp = args.output.with_name(f'.{args.output.name}.tmp.{os.getpid()}')
                tmp.write_text(json.dumps(data, ensure_ascii=False, allow_nan=False) + '\n')
                os.replace(tmp, args.output)
                print('Exported two approved services')
            else:
                print(publish(data))
        except Exception as error:
            print('Preview update failed; previous snapshot retained (' + type(error).__name__ + ')')
            raise SystemExit(1)


if __name__ == '__main__':
    main()
