#!/usr/bin/env python3
import argparse, glob, os, re, struct, subprocess, sys

MODULE_NAME_LEN = 56

def parse_symvers(path):
    crcs = {}
    with open(path, 'r', errors='replace') as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith('#'):
                continue
            parts = line.split()
            if len(parts) < 2:
                continue
            try:
                crc = int(parts[0], 16)
            except ValueError:
                continue
            crcs[parts[1]] = crc
    return crcs

def parse_ko_versions(path):
    d = open(path, 'rb').read()
    if d[:4] != b'\x7fELF' or d[4] != 2:
        return {}
    e_shoff = struct.unpack_from('<Q', d, 0x28)[0]
    e_shentsize = struct.unpack_from('<H', d, 0x3a)[0]
    e_shnum = struct.unpack_from('<H', d, 0x3c)[0]
    e_shstrndx = struct.unpack_from('<H', d, 0x3e)[0]
    def sh(i):
        return struct.unpack_from('<IIQQQQIIQQ', d, e_shoff + i * e_shentsize)
    shstr = sh(e_shstrndx)
    shstr_base = shstr[4]
    out = {}
    for i in range(e_shnum):
        s = sh(i)
        name = d[shstr_base + s[0]:shstr_base + s[0] + 64].split(b'\0')[0]
        if name != b'__versions':
            continue
        entsize = s[9] or (8 + MODULE_NAME_LEN)
        count = s[5] // entsize
        base = s[4]
        for j in range(count):
            off = base + j * entsize
            crc = struct.unpack_from('<Q', d, off)[0]
            sym = d[off + 8:off + entsize].split(b'\0')[0].decode('utf-8', 'replace')
            if not sym:
                continue
            if sym in out and out[sym] != crc:
                print(f'  warning: conflicting CRC for {sym} in {path}', file=sys.stderr)
            out[sym] = crc
    return out

def module_exports(paths, nm='nm'):
    exports = set()
    for p in paths:
        try:
            out = subprocess.run([nm, p], capture_output=True, text=True, timeout=60)
        except Exception as e:
            print(f'  warning: nm failed for {p}: {e}', file=sys.stderr)
            continue
        for line in out.stdout.splitlines():
            m = re.search(r'\b(__ksymtab_gpl_|__ksymtab_)(\S+)$', line)
            if m:
                exports.add(m.group(2))
    return exports

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--symvers', required=True)
    ap.add_argument('--modules', required=True)
    ap.add_argument('--max-list', type=int, default=30)
    ap.add_argument('--nm', default='nm')
    args = ap.parse_args()

    kernel = parse_symvers(args.symvers)
    print(f'kernel exported symbols in symvers: {len(kernel)}')

    files = sorted(glob.glob(os.path.join(args.modules, '**', '*.ko'), recursive=True))
    expected = {}
    origin = {}
    for f in files:
        for sym, crc in parse_ko_versions(f).items():
            if sym in expected and expected[sym] != crc:
                print(f'  warning: modules disagree on {sym}: {origin[sym]} vs {f}', file=sys.stderr)
            expected.setdefault(sym, crc)
            origin.setdefault(sym, f)
    print(f'modules: {len(files)}, referenced symbols: {len(expected)}')

    missing = sorted(s for s in expected if s not in kernel)
    mismatch = sorted(s for s in expected if s in kernel and kernel[s] != expected[s])
    exports = module_exports(files, args.nm)
    missing_vmlinux = [s for s in missing if s not in exports]
    missing_module = [s for s in missing if s in exports]
    print(f'missing from vmlinux: {len(missing)} ({len(missing_module)} provided by other modules, {len(missing_vmlinux)} truly missing)')
    print(f'crc mismatch: {len(mismatch)}, ok: {len(expected) - len(missing) - len(mismatch)}')

    if 'module_layout' in expected:
        ml = expected['module_layout']
        print(f'module_layout expected={ml:#x} kernel={kernel.get("module_layout", -1):#x} '
              f'{"OK" if kernel.get("module_layout") == ml else "MISMATCH"}')

    if missing_vmlinux:
        print('truly missing symbols (first {}):'.format(args.max_list))
        for s in missing_vmlinux[:args.max_list]:
            print(f'  {s}  (needed by {os.path.basename(origin[s])})')
    if mismatch:
        print('crc mismatches (first {}):'.format(args.max_list))
        for s in mismatch[:args.max_list]:
            print(f'  {s}  expected={expected[s]:#x} got={kernel[s]:#x}  ({os.path.basename(origin[s])})')

    return 1 if (missing_vmlinux or mismatch) else 0

if __name__ == '__main__':
    sys.exit(main())
