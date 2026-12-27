#!/usr/bin/env python3
"""Package the host and complete worker sources for a local, offline build."""
import hashlib
import os
import re
import tempfile
import zipfile
from pathlib import Path


def package():
    base = Path(__file__).resolve().parent.parent
    # The installed TeX distribution may have changed since the build.
    # Read the worker's own selection and check it against the pinned list.
    pins = (base / 'Native/sources.txt').read_text().splitlines()
    native = base / 'Native' / os.environ.get('COSET_TEX_BUILD', '../.build/native')
    manifest = native / 'Notices/Source.txt'
    if manifest.is_file():
        pin = manifest.read_text().strip()
        if pin not in pins:
            raise SystemExit('Unknown source for this page worker. Rebuild with Native/build.sh.')
    else:
        # Legacy single-archive builds predate the worker manifest.
        candidates = [p for p in pins if (native / p.split()[1]).is_file()
                      or (base / 'Native' / p.split()[1]).is_file()]
        if len(candidates) != 1:
            raise SystemExit('Run Native/build.sh to identify the matching TeX Live source.')
        pin, = candidates
    digest, name = pin.split()
    if not re.fullmatch(r'texlive-[0-9]{8}-source[.]tar[.]xz', name):
        raise SystemExit('Unexpected source archive name.')
    original = native / name
    if not original.is_file():
        original = base / 'Native' / name
    if not original.is_file() or original.is_symlink():
        raise SystemExit('Run Native/build.sh first to obtain the original TeX Live sources.')
    checksum = hashlib.sha512()
    with original.open('rb') as src:
        for block in iter(lambda: src.read(1048576), b''):
            checksum.update(block)
    if checksum.hexdigest() != digest:
        raise SystemExit('The local TeX Live archive differs from the pinned source.')

    files = [base / f for f in ['Package.swift', 'README.md', '.gitignore', 'test.sh']]
    for folder, extensions in [
        ('Sources', {'.swift', '.sb', '.c', '.cpp', '.h', '.modulemap'}),
        ('Tests', {'.swift'}),
        ('Native', {'.c', '.inc', '.py', '.sh', '.txt', '.md'}),
    ]:
        files.extend(sorted(f for f in (base / folder).rglob('*') if f.suffix in extensions))
    out = base / '.build' / 'CosetTypeset-source.zip'
    out.parent.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent) as temp:
        archive = Path(temp) / out.name
        with zipfile.ZipFile(archive, 'w', compression=zipfile.ZIP_DEFLATED) as z:
            for path in files:
                if path.is_symlink() or not path.is_file() or base not in path.resolve().parents:
                    raise SystemExit(f'Expected a regular source file at {path}.')
                z.write(path, 'CosetTypeset/' + path.relative_to(base).as_posix())
            z.writestr('CosetTypeset/Native/BUILD-SOURCE', pin + '\n')
            z.write(original, 'CosetTypeset/Native/' + name, compress_type=zipfile.ZIP_STORED)
        with zipfile.ZipFile(archive) as z:
            if z.testzip() is not None:
                raise SystemExit('The source archive failed verification.')
        archive.replace(out)
    return out


if __name__ == '__main__':
    print(package())
