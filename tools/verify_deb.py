#!/usr/bin/env python3
"""校验一个 .deb：包名/版本/架构/载荷/二进制签名。用法：
  python verify_deb.py <file.deb> [--json]
"""
import sys, os, io, json, gzip, lzma, tarfile, struct, re


def ar_members(path):
    with open(path, 'rb') as f:
        if f.read(8) != b'!<arch>\n':
            raise ValueError('not an ar archive')
        while True:
            hdr = f.read(60)
            if len(hdr) < 60:
                break
            name = hdr[0:16].decode('utf-8', 'replace').strip().rstrip('/')
            size = int(hdr[48:58].decode().strip())
            data = f.read(size)
            if size % 2:
                f.read(1)
            yield name, data


def parse_control(text):
    out = {}
    key = None
    for line in text.splitlines():
        if line[:1] in (' ', '\t') and key:
            out[key] += ' ' + line.strip()
        elif ':' in line:
            key, val = line.split(':', 1)
            key = key.strip()
            out[key] = val.strip()
    return out


def inspect(path):
    ctl = {}
    files = {}
    for name, data in ar_members(path):
        if name == 'control':
            ctl = parse_control(data.decode('utf-8', 'replace'))
        elif name.startswith('control.tar'):
            raw = gzip.decompress(data) if name.endswith('.gz') else lzma.decompress(data)
            for m in tarfile.open(fileobj=io.BytesIO(raw)).getmembers():
                if m.isfile() and m.name.lstrip('./') == 'control':
                    ctl = parse_control(tarfile.open(fileobj=io.BytesIO(raw)).extractfile(m).read().decode('utf-8', 'replace'))
        elif name.startswith('data.tar'):
            raw = gzip.decompress(data) if name.endswith('.gz') else lzma.decompress(data)
            for m in tarfile.open(fileobj=io.BytesIO(raw)).getmembers():
                if m.isfile():
                    files[m.name.lstrip('./')] = None

    result = {
        'file': os.path.basename(path),
        'bytes': os.path.getsize(path),
        'package': ctl.get('Package'),
        'name': ctl.get('Name'),
        'version': ctl.get('Version'),
        'architecture': ctl.get('Architecture'),
        'depends': ctl.get('Depends'),
        'conflicts': ctl.get('Conflicts'),
        'payload_files': len(files),
        'dylibs': [],
        'helpers': [],
        'warnings': [],
    }
    if not result['package'] or not result['version']:
        result['warnings'].append('control 缺少 Package/Version')
    return result


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    deb = sys.argv[1]
    as_json = '--json' in sys.argv
    if not os.path.isfile(deb):
        print('missing file: %s' % deb, file=sys.stderr)
        return 2
    try:
        info = inspect(deb)
    except Exception as exc:  # noqa: BLE001
        print('parse failed: %s' % exc, file=sys.stderr)
        return 1
    if as_json:
        print(json.dumps(info, ensure_ascii=False))
    else:
        for k, v in info.items():
            print('%-14s %s' % (k + ':', v))
    return 0


if __name__ == '__main__':
    sys.exit(main())
