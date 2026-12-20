#!/usr/bin/env python3
"""Serves the deck and the Command Center with made-up data, for screenshots.

Nothing personal reaches the pages: the stats, notifications, calendar, music, layout and app list are
all invented here. The only thing borrowed from the real PhoneDeck (if it is running) is app icons,
which it renders from the apps installed on this Mac. Every POST is answered with ok and goes nowhere.

    python3 tools/demo-server.py            # then open http://localhost:8095/?device=tablet#k=demo
    tools/screenshots.sh                    # renders the README screenshots into docs/
"""
import json, os, sys, time, math, random, urllib.request, urllib.parse
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

HERE = os.path.dirname(os.path.abspath(__file__))
WEB = os.path.join(HERE, '..', 'Sources', 'phonedeck', 'web')
PORT = int(os.environ.get('DEMO_PORT', '8095'))
REAL = 'http://localhost:8045'
TOKEN_FILE = os.path.expanduser('~/.phonedeck/token')

STATIC = {'/': 'index.html', '/index.html': 'index.html', '/ipad': 'index.html', '/studio': 'studio.html',
          '/deck.js': 'deck.js', '/deck.css': 'deck.css', '/favicon.png': 'favicon.png',
          '/apple-touch-icon.png': 'apple-touch-icon.png', '/icon.svg': 'icon.svg'}
TYPES = {'.html': 'text/html; charset=utf-8', '.js': 'application/javascript; charset=utf-8',
         '.css': 'text/css; charset=utf-8', '.png': 'image/png', '.svg': 'image/svg+xml'}

# Apps for the keys, in the order the default layout looks for them. Only ones installed here are listed,
# so every key gets its real icon.
APP_NAMES = ['Safari', 'Mail', 'Messages', 'Notes', 'Calendar', 'Music', 'Finder', 'Spotify', 'Podcasts',
             'WhatsApp', 'FaceTime', 'TV', 'Photos', 'Books', 'Reminders', 'Terminal', 'Xcode', 'Figma', 'Slack',
             'Notion', 'Visual Studio Code', 'Google Chrome', 'Discord', 'Telegram', 'Photo Booth', 'GarageBand',
             'Logic Pro', 'Maps', 'System Settings', 'App Store']
APP_DIRS = ['/Applications', '/System/Applications', '/System/Applications/Utilities', '/System/Library/CoreServices']


def installed_apps():
    out = []
    for name in APP_NAMES:
        for d in APP_DIRS:
            p = os.path.join(d, name + '.app')
            if os.path.isdir(p):
                out.append({'name': name, 'path': p}); break
    return out


APPS = installed_apps()
PATHS = {a['name']: a['path'] for a in APPS}


def ms(minutes_from_now=0):
    return int((time.time() + minutes_from_now * 60) * 1000)


def today_at(h, m=0, days=0):
    t = time.localtime()
    return int((time.mktime((t.tm_year, t.tm_mon, t.tm_mday + days, h, m, 0, 0, 0, -1))) * 1000)


START = time.time()


def stats(full):
    elapsed = time.time() - START
    hist_rx = [0.4 + 0.35 * math.sin(i / 5.0) + 0.25 * random.random() for i in range(60)]
    hist_tx = [0.08 + 0.05 * math.sin(i / 7.0) + 0.04 * random.random() for i in range(60)]
    notes = [
        ('Messages', 'Alex', 'Dinner at 8? I booked the place by the canal', 4),
        ('Mail', 'Studio Weekly', 'Your issue is ready: 12 new desk setups', 18),
        ('Calendar', 'Design review', 'Starts in 15 minutes · Room 2', 25),
        ('Claude', 'Task done', 'Tests pass and the branch is pushed', 41),
        ('Reminders', 'Water the plants', 'Today', 70),
    ]
    snap = {
        'mac': 'MacBook Air',
        'layout': 1,
        'dark': True,
        'batteries': [
            {'name': 'MacBook Air', 'kind': 'mac', 'level': 82, 'charging': True},
            {'name': 'AirPods Pro', 'kind': 'airpods', 'level': 64, 'charging': False},
            {'name': 'Magic Keyboard', 'kind': 'keyboard', 'level': 47, 'charging': False},
        ],
        'speed': {'down': 312.4, 'up': 48.9, 'ping': 14.2, 'at': ms(-12), 'running': False},
        'net': {'rx': hist_rx[-1], 'tx': hist_tx[-1], 'history': [{'rx': r, 'tx': t} for r, t in zip(hist_rx, hist_tx)]},
        'music': {'app': 'Music', 'id': 'demo-1', 'title': 'Northern Lights', 'artist': 'The Quiet Fields',
                  'album': 'Long Weekend', 'playing': True, 'hasArt': True, 'duration': 214.0,
                  'position': 92.0},
        'notes': {
            'access': 'ok', 'seq': 5,
            'badges': {PATHS.get('Mail', ''): '3', PATHS.get('Messages', ''): '2'},
            'items': [{'id': 'n%d' % i, 'app': app, 'bundle': '', 'path': PATHS.get(app, ''), 'title': title,
                       'sub': '', 'body': body, 'at': ms(-mins)} for i, (app, title, body, mins) in enumerate(notes)],
        },
    }
    if full:
        snap['controls'] = {'volume': 0.56, 'brightness': 0.8, 'dark': True, 'awake': False, 'micMuted': False,
                            'perf': {'cpu': 18.0 + 6 * math.sin(elapsed / 3), 'mem': 62.0, 'disk': 48.0}}
        days = []
        for i, (hi, lo, code) in enumerate([(14, 6, 2), (15, 7, 1), (12, 5, 61), (11, 4, 3), (13, 5, 2), (16, 8, 0)]):
            t = time.localtime(time.time() + i * 86400)
            days.append({'date': time.strftime('%Y-%m-%d', t), 'high': hi, 'low': lo, 'code': code})
        snap['weather'] = {'city': 'Lisbon', 'temp': 13.4, 'high': 14, 'low': 6, 'code': 2, 'day': True, 'rain': 10,
                           'summary': 'Partly cloudy', 'days': days}
        snap['agenda'] = {'status': 'ok', 'events': [
            {'title': 'Stand-up', 'start': today_at(9, 30), 'end': today_at(9, 45), 'allDay': False, 'color': '#0091FF', 'location': ''},
            {'title': 'Design review', 'start': today_at(11), 'end': today_at(12), 'allDay': False, 'color': '#FF9230', 'location': 'Room 2'},
            {'title': 'Lunch with Sam', 'start': today_at(13), 'end': today_at(14), 'allDay': False, 'color': '#30D158', 'location': 'Café Lua'},
            {'title': 'Ship PhoneDeck 2.1', 'start': today_at(16), 'end': today_at(17), 'allDay': False, 'color': '#BF5AF2', 'location': ''},
            {'title': 'Climbing', 'start': today_at(19), 'end': today_at(20, 30), 'allDay': False, 'color': '#FF375F', 'location': 'North Wall'},
            {'title': 'Flight to Berlin', 'start': today_at(8, 10, days=1), 'end': today_at(11, 25, days=1), 'allDay': False, 'color': '#0091FF', 'location': 'LIS → BER'},
        ]}
    return snap


ART = '''<svg xmlns="http://www.w3.org/2000/svg" width="600" height="600" viewBox="0 0 600 600">
<defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#1b2a6b"/><stop offset="0.55" stop-color="#3a1f6e"/><stop offset="1" stop-color="#0d4a5a"/></linearGradient>
<radialGradient id="s" cx="0.7" cy="0.3" r="0.6"><stop offset="0" stop-color="#7cf5c8" stop-opacity="0.9"/><stop offset="1" stop-color="#7cf5c8" stop-opacity="0"/></radialGradient></defs>
<rect width="600" height="600" fill="url(#g)"/><rect width="600" height="600" fill="url(#s)"/>
<path d="M0 430 Q150 360 300 410 T600 380 V600 H0Z" fill="#0b1433" opacity="0.85"/>
<path d="M0 480 Q170 420 320 470 T600 450 V600 H0Z" fill="#060b1f"/>
<circle cx="150" cy="140" r="2" fill="#fff"/><circle cx="240" cy="90" r="1.5" fill="#fff"/><circle cx="90" cy="230" r="1.2" fill="#fff"/><circle cx="480" cy="110" r="1.4" fill="#fff"/>
</svg>'''


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, body, ctype='application/json'):
        if isinstance(body, (dict, list)):
            body = json.dumps(body)
        if isinstance(body, str):
            body = body.encode()
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        n = int(self.headers.get('Content-Length') or 0)
        if n: self.rfile.read(n)
        self.send(200, {'ok': True})

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(u.query)
        p = u.path
        if p in STATIC:
            f = STATIC[p]
            with open(os.path.join(WEB, f), 'rb') as fh:
                return self.send(200, fh.read(), TYPES[os.path.splitext(f)[1]])
        if p == '/stats':
            return self.send(200, stats(q.get('full') == ['1']))
        if p == '/layout':
            return self.send(200, {})          # no saved layout: the deck uses its built-in default
        if p == '/launcher':
            return self.send(200, {'selected': None, 'all': APPS})
        if p == '/apps':
            return self.send(200, APPS)
        if p == '/artwork':
            return self.send(200, ART, 'image/svg+xml')
        if p == '/icon':
            path = (q.get('path') or [''])[0]
            if path not in PATHS.values():
                return self.send(404, b'', 'image/png')
            try:
                token = open(TOKEN_FILE).read().strip()
                with urllib.request.urlopen(REAL + '/icon?' + urllib.parse.urlencode({'k': token, 'path': path}), timeout=5) as r:
                    return self.send(200, r.read(), r.headers.get('Content-Type', 'image/png'))
            except Exception:
                return self.send(404, b'', 'image/png')
        if p == '/info':
            return self.send(200, {'width': 960, 'height': 640, 'fps': 12, 'screen': False, 'camera': False,
                                   'lan': '192.168.1.20', 'host': 'Your-Mac.local', 'port': 8045})
        if p == '/clients':
            now = time.time() * 1000
            return self.send(200, {'classic': {'at': now, 'page': 0, 'w': 480, 'h': 320},
                                   'phone': {'at': now, 'page': 0, 'w': 874, 'h': 402},
                                   'tablet': {'at': now, 'page': 0, 'w': 1133, 'h': 744}})
        if p == '/permissions':
            return self.send(200, {'notifications': 'ok', 'accessibility': True})
        if p == '/projects':
            return self.send(200, [{'name': 'PhoneDeck', 'path': '/Users/you/Code/PhoneDeck'},
                                   {'name': 'portfolio-site', 'path': '/Users/you/Code/portfolio-site'}])
        if p in ('/shortcuts', '/bluetooth', '/whatsapp/chats', '/whatsapp/messages'):
            return self.send(200, [])
        if p == '/youtube':
            return self.send(200, {})
        return self.send(404, {'error': 'not in the demo'})


if __name__ == '__main__':
    print('Demo deck on http://localhost:%d/?device=tablet#k=demo  (%d apps)' % (PORT, len(APPS)))
    sys.stdout.flush()
    ThreadingHTTPServer(('127.0.0.1', PORT), Handler).serve_forever()
