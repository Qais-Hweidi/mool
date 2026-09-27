#!/usr/bin/env python3
"""Test XPC admission with signed, wrong-identifier, and unsigned clients. No secrets accessed."""
import os
import pathlib
import plistlib
import shutil
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[2]
helper = root / 'build/Mool.app/Contents/XPCServices/com.hweidiqais.mool.keychain.xpc'
identity = os.environ.get('MOOL_IDENTITY', 'MoolDev')
with tempfile.TemporaryDirectory(prefix='mool-keychain-test-') as temporary:
    work = pathlib.Path(temporary)
    executable = work / 'KeychainProbe'
    subprocess.run(['swiftc', '-O', str(root / 'Sources/MoolKeychainProtocol/KeychainService.swift'),
                    str(pathlib.Path(__file__).with_name('main.swift')), '-o', str(executable)], check=True)
    for label, identifier, signer, denied in [
        ('authorized', 'com.hweidiqais.mool', identity, False),
        ('updated', 'com.hweidiqais.mool', identity, False),
        ('wrong-identifier', 'com.hweidiqais.mool.other', identity, True),
        ('unsigned', 'com.hweidiqais.mool', '-', True),
    ]:
        app = work / (label + '.app')
        binary = app / 'Contents/MacOS/KeychainProbe'
        binary.parent.mkdir(parents=True)
        shutil.copy2(executable, binary)
        nested = app / 'Contents/XPCServices' / helper.name
        nested.parent.mkdir()
        shutil.copytree(helper, nested)
        with (app / 'Contents/Info.plist').open('wb') as info:
            plistlib.dump({'CFBundleIdentifier': identifier, 'CFBundleExecutable': 'KeychainProbe',
                          'CFBundleName': 'Mool Keychain Test', 'CFBundlePackageType': 'APPL',
                          'CFBundleVersion': label, 'LSBackgroundOnly': True}, info)
        subprocess.run(['codesign', '-s', signer, '--force', '--timestamp=none', str(app)], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        print(label + ':', flush=True)
        subprocess.run([str(binary)] + (['--expect-denied'] if denied else []), check=True, timeout=20)
