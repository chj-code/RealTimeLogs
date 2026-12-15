"""Transactional text-only editing of existing Dart translations (macOS desktop)."""
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys


def semantic(entry):
    return {k: v for k, v in entry.items() if k != 'source'}


def templates(values, entry):
    names = set(entry.get('parameterNames', []))
    expected = {'zh', 'one', 'other'} if entry['mode'] == 'plural' else {'zh', 'en'}
    if set(values) != expected or any(not isinstance(v, str) for v in values.values()):
        raise ValueError('编辑字段不匹配')
    result = {}
    for field, value in values.items():
        parts, pos = [], 0
        for match in re.finditer(r'\{\{([^{}]+)\}\}', value):
            if match.start() > pos:
                parts.append({'text': value[pos:match.start()]})
            name = match[1]
            if name not in names:
                raise ValueError(f'未知参数：{name}；参数不可新增或重命名')
            parts.append({'parameter': name})
            pos = match.end()
        if pos < len(value):
            parts.append({'text': value[pos:]})
        result[field] = parts
    if not values['zh'].strip():
        raise ValueError('中文不能为空')
    # Match the project's own parameter contract; final extractor validates again.
    used = set().union(*({p['parameter'] for p in ps if 'parameter' in p} for ps in result.values()))
    for field, parts in result.items():
        if values[field] and {p['parameter'] for p in parts if 'parameter' in p} != used:
            raise ValueError('中英文参数不一致')
    if entry.get('countParameter'):
        used.add(entry['countParameter'])
    if used != names:
        raise ValueError('不能移除现有参数')
    return result


def read_source(path):
    with path.open(encoding='utf-8', newline='') as stream:
        return stream.read()


def atomic(path, text):
    temp = path.with_name(path.name + '.fac-edit.tmp')
    with temp.open('w', encoding='utf-8', newline='') as stream:
        stream.write(text)
        stream.flush()
        os.fsync(stream.fileno())
    if path.exists():
        os.chmod(temp, path.stat().st_mode)
    os.replace(temp, path)


def safe_path(root, relative):
    path = (root / relative).resolve()
    if not path.is_relative_to(root) or path.suffix != '.dart':
        raise ValueError('翻译文件不在项目内')
    return path


def recover(root, journal):
    if not journal.exists():
        return
    files = json.loads(journal.read_text(encoding='utf-8'))
    # Refuse to overwrite third-party changes during recovery.
    for relative, texts in files.items():
        current = read_source(safe_path(root, relative))
        if current not in (texts['before'], texts['after']):
            raise ValueError(f'存在中断保存且文件被外部修改，请人工核对备份：{journal}')
    for relative, texts in files.items():
        atomic(safe_path(root, relative), texts['before'])
    journal.unlink()


def flatten_parts(parts):
    return ''.join(
        '${' + part['parameter'] + '}' if 'parameter' in part else part.get('text', '')
        for part in parts
    )


def with_templates(entry, desired_templates):
    updated = json.loads(json.dumps(entry))
    updated['templates'] = desired_templates
    updated['zh'] = flatten_parts(desired_templates['zh'])
    if entry.get('mode') == 'plural':
        updated['plural'] = {
            'one': flatten_parts(desired_templates['one']),
            'other': flatten_parts(desired_templates['other']),
        }
    else:
        updated['en'] = flatten_parts(desired_templates['en'])
    return updated


def save(root, changes, sdk=None, baseline=None, verify=True):
    """Write translation edits.

    baseline: optional in-memory entries from the desktop host; skips the first
    full project extract (used by direct auto-sync).
    verify: when False, skip the post-write full extract and merge templates into
    baseline/current entries. Manual sync keeps verify=True for safety.
    """
    root = Path(root).resolve()
    spec = importlib.util.spec_from_file_location('fac_project_dart_source', root / 'tool/l10n/dart_source.py')
    source = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(source)
    storage = root / '.dart_tool/fac_translation_edit'
    storage.mkdir(parents=True, exist_ok=True)
    with (storage / 'lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        journal = storage / 'pending.json'
        recover(root, journal)
        if baseline is not None:
            entries = baseline
            current = {'format': 2, 'entries': entries}
        else:
            current = source.extract(root, sdk)
            entries = current['entries']
        groups, desired, seen = {}, {}, set()
        for change in changes:
            key, base, values = change['key'], change['base'], change['values']
            if key in seen:
                raise ValueError('重复编辑条目')
            seen.add(key)
            entry = entries.get(key)
            if not entry or semantic(entry) != semantic(base) or entry['source']['file'] != base['source']['file']:
                raise ValueError(f'{key} 已被外部修改、移动或删除；请刷新后处理冲突，草稿已保留')
            relative = entry['source']['file']
            path = safe_path(root, relative)
            content = read_source(path)
            # Fast auto-sync still reads the live file; refuse when it no longer
            # contains the expected method name near the remembered location.
            method_name = key.rsplit('.', 1)[-1]
            if f'{method_name}(' not in content and f'{method_name} (' not in content:
                raise ValueError(f'{key} 源文件中找不到对应方法，请刷新后重试；草稿已保留')
            group = groups.setdefault(relative, {'file': relative, 'content': content, 'edits': []})
            desired[key] = templates(values, entry)
            group['edits'].append({
                'key': key,
                'line': entry['source']['line'],
                'templates': desired[key],
            })
        if not groups:
            return current
        dart, packages = source.flutter_sdk(root, sdk)
        result = subprocess.run([str(dart), f'--packages={packages}', str(Path(__file__).with_name('patch.dart'))],
            input=json.dumps(list(groups.values()), ensure_ascii=False), text=True,
            encoding='utf-8', capture_output=True, timeout=120)
        if result.returncode:
            raise ValueError(result.stderr or 'Dart 修改校验失败')
        patched = json.loads(result.stdout)
        backup = {name: {'before': groups[name]['content'], 'after': text} for name, text in patched.items()}
        atomic(journal, json.dumps(backup, ensure_ascii=False))
        try:
            for relative, texts in backup.items():
                path = safe_path(root, relative)
                if read_source(path) != texts['before']:
                    raise ValueError('保存期间源文件发生变化')
                atomic(path, texts['after'])
            if not verify:
                # Still spot-check edited keys by method name after a fast write.
                for key, template in desired.items():
                    entry = entries[key]
                    relative = entry['source']['file']
                    method_name = key.rsplit('.', 1)[-1]
                    after = backup[relative]['after']
                    if f'{method_name}(' not in after and f'{method_name} (' not in after:
                        raise ValueError(f'{key} 写回后方法丢失')
                merged = {key: with_templates(entry, desired[key]) if key in desired else entry
                          for key, entry in json.loads(json.dumps(entries)).items()}
                journal.unlink()
                return {'format': 2, 'entries': merged}
            verified = source.extract(root, sdk)
            if set(verified['entries']) != set(entries):
                raise ValueError('保存后条目集合变化')
            for key, entry in verified['entries'].items():
                if key in desired:
                    if entry['templates'] != desired[key]:
                        raise ValueError(f'{key} 写回内容核对失败')
                elif semantic(entry) != semantic(entries[key]):
                    raise ValueError(f'{key} 非目标条目发生变化')
            journal.unlink()
            return verified
        except BaseException:
            recover(root, journal)
            raise


if __name__ == '__main__':
    try:
        payload = json.load(sys.stdin)
        print(json.dumps(save(
            payload['root'],
            payload['changes'],
            payload.get('sdk'),
            baseline=payload.get('baseline'),
            verify=payload.get('verify', True),
        ), ensure_ascii=False))
    except Exception as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
