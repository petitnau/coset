#!/usr/bin/env python3
"""Build-tree changes to the pinned TeX Live sources, GPL-2.0-or-later.

Do not change the download or the installed TeX distribution. Fail closed if
the generated routines differ. Use the same pristine inputs on every rebuild.
"""
from pathlib import Path
import re
import sys

here = Path(__file__).resolve().parent
src, build = [Path(p) / 'texk/web2c' for p in sys.argv[1:]]
notice = '/* Modified for the Coset page worker, 2026-12-16. See typeset/Native. */\n'


def replace(text, old, new):
    if text.count(old) != 1:
        raise ValueError(f'Unexpected pdfTeX sources near {old!r}')
    return text.replace(old, new)


def emit(path, text):
    target = build / path
    new = notice + text
    if not target.is_file() or target.read_text() != new:
        target.write_text(new)


extra = (src / 'pdftexdir/pdftexextra.c').read_text()
lib = (src / 'lib/texmfmp.c').read_text()
lib = replace(lib, '  maininit (ac, av);',
              '  coset_init();\n  maininit (ac, av);')
lib = replace(lib, 'input_line (FILE *f)\n{',
              'input_line (FILE *f)\n{\n  coset_line(f, totalpages);')
emit('pdftexdir/pdftexextra.c', replace(
    extra, '#include <lib/texmfmp.c>',
    'extern void coset_init(void);\nextern void coset_line(void *,int);\n' + lib))

# Ship a complete PDF prefix, never a partial PDF stream. Do so after the
# outer page, not an embedded XObject. Skip freeing the engine's object
# graph immediately before process exit. Leave TeX's expansion, pagination
# and actual page streams intact.
original = build / 'pdftex0.orig.c'
if not original.exists():
    original.write_bytes((build / 'pdftex0.c').read_bytes())
code = original.read_text()
ship = re.search(r'(?s)\nzpdfshipout\s*\([^{};]{0,400}\).*?(\n\})', code)
if ship is None or 'boolean shippingpage' not in ship.group():
    raise ValueError('Missing pdfTeX shipout')
hook = '''
  if (shippingpage && coset_page(totalpages)) {
    if (history >= 2) _exit(83);
    closefilesandterminate();
    coset_done();
  }
'''
code = ('extern int coset_page(int);\nextern void coset_done(void);\n'
        + code[:ship.start(1)] + hook + code[ship.start(1):])
code = replace(code, 'libpdffinish () ;', '/* process exits after closing pdffile */')
# pdfcompresslevel belongs to the pinned web2c output. Stop compressing
# font files and dictionaries when the worker is already finalizing.
if not re.search(r'getpdfcompresslevel \( void \).*?Result = eqtb \[29343 \]\.cint', code, re.S):
    raise ValueError('Unknown pdfTeX register layout')
at_fonts = 'fixedgentounicode = eqtb [29367 ].cint ;'
code = replace(code, at_fonts, 'eqtb [29343 ].cint = 0;\n          ' + at_fonts)
emit('pdftex0.c', code)

zipper = (src / 'pdftexdir/writezip.c').read_text()
emit('pdftexdir/writezip.c',
     replace(zipper, 'int level = getpdfcompresslevel();', 'int level = 1;'))

# Read the font dictionary up through the start of Subrs on every run.
# The separate cache can then skip only the charstring processing.
t1 = (src / 'pdftexdir/writet1.c').read_text()
t1 = replace(t1, 'getc(t1_file)', 'getc_unlocked(t1_file)')
t1 = replace(t1, 'feof(t1_file)', 'feof_unlocked(t1_file)')
t1 = replace(t1, '''static void t1_read_subrs(void)
{
    int i, s;
    cs_entry *ptr;
    t1_getline();''', '''static void coset_type1_header(void)
{
    t1_getline();''')
t1 = replace(t1, '  found:\n    t1_cs = true;', '''}

static void t1_read_subrs(void)
{
    int i, s;
    cs_entry *ptr;
  found:
    t1_cs = true;''')
t1 = replace(t1, '''    t1_read_subrs();
    t1_subset_charstrings();
    t1_subset_end();''', '''    coset_type1_header();
    coset_subset();''')
entry = 'void writet1(fd_entry *fd)'
cache = (here / 'font-cache.inc').read_text()
if sys.platform.startswith("linux"):
    # Keep the generated Apple source byte-for-byte stable. writet1.c
    # embeds line numbers in assertions, including after this injection.
    cache = 'extern int coset_descriptor_path(int, char *);\n' + cache
    cache = replace(cache, 'fcntl(fileno(t1_file), F_GETPATH, location)',
                    'coset_descriptor_path(fileno(t1_file), location)')
    cache = replace(cache, 'strncmp(location, "/usr/local/texlive/", sizeof("/usr/local/texlive/")-1)',
                    '''(strncmp(location, "/usr/share/texlive/", sizeof("/usr/share/texlive/")-1)
            && strncmp(location, "/usr/share/texmf/", sizeof("/usr/share/texmf/")-1))''')
    cache = replace(cache, 's.st_ctimespec', 's.st_ctim')
emit('pdftexdir/writet1.c', replace(t1, entry, cache + '\n\n' + entry))

util = (src / 'pdftexdir/utils.c').read_text()
emit('pdftexdir/utils.c', replace(util, 'void fb_flush(void)', '''void coset_append(const unsigned char *src, unsigned len)
{
    alloc_array(fb, len, SMALL_ARRAY_SIZE);
    memcpy(fb_ptr, src, len);
    fb_ptr += len;
}

void fb_flush(void)'''))
