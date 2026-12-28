#!/usr/bin/env python3
"""Record the README's clips.

Neovim hands its own render output to any client that attaches as a UI, the same stream a terminal
receives and paints, so drawing those cells with a monospace font gives a true frame of the screen
without a terminal or a display. The GitHub pages before and after each command are screenshots of
the live site, taken by a headless browser that is logged out, with their address above them.

Everything here is real: it creates a public repository, branches, a pull request and an issue.
The scenes build on each other, so they run in order, and the last one makes the repository private.
Deleting it afterwards is left to you.

Needs: nvim, git, Pillow, ffmpeg, a monospace TTF and Chrome or Chromium.

Usage: AGITATE_TOKEN=... AGITATE_OWNER=... python3 capture.py [scene ...]   (default: every scene)
"""
import os
import shutil
import tempfile
import struct
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

from PIL import Image, ImageDraw, ImageFont

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
COLS, ROWS = 92, 24
CW, CH = 11, 24                                     # cell size in pixels
FPS = 12
FONT = next((p for p in (
    '/usr/share/fonts/TTF/IosevkaNerdFontMono-Regular.ttf',
    '/usr/share/fonts/TTF/JetBrainsMonoNerdFontMono-Regular.ttf',
    '/usr/share/fonts/TTF/DejaVuSansMono.ttf',
    '/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf',
) if os.path.exists(p)), None)
BOLD = FONT.replace('Regular', 'Bold') if FONT else None


# ----------------------------------------------------------------- msgpack, only what nvim uses

def pack(o):
    if o is None:
        return b'\xc0'
    if o is True:
        return b'\xc3'
    if o is False:
        return b'\xc2'
    if isinstance(o, int):
        if 0 <= o < 128:
            return struct.pack('B', o)
        if -32 <= o < 0:
            return struct.pack('b', o)
        if -0x80000000 <= o < 0x80000000:
            return b'\xd2' + struct.pack('>i', o)
        return b'\xd3' + struct.pack('>q', o)
    if isinstance(o, float):
        return b'\xcb' + struct.pack('>d', o)
    if isinstance(o, str):
        b = o.encode()
        if len(b) < 32:
            return struct.pack('B', 0xa0 | len(b)) + b
        return b'\xda' + struct.pack('>H', len(b)) + b
    if isinstance(o, (list, tuple)):
        head = struct.pack('B', 0x90 | len(o)) if len(o) < 16 else b'\xdc' + struct.pack('>H', len(o))
        return head + b''.join(pack(x) for x in o)
    if isinstance(o, dict):
        head = struct.pack('B', 0x80 | len(o)) if len(o) < 16 else b'\xde' + struct.pack('>H', len(o))
        return head + b''.join(pack(k) + pack(v) for k, v in o.items())
    raise TypeError(type(o))


class Reader:
    """Pulls one msgpack value at a time off a blocking stream."""

    def __init__(self, f):
        self.f = f

    def take(self, n):
        out = b''
        while len(out) < n:
            chunk = self.f.read(n - len(out))
            if not chunk:
                raise EOFError
            out += chunk
        return out

    def n(self, fmt, size):
        return struct.unpack(fmt, self.take(size))[0]

    def read(self):
        b = self.take(1)[0]
        if b < 0x80:
            return b
        if b >= 0xe0:
            return b - 256
        if 0x80 <= b <= 0x8f:
            return {self.read(): self.read() for _ in range(b & 0xf)}
        if 0x90 <= b <= 0x9f:
            return [self.read() for _ in range(b & 0xf)]
        if 0xa0 <= b <= 0xbf:
            return self.take(b & 0x1f).decode('utf-8', 'replace')
        if b == 0xc0:
            return None
        if b == 0xc2:
            return False
        if b == 0xc3:
            return True
        if b == 0xc4:
            return self.take(self.n('>B', 1))
        if b == 0xc5:
            return self.take(self.n('>H', 2))
        if b == 0xc6:
            return self.take(self.n('>I', 4))
        if b in (0xc7, 0xc8, 0xc9):                               # ext: buffer and window handles
            size = self.n(*{0xc7: ('>B', 1), 0xc8: ('>H', 2), 0xc9: ('>I', 4)}[b])
            self.take(1)
            return self.take(size)
        if b == 0xca:
            return self.n('>f', 4)
        if b == 0xcb:
            return self.n('>d', 8)
        if b in (0xcc, 0xcd, 0xce, 0xcf):
            return self.n(*{0xcc: ('>B', 1), 0xcd: ('>H', 2), 0xce: ('>I', 4), 0xcf: ('>Q', 8)}[b])
        if b in (0xd0, 0xd1, 0xd2, 0xd3):
            return self.n(*{0xd0: ('>b', 1), 0xd1: ('>h', 2), 0xd2: ('>i', 4), 0xd3: ('>q', 8)}[b])
        if b in (0xd4, 0xd5, 0xd6, 0xd7, 0xd8):                   # fixext
            size = 1 << (b - 0xd4)
            self.take(1)
            return self.take(size)
        if b in (0xd9, 0xda, 0xdb):
            return self.take(self.n(*{0xd9: ('>B', 1), 0xda: ('>H', 2), 0xdb: ('>I', 4)}[b])).decode('utf-8', 'replace')
        if b in (0xdc, 0xdd):
            return [self.read() for _ in range(self.n(*{0xdc: ('>H', 2), 0xdd: ('>I', 4)}[b]))]
        if b in (0xde, 0xdf):
            return {self.read(): self.read() for _ in range(self.n(*{0xde: ('>H', 2), 0xdf: ('>I', 4)}[b]))}
        raise ValueError(f'msgpack byte {b:#x}')


# ----------------------------------------------------------------- the screen nvim is drawing

class Screen:
    def __init__(self, cols, rows):
        self.cols, self.rows = cols, rows
        self.clear()
        self.hl = {0: {}}
        self.fg, self.bg = 0xd0d0d0, 0x101010
        self.cursor = (0, 0)
        self.cursor_hl = 0
        self.modes = []
        self.lock = threading.Lock()

    def clear(self):
        self.cells = [[(' ', 0) for _ in range(self.cols)] for _ in range(self.rows)]

    def handle(self, events):
        with self.lock:
            for ev in events:
                fn = getattr(self, '_' + ev[0], None)
                if fn:
                    for args in ev[1:]:
                        fn(*args)

    def _grid_resize(self, _g, cols, rows):
        self.cols, self.rows = cols, rows
        self.clear()

    def _grid_clear(self, _g):
        self.clear()

    def _default_colors_set(self, fg, bg, *_):
        if fg >= 0:
            self.fg = fg
        if bg >= 0:
            self.bg = bg

    def _hl_attr_define(self, hid, rgb, *_):
        self.hl[hid] = rgb

    def _mode_info_set(self, _enabled, modes):
        self.modes = modes

    def _mode_change(self, _name, idx):
        if idx < len(self.modes):
            self.cursor_hl = self.modes[idx].get('attr_id', 0)

    def _grid_cursor_goto(self, _g, row, col):
        self.cursor = (row, col)

    def _grid_scroll(self, _g, top, bot, left, right, rows, _cols):
        rng = range(top, bot - rows) if rows > 0 else range(bot - 1, top - rows - 1, -1)
        for y in rng:
            self.cells[y][left:right] = self.cells[y + rows][left:right]

    def _grid_line(self, _g, row, col, cells, *_):
        hid = 0
        for cell in cells:
            text = cell[0]
            if len(cell) > 1:
                hid = cell[1]
            for _ in range(cell[2] if len(cell) > 2 else 1):
                if col < self.cols and row < self.rows:
                    self.cells[row][col] = (text, hid)
                col += 1

    def snapshot(self):
        with self.lock:
            return ([row[:] for row in self.cells], dict(self.hl), self.fg, self.bg,
                    self.cursor, self.cursor_hl)


def rgb(v):
    return ((v >> 16) & 255, (v >> 8) & 255, v & 255)


def draw(shot, font, bold):
    cells, hl, dfg, dbg, cursor, chl = shot
    rows, cols = len(cells), len(cells[0])
    img = Image.new('RGB', (cols * CW, rows * CH), rgb(dbg))
    d = ImageDraw.Draw(img)
    for y, line in enumerate(cells):
        for x, (text, hid) in enumerate(line):
            a = hl.get(hid, {})
            fg, bg = a.get('foreground', dfg), a.get('background', dbg)
            if a.get('reverse'):
                fg, bg = bg, fg
            if (y, x) == cursor:
                ca = hl.get(chl, {})
                # a cursor highlight that only reverses takes the cell's own colours
                bg = ca.get('background', ca.get('foreground', fg))
                fg = ca.get('foreground', dbg) if 'background' in ca else dbg
            if bg != dbg:
                d.rectangle([x * CW, y * CH, (x + 1) * CW - 1, (y + 1) * CH - 1], fill=rgb(bg))
            if text and text != ' ':
                d.text((x * CW, y * CH + 1), text, font=bold if a.get('bold') else font, fill=rgb(fg))
    return img


# ----------------------------------------------------------------- the client

class Nvim:
    def __init__(self, argv, cwd, env):
        self.p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, cwd=cwd, env=env)
        self.screen = Screen(COLS, ROWS)
        self.msgid, self.replies = 0, {}
        self.lock = threading.Lock()
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self):
        r = Reader(self.p.stdout)
        try:
            while True:
                m = r.read()
                if m[0] == 1:
                    self.replies[m[1]] = (m[2], m[3])
                elif m[0] == 2 and m[1] == 'redraw':
                    self.screen.handle(m[2])
        except (EOFError, ValueError, struct.error):
            pass

    def call(self, method, *args):
        with self.lock:
            self.msgid += 1
            mid = self.msgid
            self.p.stdin.write(pack([0, mid, method, list(args)]))
            self.p.stdin.flush()
        for _ in range(4000):
            if mid in self.replies:
                err, res = self.replies.pop(mid)
                if err:
                    raise RuntimeError(f'{method}: {err}')
                return res
            time.sleep(.005)
        raise TimeoutError(method)

    def lua(self, src):
        return self.call('nvim_exec_lua', src, [])

    def close(self):
        try:
            self.p.stdin.close()
        except OSError:
            pass
        self.p.terminate()
        self.p.wait(timeout=5)


OWNER, TOKEN = os.environ.get('AGITATE_OWNER'), os.environ.get('AGITATE_TOKEN')
REPO = 'quail-roost'                                 # GitHub shows remains of a deleted repository whose name is reused
WORK = os.path.join(tempfile.gettempdir(), 'agitate-clips', REPO)
SIZE, BAR = (COLS * CW, ROWS * CH), 34
SETUP = '''
vim.opt.number = true
vim.opt.laststatus = 2
vim.opt.cmdheight = 3
vim.opt.ruler = false
vim.opt.showcmd = false
vim.opt.swapfile = false
vim.opt.fillchars = { eob = ' ' }
vim.opt.shortmess:append('I')
vim.cmd('colorscheme habamax')
require('agitate').setup({ github_username = vim.env.AGITATE_OWNER, github_access_token = vim.env.AGITATE_TOKEN })
vim.env.AGITATE_TOKEN = nil
'''


def fresh(url):
    '''The address with a query nobody has asked for yet. Logged out visitors are otherwise served a
    copy that can be a minute old, and a different one on each request.'''
    return f'{url}?now={time.time_ns()}'


def page(path):
    '''A screenshot of a GitHub page as anyone sees it, under its address.'''
    url = f'https://github.com/{OWNER}/{REPO}{path}'
    chrome = next(c for c in map(shutil.which, ('google-chrome-stable', 'google-chrome', 'chromium')) if c)
    with tempfile.TemporaryDirectory() as tmp:
        shot = os.path.join(tmp, 'page.png')
        subprocess.run([chrome, '--headless=new', f'--user-data-dir={tmp}/profile', '--no-first-run', '--hide-scrollbars',
                        '--blink-settings=preferredColorScheme=0', f'--window-size={SIZE[0]},{SIZE[1] - BAR}',
                        '--virtual-time-budget=6000', f'--screenshot={shot}', fresh(url)],
                       check=True, timeout=60, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        out = Image.new('RGB', SIZE, (32, 35, 42))
        out.paste(Image.open(shot).convert('RGB'), (0, BAR))
    ImageDraw.Draw(out).text((14, 7), url, font=ImageFont.truetype(FONT, 17), fill=(200, 208, 220))
    return out


def settled(path, text):
    '''Waits until the public page shows the text, or answers with that status.'''
    for _ in range(60):
        try:
            with urllib.request.urlopen(fresh(f'https://github.com/{OWNER}/{REPO}{path}')) as answer:
                found = text in answer.read().decode('utf-8', 'replace')
        except urllib.error.HTTPError as error:
            found = text == str(error.code)
        if found:
            return
        time.sleep(3)
    raise TimeoutError(f'{path} never showed {text}')


def said(text):
    '''Lua that is true once a message containing the text has been shown.'''
    return f"return vim.api.nvim_exec2('messages', {{ output = true }}).output:find([[{text}]], 1, true) ~= nil"


def film(scene):
    '''Plays the scene in Neovim and returns its frames at FPS, timed by the wall clock.'''
    fugitive = os.environ.get('FUGITIVE', os.path.expanduser('~/.local/share/nvim/lazy/vim-fugitive'))
    nv = Nvim(['nvim', '--embed', '--clean', '--cmd', f'set rtp^={ROOT},{fugitive}'], WORK, dict(os.environ))
    nv.call('nvim_ui_attach', COLS, ROWS, {'rgb': True, 'ext_linegrid': True})
    nv.lua(SETUP)
    if scene.get('before'):
        nv.lua(scene['before'])
    time.sleep(.5)

    shots, stop, begin = [], threading.Event(), time.monotonic()

    def sample():
        while not stop.is_set():
            shots.append((time.monotonic() - begin, nv.screen.snapshot()))
            time.sleep(1 / (FPS * 2))

    sampler = threading.Thread(target=sample)
    sampler.start()
    try:
        for kind, value in scene['do']:
            if kind == 'type':
                for key in value if isinstance(value, list) else list(value):
                    nv.call('nvim_input', '<lt>' if key == '<' else key)
                    time.sleep(.045)
            elif kind == 'wait':
                limit = time.monotonic() + 40
                while not nv.lua(value):
                    if time.monotonic() > limit:
                        raise TimeoutError(value + '\n' + nv.lua("return vim.api.nvim_exec2('messages', { output = true }).output"))
                    time.sleep(.1)
            else:
                time.sleep(value)
    finally:
        stop.set()
        sampler.join()
        nv.close()

    font, bold = ImageFont.truetype(FONT, 18), ImageFont.truetype(BOLD, 18)
    out, last, drawn = [], None, None
    for k in range(int(shots[-1][0] * FPS)):
        shot = min(shots, key=lambda s: abs(s[0] - k / FPS))[1]
        if shot != last:
            last, drawn = shot, draw(shot, font, bold)
        out.append(drawn)
    return out


def gif(frames, path):
    with tempfile.TemporaryDirectory() as tmp:
        for i, f in enumerate(frames):
            f.save(os.path.join(tmp, f'{i:04d}.png'))
        subprocess.run(['ffmpeg', '-y', '-loglevel', 'error', '-framerate', str(FPS), '-i', os.path.join(tmp, '%04d.png'), '-lavfi',
                        'split[a][b];[a]palettegen=max_colors=160:stats_mode=full[p];[b][p]paletteuse=dither=none:diff_mode=rectangle',
                        '-loop', '0', path], check=True)
    return os.path.getsize(path)


ENTER, ESC = ('type', ['<CR>']), ('type', ['<Esc>'])
SHOWN = "return vim.api.nvim_buf_get_name(0):find('%s', 1, true) ~= nil"

# `from` and `to` are the GitHub pages before and after, `since` and `until`
# what they have to show first; `do` is what happens in Neovim in between.
SCENES = {
    'repo-create': {'since': '404', 'from': '', 'to': '', 'until': 'This repository is empty', 'do': [
        ('pause', .5), ('type', ':AgitateRepoCreate'), ('pause', .4), ENTER, ('wait', said('Created remote')), ('pause', 2)]},
    'repo-init': {'since': 'This repository is empty', 'from': '', 'to': '', 'until': 'README.md', 'do': [
        ('pause', .5), ('type', ':AgitateRepoInit'), ('pause', .4), ENTER,
        ('wait', "return vim.fn.system('git rev-parse origin/main 2>&1'):find('^%x+%s*$') ~= nil"), ('pause', .3),
        ('type', ':edit README.md'), ENTER, ('pause', 1.6)]},
    'branch-create': {'from': '/branches', 'to': '/branches', 'until': 'count-eggs', 'before': "vim.cmd('edit README.md')", 'do': [
        ('pause', .5), ('type', ':AgitateBranchCreateCheckoutAndPush count-eggs'), ('pause', .4), ENTER, ('wait', said('Created and pushed')), ('pause', 1.8)]},
    'pr-create': {'from': '/pulls', 'to': '/pull/1', 'until': 'Count every egg', 'commit': ('eggs.lua', "local eggs = 0\n\nfunction Lay()\n  eggs = eggs + 1\n\n  return eggs\nend\n"),
                  'before': "vim.cmd('edit eggs.lua')", 'do': [
        ('pause', .5), ('type', ':AgitatePrCreate'), ('pause', .4), ENTER, ('wait', SHOWN % '/new'), ('pause', .9),
        ('type', 'Count every egg'), ('type', ['<CR>', '<CR>']), ('type', 'Each call lays one more and returns the total.'), ESC, ('pause', .5),
        ('type', ':write'), ENTER, ('wait', said('Opened #1')), ('pause', 1.8)]},
    'pr-merge': {'since': 'Open', 'from': '/pull/1', 'to': '/pull/1', 'until': 'Merged', 'before': "vim.cmd('edit eggs.lua')", 'do': [
        ('pause', .5), ('type', ':AgitatePrList'), ('pause', .3), ENTER, ('wait', SHOWN % '/prs/'), ('pause', 1.1), ENTER, ('wait', SHOWN % '/pr/'), ('pause', 1.8),
        ('type', ':AgitatePrMerge -n 1 -m squash'), ('pause', .4), ENTER, ('pause', 2.4), ('type', 'm'), ('wait', said('Merged #1')), ('pause', 1.6)]},
    'issue': {'from': '/issues', 'to': '/issues/2', 'until': 'Nobody counts', 'before': "vim.cmd('edit eggs.lua')", 'do': [
        ('pause', .5), ('type', ':AgitateIssueCreate'), ('pause', .3), ENTER, ('wait', SHOWN % '/new'), ('pause', .8),
        ('type', 'Nobody counts the feathers'), ESC, ('pause', .4), ('type', ':write'), ENTER, ('wait', said('Opened #2')), ('pause', 1.2),
        # the list on GitHub is some five seconds behind a new issue
        ('type', ':AgitateIssueView -n 2'), ENTER, ('wait', SHOWN % '/issue/'), ('pause', 4),
        ('type', ':AgitateIssueList'), ENTER, ('wait', SHOWN % '/issues/'), ('pause', 1.8)]},
    'files': {'do': [
        ('pause', .5), ('type', ':AgitateFileGitignore -t Lua'), ('pause', .3), ENTER, ('wait', said('gitignore')), ('pause', .5), ('type', ':edit .gitignore'), ENTER, ('pause', 1.4),
        ('type', ':AgitateFileLicense -l mit'), ('pause', .3), ENTER, ('wait', "return vim.fn.filereadable('LICENSE') == 1"), ('pause', .5), ('type', ':edit LICENSE'), ENTER, ('pause', 2)]},
    'repo-visibility': {'since': 'eggs.lua', 'from': '', 'to': '', 'until': '404', 'before': "vim.cmd('edit README.md')", 'do': [
        ('pause', .5), ('type', ':AgitateRepoVisibility -v private'), ('pause', .4), ENTER, ('wait', said('is now private')), ('pause', 1.8)]},
}


def main(names):
    assert FONT and OWNER and TOKEN, 'needs a monospace TTF, AGITATE_OWNER and AGITATE_TOKEN'
    os.makedirs(WORK, exist_ok=True)
    for name in names:
        scene = SCENES[name]
        if scene.get('commit'):
            path, text = scene['commit']
            open(os.path.join(WORK, path), 'w').write(text)
            for argv in (['add', path], ['commit', '-qm', 'feat: count the eggs'], ['push', '-q']):
                subprocess.run(['git', *argv], cwd=WORK, check=True)
        if 'since' in scene:
            settled(scene['from'], scene['since'])
        first = [page(scene['from'])] * int(FPS * 1.8) if 'from' in scene else []
        middle = film(scene)
        if 'until' in scene:
            settled(scene['to'], scene['until'])
        last = [page(scene['to'])] * int(FPS * 2.8) if 'to' in scene else []
        frames = first + middle + last
        size = gif(frames, os.path.join(HERE, f'{name}.gif'))
        print(f'{name:16} {size / 1024:6.0f} KiB  {len(frames) / FPS:5.1f}s', flush=True)


if __name__ == '__main__':
    main(sys.argv[1:] or list(SCENES))
