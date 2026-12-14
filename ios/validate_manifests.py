"""Normalize known Swift package resource manifests in Runner before signing.

TN3181 disallows an empty NSPrivacyAccessedAPITypes. These packages currently
declare no required-reason APIs. Preserve any declarations added by updates,
and never change the pub cache, binaries, or signed frameworks.
"""

import os
import plistlib
from pathlib import Path


RESOURCE_BUNDLES = {
    'flutter_secure_storage_darwin_flutter_secure_storage_darwin.bundle',
    'sqflite_darwin_sqflite_darwin.bundle',
    'url_launcher_ios_url_launcher_ios.bundle',
    'video_player_avfoundation_video_player_avfoundation.bundle',
}


def validate(app):
    # RunnerTests is embedded after Runner's build phase. It has its own SDK
    # resources, but the app-level manifest belongs only to Runner.app.
    if not app.is_dir():
        raise ValueError(f'Missing target bundle: {app}')
    if app.suffix != '.xctest' and not (app / 'PrivacyInfo.xcprivacy').is_file():
        raise ValueError(f'Missing app privacy manifest in {app}')
    for path in app.rglob('PrivacyInfo.xcprivacy'):
        raw = path.read_bytes()
        manifest = plistlib.loads(raw)
        entries = manifest.get('NSPrivacyAccessedAPITypes')
        if entries is None:
            continue
        if entries == [] and path.parent.parent == app and path.parent.name in RESOURCE_BUNDLES:
            del manifest['NSPrivacyAccessedAPITypes']
            fmt = plistlib.FMT_BINARY if raw.startswith(b'bplist') else plistlib.FMT_XML
            path.write_bytes(plistlib.dumps(manifest, fmt=fmt, sort_keys=False))
            print(f'Normalized empty required-reason list: {path.parent.name}')
            continue
        if not isinstance(entries, list) or not entries:
            raise ValueError(f'Invalid required-reason list in {path}')
        for entry in entries:
            if not entry.get('NSPrivacyAccessedAPIType') or not entry.get('NSPrivacyAccessedAPITypeReasons'):
                raise ValueError(f'Incomplete required-reason entry in {path}')


if __name__ == '__main__':
    validate(Path(os.environ['TARGET_BUILD_DIR']) / os.environ['WRAPPER_NAME'])
