#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Compare a local Forester attack-free ZIP to the DTU deposit using bounded HTTP ranges.

Usage: python verify_upstream.py PATH/attack-free.zip > verification.json
Uses the Python standard library. No full upstream archive download is necessary.
"""
import argparse
import concurrent.futures
import datetime
import hashlib
import io
import json
import struct
import urllib.request
import zipfile
import zlib
from pathlib import Path

META = 'https://api.figshare.com/v2/articles/24805506/versions/1'
FILE_ID = 43632345
ARCHIVE = f'https://ndownloader.figshare.com/files/{FILE_ID}'
TAIL_BYTES = 131072


def digest(data):
    return hashlib.sha256(data).hexdigest()


def fetch_range(start, end, total):
    # Some HTTP intermediaries cache range responses by URL, ignoring Range.
    # A nonsecret query value isolates each byte interval in that cache.
    url = f'{ARCHIVE}?part={start}-{end}'
    request = urllib.request.Request(url, headers={'Range': f'bytes={start}-{end}', 'Accept-Encoding': 'identity'})
    with urllib.request.urlopen(request, timeout=60) as response:
        expected = f'bytes {start}-{end}/{total}'
        if response.status != 206 or response.headers.get('Content-Range') != expected:
            raise ValueError(f'Incorrect partial response for {expected}')
        data = response.read(end - start + 2)
        if len(data) != end - start + 1:
            raise ValueError(f'Incorrect length for {expected}')
    return data


def compare_member(row, local_archive, total):
    member, relative, start, end = row
    data = fetch_range(start, end, total)
    if data[:4] != b'PK\x03\x04':
        raise ValueError(f'Missing local header for {relative}')
    name_length, extra_length = struct.unpack_from('<HH', data, 26)
    if data[30:30 + name_length].decode('utf-8') != member.filename:
        raise ValueError(f'Local header path mismatch for {relative}')
    offset = 30 + name_length + extra_length
    compressed = data[offset:offset + member.compress_size]
    if len(compressed) != member.compress_size:
        raise ValueError(f'Truncated upstream payload for {relative}')
    if member.compress_type == zipfile.ZIP_DEFLATED:
        upstream = zlib.decompress(compressed, -15)
    elif member.compress_type == zipfile.ZIP_STORED:
        upstream = compressed
    else:
        raise ValueError(f'Unsupported compression for {relative}')
    crc = zlib.crc32(upstream)
    if (len(upstream), crc) != (member.file_size, member.CRC):
        raise ValueError(f'Upstream central directory mismatch for {relative}')
    with zipfile.ZipFile(local_archive) as local:
        local_member = local.getinfo(relative)
        supplied = local.read(local_member)
    return {'member': relative, 'official_member': member.filename,
            'http_status': 206, 'range_start_inclusive': start, 'range_end_inclusive': end,
            'official_bytes': len(upstream), 'uploaded_bytes': len(supplied),
            'official_crc32': f'{crc:08x}', 'uploaded_crc32': f'{local_member.CRC:08x}',
            'official_sha256': digest(upstream), 'uploaded_sha256': digest(supplied),
            'bytes_equal': upstream == supplied}


def run(local_archive):
    with urllib.request.urlopen(META, timeout=30) as r:
        metadata = json.load(r)
    archive = next(f for f in metadata['files'] if f['id'] == FILE_ID)
    total = archive['size']
    start = total - TAIL_BYTES
    tail = fetch_range(start, total - 1, total)
    with zipfile.ZipFile(io.BytesIO(tail)) as remote:
        members = sorted(remote.infolist(), key=lambda m: m.header_offset)
        targets = []
        for i, m in enumerate(members):
            marker = '2017-subaru-forester/attack-free/'
            if marker not in m.filename or not m.filename.endswith('.log') or '__MACOSX' in m.filename:
                continue
            relative = 'attack-free/' + m.filename.split(marker, 1)[1]
            # zipfile reports offsets relative to the in-memory tail; add its absolute start.
            next_offset = members[i + 1].header_offset if i + 1 < len(members) else remote.start_dir
            targets.append((m, relative, start + m.header_offset, start + next_offset - 1))
    with zipfile.ZipFile(local_archive) as local:
        local_paths = {m.filename for m in local.infolist() if m.filename.startswith('attack-free/') and m.filename.endswith('.log')}
    if local_paths != {t[1] for t in targets} or len(targets) != 12:
        raise ValueError('Archive member sets differ from expected 12 logs')
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        rows = list(pool.map(lambda row: compare_member(row, local_archive, total), sorted(targets, key=lambda row: row[1])))
    if not all(row['bytes_equal'] for row in rows):
        raise ValueError('Member content mismatch')
    return {'verified_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
            'source_record': 'https://data.dtu.dk/articles/dataset/can-log/24805506/1', 'metadata_url': META,
            'title': metadata['title'], 'doi': metadata['doi'], 'version': metadata['version'],
            'authors': [a['full_name'] for a in metadata['authors']], 'published_utc': metadata['published_date'],
            'license': metadata['license']['name'], 'license_url': metadata['license']['url'],
            'archive_url': ARCHIVE, 'official_archive': archive['name'], 'official_file_id': FILE_ID,
            'official_archive_bytes': total, 'official_archive_md5_as_published': archive.get('computed_md5'),
            'uploaded_archive': local_archive.name, 'uploaded_archive_bytes': local_archive.stat().st_size,
            'uploaded_archive_sha256': digest(local_archive.read_bytes()),
            'central_directory_tail': {'range_start_inclusive': start, 'range_end_inclusive': total - 1,
                                       'http_status': 206, 'bytes': len(tail), 'sha256': digest(tail)},
            'official_archive_bytes_requested': len(tail) + sum(t[3] - t[2] + 1 for t in targets),
            'method': 'Matched the full set of 12 relative paths. Compared CRC-32, length, SHA-256 and the uncompressed bytes of each log. CRC-32 and size alone are not cryptographic evidence. The full publication ZIP and its MD5 were not independently validated. The subset ZIP wrapper and macOS metadata are outside the per-log comparison.',
            'members': rows}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path)
    print(json.dumps(run(parser.parse_args().archive), indent=2))
