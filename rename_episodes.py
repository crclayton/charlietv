#!/usr/bin/env python3
"""
Rename video files to: Show_Name_SxxExx_Episode_Title.ext (or Title_Year.ext),
rename matching subtitles with them, flatten TV/<Show>/Season_N/ folders into
TV/<Show>/, flatten Movies/<Folder>/ and New/<Folder>/ into
Movies/ and New/, and clean folder names under Movies/New/TV.
Only Movies/, New/ and TV/ (whichever exist) are touched.
Run without arguments for dry-run. Pass --execute to actually rename.
Pass --show-skipped to also print files that can't be auto-renamed.
"""
import os
import re
import sys

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
VIDEO_EXTS = {'.mkv', '.mp4', '.avi'}

# Episode code patterns — groups numbered in order of alternation:
#  1,2 → S01E01 / S01_E01 / S01-E01
#  3,4 → 1x01  (NxNN)
#  5,6 → Season 2 Episode 10
#  7   → EP01  (implied season 1)
#  8   → Episode 01 (implied season 1)
EP_PATTERN = re.compile(
    r'(?:'
    r'[Ss](\d{1,2})[\s._-]?[Ee](\d{1,2})'                              # S01E01 / S01_E01
    r'|(\d{1,2})[xX](\d{1,2})'                                          # 1x01
    r'|[Ss]eason[\s._-]?(\d+)[\s._-]?[Ee]pisode[\s._-]?(\d{1,2})'     # Season 2 Episode 10
    r'|(?<![A-Za-z])EP(\d{1,2})(?![A-Za-z])'                           # EP01  (Planet Earth)
    r'|(?<![A-Za-z])Episode[\s._-]?(\d{1,2})(?!\d)'                    # Episode 01 (The Pacific)
    r')'
)

TECH_SET = {
    # Resolutions (also caught by RESOLUTION_RE)
    '480p', '576p', '720p', '1080p', '2160p', '4k',
    # Sources
    'bluray', 'bdrip', 'brrip', 'hddvd', 'bdmux',
    'webdl', 'webrip', 'webmux', 'dlmux', 'nfrip', 'hdrip',
    'dvdrip', 'dvdscr', 'dvd', 'hdtv', 'pdtv', 'sdtv', 'ws',
    # Streaming services / piracy labels
    'amzn', 'dsnp', 'hmax', 'pcok', 'primewire',
    # Video codecs
    'x264', 'x265', 'h264', 'h265', 'hevc', 'avc', 'av1', 'xvid', 'divx',
    # Audio
    'ac3', 'aac', 'flac', 'dts', 'eac3', 'atmos', 'truehd', 'opus',
    '6ch', 'dd5', 'mp3',
    # Bit depth / HDR
    '10bit', '8bit', 'hdr', 'sdr', 'dovi', 'hdr10',
    # Language codes (common in multi-audio releases)
    'ita', 'eng', 'multi', 'dubbed', 'sub', 'subs',
    # Release modifiers
    'repack', 'proper', 'remux', 'remastered',
    # Encoding metrics / tools
    'ssim',
    # Release groups that are never real title words
    'yify', 'yts', 'rarbg', 'etrg', 'mircrew', 'eztv', 'tgx',
    # Subtitle-file labels
    'subtitles', 'multisub',
}

RESOLUTION_RE   = re.compile(r'^\d{3,4}[pPiI]\d*$')  # 720p / 1080i / 720p30
SIZE_RE         = re.compile(r'^\d+(?:\.\d+)?(?:MB|GB)$', re.IGNORECASE)  # 800MB
SOURCE_PREFIX_RE = re.compile(r'^(?:brrip|bdrip|webrip|dvdrip|hdrip)', re.IGNORECASE)  # BRRip450MB
CHECKSUM_RE     = re.compile(r'^[0-9a-fA-F]{7,9}$')
CHANNELS_RE     = re.compile(r'^\d\.\d$')           # 5.1 / 2.0 / 7.1
YEAR_RE         = re.compile(r'^(?:19|20)\d{2}$')   # standalone release year
ENCODER_TAG_RE  = re.compile(r'^[a-zA-Z]{2,5}\d{2,4}$')  # jpv711, FS85
# Detects a secondary episode code in title position (multi-episode files):
# matches things like  3x18  e24  E18
SECONDARY_EP_RE = re.compile(r'^(?:[Ss]?\d{1,2}[xX]|[eE])\d{1,2}$')


def normalize_compound_tokens(s):
    """Collapse hyphenated tech tokens before splitting so they stay as one token."""
    s = re.sub(r'(?i)(?<![a-z])web[-._ ]dl(?![a-z])',   'WEBDL',  s)
    s = re.sub(r'(?i)(?<![a-z])web[-._ ]rip(?![a-z])',  'WEBRIP', s)
    s = re.sub(r'(?i)(?<![a-z])blu[-._ ]ray(?![a-z])',  'BLURAY', s)
    s = re.sub(r'(?i)\b10[-.]bit\b',    '10bit',  s)
    s = re.sub(r'(?i)\bh[.]26([45])\b', r'H26\1', s)
    return s


def is_tech(token):
    t = token.lower().strip('._-')
    if not t:
        return False
    if t in TECH_SET:
        return True
    if RESOLUTION_RE.match(token):
        return True
    if CHECKSUM_RE.match(token):
        return True
    if CHANNELS_RE.match(token):
        return True
    if SIZE_RE.match(token) or SOURCE_PREFIX_RE.match(token):
        return True
    if YEAR_RE.match(token):
        return True
    return False


def is_encoder_tag(token):
    """Trailing uploader/encoder tags like jpv711 that aren't real title words."""
    return bool(ENCODER_TAG_RE.match(token))


failed_renames = []


def safe_rename(src, dst):
    """os.rename, but print and record the error instead of crashing (e.g. a
    file the filesystem can't stat: OSError [Errno 22] Invalid argument)."""
    try:
        os.rename(src, dst)
        return True
    except OSError as e:
        print(f"  FAILED: couldn't rename {os.path.relpath(src, BASE_DIR)}: {e.strerror} — skipping.\n")
        failed_renames.append(src)
        return False


SEASON_WORD_RE = re.compile(r'^(?:season|complete|series|vol|volume)$', re.IGNORECASE)
DIR_SEASON_RE  = re.compile(r'^[Ss]\d{2}')  # S01, S01-S07, etc.


def clean_dir_show_name(dirname):
    """Strip tech/release junk from a directory name to get just the show name."""
    s = normalize_compound_tokens(dirname)
    tokens = re.split(r'[_.\-\s]+', s)
    name_tokens = []
    for tok in tokens:
        tok = tok.strip()
        if not tok:
            continue
        if is_tech(tok):
            break
        if SEASON_WORD_RE.match(tok):
            break
        if DIR_SEASON_RE.match(tok):
            break
        name_tokens.append(tok)
    if name_tokens:
        return '_'.join(name_tokens)
    return re.sub(r'[._\-\s]+', '_', dirname).strip('_')


SITE_PREFIX_RE = re.compile(r'(?i)^www\.[\w-]+?\.(?:com|org|net|to|me)[-_.\s]*')
POSSESSIVE_RE  = re.compile(r'(?<=[A-Za-z])[._](s|t|ll|re|ve)(?=[._\-\s]|$)')  # Satan_s → Satans, wasn_t → wasnt


def build_plain_name(stem, ext):
    """Movies/specials with no episode code: Title.Year.ext (year optional)."""
    s = SITE_PREFIX_RE.sub('', stem)
    s = normalize_compound_tokens(s)
    tokens = [t for t in re.split(r'[._\-\s,]+', s) if t]

    year = None
    if (tokens and YEAR_RE.match(tokens[0])   # 1996-VeggieTales-... → year at end
            and not (len(tokens) > 1 and YEAR_RE.match(tokens[1]))):  # 1917_2019 is a title
        year = tokens.pop(0)

    title_tokens = []
    for i, tok in enumerate(tokens):
        if YEAR_RE.match(tok) and title_tokens:
            year = year or tok
            nxt = tokens[i + 1] if i + 1 < len(tokens) else None
            if nxt is None or is_tech(nxt):
                break
            continue   # year mid-title (Christmas-1998-Storybook_Friends-...)
        if YEAR_RE.match(tok) and i + 1 < len(tokens) and YEAR_RE.match(tokens[i + 1]):
            title_tokens.append(tok)   # 1917_2019 → the title is 1917
            continue
        if is_tech(tok):
            break
        title_tokens.append(tok)

    while title_tokens and is_encoder_tag(title_tokens[-1]):
        title_tokens.pop()

    if not title_tokens:
        return None, "couldn't find a title"
    parts = title_tokens + ([year] if year else [])
    return '_'.join(parts) + ext.lower(), None


def build_new_name(dirpath, filename):
    stem, ext = os.path.splitext(filename)
    if ext.lower() not in VIDEO_EXTS:
        return None, "not a video file"
    new_stem, err = build_clean_stem(dirpath, stem)
    return (new_stem + ext.lower(), None) if new_stem else (None, err)


def build_clean_stem(dirpath, stem):
    """The cleaned name (no extension) for a video's stem."""
    stem = POSSESSIVE_RE.sub(r'\1', stem)

    m = EP_PATTERN.search(stem)
    if not m:
        return build_plain_name(stem, '')

    # Prefer the filename prefix (before episode code) as show name — it's
    # already clean. Fall back to stripping tech tags from the directory name.
    prefix = stem[:m.start()].strip('._- ')
    if prefix:
        show_name = re.sub(r'[._\-\s,]+', '_', prefix).strip('_')
    else:
        show_name = clean_dir_show_name(os.path.basename(dirpath))

    g = m.groups()
    if g[0] is not None:       # S01E01 form
        season, episode = g[0], g[1]
    elif g[2] is not None:     # NxNN form
        season, episode = g[2], g[3]
    elif g[4] is not None:     # Season N Episode N form
        season, episode = g[4], g[5]
    elif g[6] is not None:     # EP01 form (Planet Earth etc.)
        season, episode = '1', g[6]
    else:                      # Episode N form (The Pacific etc.)
        season, episode = '1', g[7]
    ep_code = f"S{int(season):02d}E{int(episode):02d}"

    after = stem[m.end():]

    # Detect split-file suffix before discarding tech info
    part_match = re.search(r'[._]part(\d+)$', after, re.IGNORECASE)
    part_suffix = f"_part{part_match.group(1)}" if part_match else ""

    after = re.sub(r'^[._\-\s,]+', '', after)
    after = normalize_compound_tokens(after)

    tokens = re.split(r'[._\-\s,]+', after)
    title_tokens = []
    for tok in tokens:
        tok = tok.strip()
        if not tok:
            continue
        if is_tech(tok):
            break
        if SECONDARY_EP_RE.match(tok):  # extra episode code in multi-ep files
            continue
        title_tokens.append(tok)

    while title_tokens and is_encoder_tag(title_tokens[-1]):
        title_tokens.pop()

    title = '_'.join(title_tokens)

    base = f"{show_name}_{ep_code}_{title}" if title else f"{show_name}_{ep_code}"
    return base + part_suffix, None


SUB_EXTS     = {'.srt', '.ass', '.ssa', '.sub', '.idx', '.vtt'}
MEDIA_ROOTS  = ('Movies', 'New', 'TV')
DIR_SEASON_NUM_RE = re.compile(
    r'(?i)season[\s._-]?(\d{1,2})(?!\d)|(?<![A-Za-z0-9])S(\d{1,2})(?![\dEe-])')


# Trailing subtitle tags kept as-is: Movie.eng.srt, Movie.NUita.srt, Elf.2_Eng.srt
SUB_TAGS = {
    'en', 'eng', 'english', 'ita', 'italian', 'es', 'spa', 'spanish',
    'fr', 'fre', 'fra', 'french', 'ger', 'deu', 'german', 'pt', 'por',
    'nl', 'dut', 'ru', 'rus', 'ja', 'jpn', 'zh', 'chi', 'ko', 'kor',
    'sv', 'swe', 'nor', 'dan', 'fi', 'fin', 'pl', 'pol', 'ar', 'ara',
    'heb', 'tr', 'tur', 'gre', 'hu', 'hun', 'cs', 'cze', 'ro', 'rum',
    'ukr', 'uk', 'vie', 'vi', 'tha', 'th', 'ind', 'id', 'may', 'msa', 'ms',
    'nob', 'nno', 'fil', 'tgl', 'hrv', 'hr', 'srp', 'sr', 'bul', 'bg',
    'slv', 'sl', 'slk', 'slo', 'sk', 'est', 'et', 'lav', 'lv', 'lit', 'lt',
    'cat', 'ca', 'glg', 'eus', 'baq', 'isl', 'ice', 'fas', 'per', 'hin',
    'ben', 'tam', 'tel', 'urd', 'zho', 'chs', 'cht', 'ell', 'ces', 'ron',
    'nld', 'fra', 'swe', 'ukrainian', 'portuguese', 'brazilian', 'chinese',
    'traditional', 'simplified', 'japanese', 'korean', 'russian', 'dutch',
    'arabic', 'greek', 'hebrew', 'turkish', 'polish', 'swedish', 'danish',
    'norwegian', 'finnish', 'czech', 'hungarian', 'romanian', 'vietnamese',
    'thai', 'indonesian', 'malay', 'croatian', 'serbian', 'bulgarian',
    'forced', 'sdh', 'cc', 'hi', 'default', 'multisub',
}
SUB_TAG_RE = re.compile(r'^(?:nu[a-z]{2,3}|\d+_[a-z]+)$', re.IGNORECASE)


def split_sub_tags(stem):
    """'Movie.720p.x264.eng.forced' → ('Movie.720p.x264', '.eng.forced')."""
    parts = stem.split('.')
    i = len(parts)
    while i > 1 and (parts[i - 1].lower() in SUB_TAGS or SUB_TAG_RE.match(parts[i - 1])):
        i -= 1
    return '.'.join(parts[:i]), ''.join('.' + p for p in parts[i:])


def build_sub_name(dirpath, filename, renamed, kept):
    """New name for a subtitle file, or None to leave it.
    renamed: {old video stem: new video stem} for this folder.
    kept: stems of videos in this folder that keep their name."""
    stem, ext = os.path.splitext(filename)
    # Named after a renamed video with only language tags after it.
    for old in sorted(renamed, key=len, reverse=True):
        if stem.startswith(old):
            base, tags = split_sub_tags(stem[len(old):])
            if not base:
                return renamed[old] + tags + ext.lower()
    if any(stem == k or stem.startswith(k + '.') for k in kept):
        return None
    # Otherwise clean it on its own, the same way its video's name was cleaned.
    base, tags = split_sub_tags(stem)
    new_stem, _ = build_clean_stem(dirpath, base)
    return new_stem + tags + ext.lower() if new_stem else None


def build_dir_name(rel_parts):
    """rel_parts: path components under BASE_DIR, e.g. ('TV', 'Mad_Men_2007_S01-S07...')."""
    name = POSSESSIVE_RE.sub(r'\1', rel_parts[-1])
    if rel_parts[0] == 'TV' and len(rel_parts) >= 3:        # season folder
        m = DIR_SEASON_NUM_RE.search(name)
        if m:
            return f"Season_{int(m.group(1) or m.group(2))}"
    if rel_parts[0] == 'TV' and len(rel_parts) == 2:        # show folder
        return re.sub(r'[._\-\s,]+', '_', clean_dir_show_name(name)).strip('_')
    new, err = build_plain_name(name, '')                    # movie folder (or Subs etc.)
    return new if new else rel_parts[-1]


def flatten_tv_seasons(dry_run, moves):
    """Move everything in TV/<Show>/<subdir>/... up into TV/<Show>/ and remove
    the emptied subdirs. Videos without an episode code stay put (their season
    would be lost), as does anything whose target name already exists.
    Each planned move is recorded in moves as {old path: new path}."""
    moved = 0
    tv = os.path.join(BASE_DIR, 'TV')
    if not os.path.isdir(tv):
        return 0
    for show in sorted(os.listdir(tv)):
        show_dir = os.path.join(tv, show)
        if not os.path.isdir(show_dir):
            continue
        claimed = set(os.listdir(show_dir))
        for dirpath, _, filenames in sorted(os.walk(show_dir)):
            if dirpath == show_dir:
                continue
            rel_dir = os.path.relpath(dirpath, BASE_DIR)
            for f in sorted(filenames):
                ext = os.path.splitext(f)[1].lower()
                if ext in VIDEO_EXTS and not EP_PATTERN.search(f):
                    print(f"  KEEP [{rel_dir}] {f}  (no episode code — season would be lost)")
                    continue
                if f in claimed:
                    print(f"  ERROR [{rel_dir}] {f}  — already exists in {show}/, skipping.")
                    continue
                print(f"  FLATTEN [{rel_dir}] {f} → TV/{show}/")
                src, dst = os.path.join(dirpath, f), os.path.join(show_dir, f)
                if not dry_run and not safe_rename(src, dst):
                    continue
                claimed.add(f)
                moved += 1
                moves[src] = dst
        if not dry_run:
            for dirpath, _, _ in os.walk(show_dir, topdown=False):
                try:
                    if dirpath != show_dir and not os.listdir(dirpath):
                        os.rmdir(dirpath)
                except OSError as e:
                    print(f"  FAILED: couldn't remove {dirpath}: {e.strerror}")
    if moved:
        print()
    return moved


def flatten_movies(dry_run, moves, root='Movies'):
    """Move everything in <root>/<Folder>/... up into <root>/ (Movies/ or New/) and remove the
    emptied folders. Files whose names don't start with the folder's video
    name (e.g. Subs/2_Eng.srt) are prefixed with it so they stay associated
    and don't collide: Elf_2003.2_Eng.srt. Planned moves go in moves, as above."""
    moved = 0
    movies = os.path.join(BASE_DIR, root)
    if not os.path.isdir(movies):
        return 0
    claimed = set(os.listdir(movies))
    for folder in sorted(os.listdir(movies)):
        folder_dir = os.path.join(movies, folder)
        if not os.path.isdir(folder_dir):
            continue
        files = [(dp, f) for dp, _, fs in sorted(os.walk(folder_dir)) for f in sorted(fs)]
        video_stems = [os.path.splitext(f)[0] for _, f in files
                       if os.path.splitext(f)[1].lower() in VIDEO_EXTS]
        prefix = video_stems[0] if len(video_stems) == 1 else folder
        for dirpath, f in files:
            rel_dir = os.path.relpath(dirpath, BASE_DIR)
            new = f
            if not any(f.startswith(s) for s in video_stems):
                new = f"{prefix}.{f}"
            if new in claimed:
                print(f"  ERROR [{rel_dir}] {f}  — {new} already exists in {root}/, skipping.")
                continue
            print(f"  FLATTEN [{rel_dir}] {f} → {root}/{new}")
            src, dst = os.path.join(dirpath, f), os.path.join(movies, new)
            if not dry_run and not safe_rename(src, dst):
                continue
            claimed.add(new)
            moved += 1
            moves[src] = dst
        if not dry_run:
            for dirpath, _, _ in os.walk(folder_dir, topdown=False):
                try:
                    if not os.listdir(dirpath):
                        os.rmdir(dirpath)
                except OSError as e:
                    print(f"  FAILED: couldn't remove {dirpath}: {e.strerror}")
    if moved:
        print()
    return moved


def rename_dirs(dry_run, present):
    """Clean folder names under Movies/, New/ and TV/, deepest first.
    present is the set of file paths after flattening. In a dry run the
    flattened-out folders are still on disk, so folders the flatten step would
    have emptied and removed (any below TV/<Show>/, Movies/ or New/ with no
    file left under them) are skipped, as they're already gone in --execute."""
    occupied = set()
    for path in present:
        d = os.path.dirname(path)
        while d.startswith(BASE_DIR) and d not in occupied:
            occupied.add(d)
            d = os.path.dirname(d)

    def removed(dirpath):
        rel_parts = os.path.relpath(dirpath, BASE_DIR).split(os.sep)
        flattened_depth = 3 if rel_parts[0] == 'TV' else 2
        return len(rel_parts) >= flattened_depth and dirpath not in occupied

    count = 0
    for root in MEDIA_ROOTS:
        top = os.path.join(BASE_DIR, root)
        if not os.path.isdir(top):
            continue
        for dirpath, dirnames, _ in os.walk(top, topdown=False):
            if dirpath == top or (dry_run and removed(dirpath)):
                continue
            rel_parts = tuple(os.path.relpath(dirpath, BASE_DIR).split(os.sep))
            old = rel_parts[-1]
            new = build_dir_name(rel_parts)
            if new == old:
                continue
            target = os.path.join(os.path.dirname(dirpath), new)
            print(f"  DIR [{os.path.dirname(os.path.relpath(dirpath, BASE_DIR))}]")
            print(f"  OLD: {old}/")
            print(f"  NEW: {new}/")
            print()
            if os.path.exists(target) and not (dry_run and removed(target)):
                print("  ERROR: target folder already exists — skipping.")
                continue
            if not dry_run and not safe_rename(dirpath, target):
                continue
            count += 1
    return count


def main():
    dry_run      = '--execute' not in sys.argv
    show_skipped = '--show-skipped' in sys.argv

    if dry_run:
        print("DRY RUN — no files will be changed. Pass --execute to rename.\n")

    moves = {}
    flattened = flatten_tv_seasons(dry_run, moves)
    flattened_movies = flatten_movies(dry_run, moves, 'Movies')
    flattened_new = flatten_movies(dry_run, moves, 'New')

    # Every file path as it is after flattening. With --execute the files have
    # really moved; in a dry run they haven't, so apply the planned moves here
    # so the preview below sees the same layout --execute would.
    present = set()
    for root in MEDIA_ROOTS:
        for dirpath, _, filenames in os.walk(os.path.join(BASE_DIR, root)):
            for f in filenames:
                path = os.path.join(dirpath, f)
                present.add(moves.get(path, path) if dry_run else path)
    layout = sorted((os.path.split(p) for p in present),
                    key=lambda df: (df[0].split(os.sep), df[1]))

    total = renamed = skipped = collisions = 0
    seen_targets = {}
    video_renames = {}   # dirpath → {old stem: new stem}
    video_kept = {}      # dirpath → stems of videos keeping their name

    for dirpath, filename in layout:
        _, ext = os.path.splitext(filename)
        if ext.lower() not in VIDEO_EXTS:
            continue
        total += 1

        new_name, err = build_new_name(dirpath, filename)
        if err or new_name == filename:
            video_kept.setdefault(dirpath, set()).add(os.path.splitext(filename)[0])
        if err:
            skipped += 1
            if show_skipped:
                rel = os.path.relpath(os.path.join(dirpath, filename), BASE_DIR)
                print(f"SKIP  {rel}  ({err})")
            continue

        if new_name == filename:
            continue

        old_path = os.path.join(dirpath, filename)
        new_path = os.path.join(dirpath, new_name)

        if new_path in seen_targets:
            collisions += 1
            rel = os.path.relpath(dirpath, BASE_DIR)
            print(f"COLLISION [{rel}]")
            print(f"  {filename!r} → {new_name!r}")
            print(f"  already claimed by {seen_targets[new_path]!r}")
            print(f"  One of these is likely a duplicate — delete it manually.")
            print()
            continue
        seen_targets[new_path] = filename

        rel_dir = os.path.relpath(dirpath, BASE_DIR)
        print(f"  [{rel_dir}]")
        print(f"  OLD: {filename}")
        print(f"  NEW: {new_name}")
        print()

        if new_path in present:
            print(f"  ERROR: target already exists on disk — skipping.")
            collisions += 1
            video_kept.setdefault(dirpath, set()).add(os.path.splitext(filename)[0])
        elif not dry_run and not safe_rename(old_path, new_path):
            video_kept.setdefault(dirpath, set()).add(os.path.splitext(filename)[0])
        else:
            renamed += 1
            present.discard(old_path)
            present.add(new_path)
            video_renames.setdefault(dirpath, {})[os.path.splitext(filename)[0]] = \
                os.path.splitext(new_name)[0]

    subs_renamed = 0
    for dirpath, filename in layout:
        if os.path.splitext(filename)[1].lower() not in SUB_EXTS:
            continue
        new_name = build_sub_name(dirpath, filename, video_renames.get(dirpath, {}),
                                  video_kept.get(dirpath, set()))
        if not new_name or new_name == filename:
            continue
        old_path = os.path.join(dirpath, filename)
        new_path = os.path.join(dirpath, new_name)
        rel_dir = os.path.relpath(dirpath, BASE_DIR)
        print(f"  SUB [{rel_dir}]")
        print(f"  OLD: {filename}")
        print(f"  NEW: {new_name}")
        if new_path in present or new_path in seen_targets:
            print(f"  ERROR: {new_name} already exists — skipping.\n")
            collisions += 1
            continue
        print()
        if not dry_run and not safe_rename(old_path, new_path):
            continue
        seen_targets[new_path] = filename
        subs_renamed += 1
        present.discard(old_path)
        present.add(new_path)

    dir_renames = rename_dirs(dry_run, present)

    action = "Would rename" if dry_run else "Renamed"
    print("─" * 60)
    print(f"{'Would flatten' if dry_run else 'Flattened'}       : {flattened}  (season files → show folder)")
    print(f"{'Would flatten' if dry_run else 'Flattened'}       : {flattened_movies}  (movie folder files → Movies/)")
    print(f"{'Would flatten' if dry_run else 'Flattened'}       : {flattened_new}  (movie folder files → New/)")
    print(f"Total video files   : {total}")
    print(f"{action}          : {renamed}")
    print(f"{action} subtitles: {subs_renamed}")
    print(f"Skipped (no title)  : {skipped}")
    if collisions:
        print(f"Collisions          : {collisions}  ← review manually")
    dir_action = "Would rename" if dry_run else "Renamed"
    print(f"{dir_action} folders : {dir_renames}")
    if failed_renames:
        print(f"Failed renames      : {len(failed_renames)}  ← filesystem errors, check the drive:")
        for p in failed_renames:
            print(f"  {os.path.relpath(p, BASE_DIR)}")


if __name__ == '__main__':
    main()
