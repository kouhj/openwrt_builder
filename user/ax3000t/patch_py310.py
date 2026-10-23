#!/usr/bin/env python3
"""Make the RD03v2 port's release tools run on Python 3.10.

The port uses hashlib.file_digest(), which exists only since Python 3.11.
Replace it with an equivalent streaming sha256 helper.
"""
import pathlib
import sys

root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else '/workspace/port')

HELPER = """

def _sha256_stream(stream):
    h = hashlib.sha256()
    for chunk in iter(lambda: stream.read(1 << 20), b''):
        h.update(chunk)
    return h.hexdigest()
"""

for rel in ('tools/copy-repo-packages.py', 'tools/verify-artifacts.py'):
    path = root / rel
    text = path.read_text()
    if 'hashlib.file_digest' not in text:
        continue
    text = text.replace("hashlib.file_digest(source, 'sha256').hexdigest()",
                        '_sha256_stream(source)')
    text = text.replace("hashlib.file_digest(response, 'sha256').hexdigest()",
                        '_sha256_stream(response)')
    if '_sha256_stream(' in text and 'def _sha256_stream' not in text:
        text = text.replace('import hashlib', 'import hashlib' + HELPER, 1)
    path.write_text(text)
    print('patched ' + rel)
