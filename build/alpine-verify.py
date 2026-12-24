#!/usr/bin/env python3
"""Checks Alpine Linux's package indexes and packages (build/alpine.sh runs it), as apk does:

  alpine-verify.py index <APKINDEX.tar.gz> <keys dir> <out dir>
      the index's signature, by one of the keys; writes its APKINDEX and DESCRIPTION into <out dir>
  alpine-verify.py packages <list> <index dir> <apk dir> <out dir>
      the packages of <list> ("<repository><tab><name>-<version>.apk..." lines) in <apk dir>, each
      against its entry in <index dir>/<repository>/APKINDEX (checked before); writes what is
      checked of each into <out dir>. Prints "<repository><tab><file>" for each that is missing or
      wrong (why it's wrong: on stderr), and exits with 1 if there are any.

An index is two gzip members: a tar with .SIGN.RSA.<key's name> (the signature, RSA with SHA-1; with
SHA-256 as .SIGN.RSA256.<key's name>), and the tar it signs. A package (.apk) is three: such a
signature, the control files (.PKGINFO, the scripts), whose SHA-1 is the index's C: value, and
the files, whose SHA-256 is .PKGINFO's datahash. So the index's signature vouches for all of it but
the signature members, where anything else could be: what is written leaves them out, and nothing
else of the downloads is to be unpacked. (The SHA-1s are Alpine's formats; to make another package
with a given SHA-1 isn't known to be possible, only two with the same one.)

Needs: openssl.
"""
import base64
import hashlib
import io
import os
import subprocess
import sys
import tarfile
import tempfile
import zlib


class Bad(Exception):
    pass


def member(data, limit):
    """The gzip member `data` starts with, unpacked (at most `limit` bytes), and its length."""
    d = zlib.decompressobj(31)
    try:
        out = d.decompress(data, limit)
    except zlib.error as e:
        raise Bad(f'not gzip ({e})')
    if not d.eof:
        raise Bad('cut short, or its signature or control part is too big')
    return out, len(data) - len(d.unused_data)


def files(tar):
    """The files of a tar: {name: bytes}."""
    try:
        with tarfile.open(fileobj=io.BytesIO(tar), mode='r:') as t:
            return {m.name: t.extractfile(m).read() for m in t if m.isreg()}
    except (tarfile.TarError, EOFError) as e:
        raise Bad(f'not a tar ({e})')


def signed(data, keys):
    """The part of `data` after its signature member, which one of `keys` has to have signed."""
    signatures, length = member(data, 1 << 20)
    rest = data[length:]
    names = []
    for name, signature in files(signatures).items():
        for prefix, digest in (('.SIGN.RSA.', '-sha1'), ('.SIGN.RSA256.', '-sha256')):
            if not name.startswith(prefix):
                continue
            key = name[len(prefix):]
            names.append(key)
            if key not in os.listdir(keys):
                continue
            with tempfile.NamedTemporaryFile() as f:
                f.write(signature)
                f.flush()
                r = subprocess.run(['openssl', 'dgst', digest, '-verify', os.path.join(keys, key), '-signature', f.name],
                                   input=rest, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            if r.returncode == 0:
                return rest
            said = r.stdout.decode(errors='replace').strip().split('\n')[-1]
            raise Bad(f'the signature is wrong (by {key}, openssl: {said})')
    raise Bad(f'signed by {", ".join(map(repr, names))}: not a key of {keys}' if names else 'not signed')


def index(path, keys, out):
    with open(path, 'rb') as f:
        rest = signed(f.read(), keys)
    tar, length = member(rest, 1 << 30)
    if length != len(rest):
        raise Bad('more than an index')
    content = files(tar)
    for name in ('APKINDEX', 'DESCRIPTION'):
        if name not in content:
            raise Bad(f'no {name}')
        with open(os.path.join(out, name), 'wb') as f:
            f.write(content[name])


def checksums(path):
    """The C: values of an APKINDEX by the packages' file names."""
    found = {}
    with open(path, encoding='utf-8') as f:
        for entry in f.read().split('\n\n'):
            fields = dict(line.split(':', 1) for line in entry.split('\n') if ':' in line)
            if 'P' in fields and 'V' in fields:
                found.setdefault(f'{fields["P"]}-{fields["V"]}.apk', fields.get('C', ''))
    return found


def package(data, checksum):
    """The control files and the files of a package, checked against the index's `checksum`."""
    _, length = member(data, 1 << 20)
    rest = data[length:]
    control, length = member(rest, 64 << 20)
    if checksum != 'Q1' + base64.b64encode(hashlib.sha1(rest[:length]).digest()).decode():
        raise Bad("its control files don't have the index's checksum")
    info = files(control).get('.PKGINFO', b'').decode(errors='replace')
    hashes = [line.split('=', 1)[1].strip() for line in info.split('\n') if line.startswith('datahash =')]
    if hashes != [hashlib.sha256(rest[length:]).hexdigest()]:
        raise Bad("its files don't have the checksum of its .PKGINFO")
    return rest


def packages(listed, indexes, apks, out):
    ok = True
    repositories = {}
    with open(listed, encoding='utf-8') as f:
        lines = [line.split('\t')[:2] for line in f.read().splitlines()]
    for repository, apk in lines:
        if repository not in repositories:
            repositories[repository] = checksums(os.path.join(indexes, repository, 'APKINDEX'))
        try:
            with open(os.path.join(apks, apk), 'rb') as f:
                rest = package(f.read(), repositories[repository].get(apk))
            with open(os.path.join(out, apk), 'wb') as f:
                f.write(rest)
            continue
        except FileNotFoundError:
            pass
        except Bad as e:
            print(f'{os.path.join(apks, apk)}: {e}', file=sys.stderr)
        ok = False
        print(f'{repository}\t{apk}')
    return ok


def main(args):
    if len(args) == 4 and args[0] == 'index':
        try:
            index(*args[1:])
        except Bad as e:
            print(f'{args[1]}: {e}', file=sys.stderr)
            return 1
        return 0
    if len(args) == 5 and args[0] == 'packages':
        return 0 if packages(*args[1:]) else 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
