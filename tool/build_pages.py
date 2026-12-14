"""Generate nCloud's public support and privacy pages from the bundled policy."""

from html import escape
from pathlib import Path
import re

root = Path(__file__).resolve().parents[1]
output = root / 'build' / 'public-site'


def page(title, body, folder=''):
    target = output / folder
    target.mkdir(exist_ok=True, parents=True)
    (target / 'index.html').write_text(f'''<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{title}</title><style>
:root{{color-scheme:light dark;font:112%/1.6 system-ui,sans-serif}}
body{{max-width:42rem;margin:auto;padding:2rem 1rem 4rem;overflow-wrap:anywhere}}
h1,h2{{line-height:1.25}} h2{{font-size:1.25rem;margin-top:2rem}}
nav{{display:flex;gap:1.5rem;flex-wrap:wrap}}
</style></head><body><nav><a href="/ncloud/">Support</a>
<a href="/ncloud/privacy-policy/">Privacy policy</a></nav>
<main><h1>{title}</h1>{body}</main></body></html>''', encoding='utf-8')


policy = (root / 'docs/PRIVACY.txt').read_text(encoding='utf-8').strip().split('\n\n')
paragraphs = []
for text in policy[1:]:
    tag = 'h2' if len(text) < 60 and not text.startswith('Effective') else 'p'
    content = re.sub(r'https://[a-zA-Z0-9./_-]+', r'<a href="\g<0>">\g<0></a>', escape(text))
    paragraphs.append(f'<{tag}>{content}</{tag}>')
page('nCloud privacy policy', '\n'.join(paragraphs), 'privacy-policy')

page('nCloud support', '''
<p>nCloud connects your Android or iOS device to your own Nextcloud server.</p>
<h2>Sign in</h2><p>Enter the full HTTPS server address. Approve the connection
in your browser or use a Nextcloud app password. For expired logins, use
Settings → Reconnect with the same account to keep local files and history.</p>
<h2>Backups and imports</h2><p>Open Settings → Backup to check activity and retry
unfinished transfers. Check Wi-Fi restrictions and your server quota. For Google
Photos and Snapchat, select all parts from a single export, including metadata.</p>
<p>Phone originals stay by default. If you enable removal after upload,
check device trash or Recently Deleted. iCloud Photos can sync deletions.</p>
<h2>Get help</h2><p><a href="https://github.com/balajiv113/ncloud/blob/main/docs/SUPPORT.md">Troubleshooting guide</a>
 · <a href="https://github.com/balajiv113/ncloud/issues/new">Contact the developer</a></p>
<p>Include the app version, operating system and steps to reproduce the problem.
Issues are public. Do not post login details, links to private servers or personal media.</p>''')
