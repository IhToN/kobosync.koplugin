#!/usr/bin/env python3
"""Prototype: push KOReader progress and reading time into a Kobo database.

  import.py <KoboReader.sqlite> <statistics.sqlite3> <dir with .sdr sidecars> [--apply] [--stats <state.json>] [--only <text>]

Without --apply it only prints what it would change. Run it on COPIES.
Stage 1 touches only the book row of the "content" table, and only columns
whose format was seen on a real device.
Stage 2 (--stats) also writes the reading statistics, see kobostats.py. The
state file remembers what was pushed, so that nothing is counted twice.
--only limits the run to the books whose file name contains the text.
"""
import re, sqlite3, sys, os, datetime, json
import kobostats

SESSION_GAP = 300  # seconds without a page turn that end a reading session

def sidecars(root):
    for d, _, files in os.walk(root):
        for f in files:
            if re.fullmatch(r'metadata\.[^.]+\.lua', f):
                yield os.path.join(d, f)

def field(text, name, numeric=False):
    m = re.search(r'\["%s"\] = ("?)(.*?)\1,\s*$' % re.escape(name), text, re.M)
    if not m: return None
    return float(m.group(2)) if numeric else m.group(2)

def iso(ts):
    return datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')

def main():
    kobo_path, stats_path, sdr_root = sys.argv[1:4]
    apply = '--apply' in sys.argv
    state_path = sys.argv[sys.argv.index('--stats') + 1] if '--stats' in sys.argv else None
    only = sys.argv[sys.argv.index('--only') + 1] if '--only' in sys.argv else None
    state = json.load(open(state_path)) if state_path and os.path.exists(state_path) else {}
    kobo = sqlite3.connect(kobo_path)
    stats = sqlite3.connect(stats_path)
    changed = 0
    for path in sorted(sidecars(sdr_root)):
        text = open(path, encoding='utf-8').read()
        doc = field(text, 'doc_path'); md5 = field(text, 'partial_md5_checksum')
        percent = field(text, 'percent_finished', True) or 0.0
        status = field(text, 'status'); xp = field(text, 'last_xpointer') or ''
        if not doc: continue
        if only and only not in doc: continue
        content_id = 'file://' + doc
        row = kobo.execute("select ReadStatus, ___PercentRead, DateLastRead, TimeSpentReading, Title from content where ContentType=6 and ContentID=?", (content_id,)).fetchone()
        title = os.path.basename(doc)[:38]
        if not row:
            print(f'{title:38}  not in the Kobo database, skipped'); continue
        book = stats.execute("select id from book where md5=?", (md5,)).fetchone()
        seconds = sessions = pages = 0; last = None
        if book:
            prev_end = None
            for start, dur in stats.execute("select start_time, duration from page_stat_data where id_book=? order by start_time", book):
                if prev_end is None or start - prev_end > SESSION_GAP: sessions += 1
                prev_end = start + dur; seconds += dur; pages += 1
            last = prev_end
        new_status = 2 if status == 'complete' else (1 if percent > 0 else 0)
        new_percent = 100 if new_status == 2 else int(round(percent * 100))
        chapter = None
        m = re.match(r'/body/DocFragment\[(\d+)\]', xp)
        if m:
            c = kobo.execute("select ContentID from content where ContentType=9 and BookID=? and VolumeIndex=?", (content_id, int(m.group(1)) - 1)).fetchone()
            chapter = c[0] if c else None
        old_status, old_percent, old_date, old_time, _ = row
        # never move Kobo backwards
        if int(old_status or 0) > new_status or int(old_percent or 0) > new_percent:
            print(f'{title:38}  Kobo is ahead ({old_percent}%), skipped'); continue
        sets = {'ReadStatus': new_status, '___PercentRead': new_percent, 'FirstTimeReading': 'false' if new_status else 'true'}
        if seconds: sets['TimeSpentReading'] = max(seconds, int(old_time or 0))
        if last: sets['DateLastRead'] = iso(last)
        if chapter and new_status == 1: sets['ChapterIDBookmarked'] = chapter
        print(f"{title:38}  {old_percent:>3}% -> {new_percent:>3}%  status {old_status}->{new_status}  {seconds/3600:6.1f} h  {sessions:4} sessions  {pages:5} page turns  chapter {'ok' if chapter else '-'}")
        if state_path and book:
            mime = kobo.execute("select MimeType from content where ContentType=6 and ContentID=?", (content_id,)).fetchone()[0]
            times, dsec, dses = kobostats.koreader_sessions(stats, book[0], state.get(content_id, 0))
            if times:
                print(f"{'':38}  statistics: +{dsec/3600:.1f} h, +{dses} sessions, +{len(times)} page turns")
                if apply:
                    kobostats.push(kobo, content_id, mime, times, dsec, dses)
                    state[content_id] = times[-1]
        if apply:
            kobo.execute("update content set " + ", ".join(f"{k}=?" for k in sets) + " where ContentType=6 and ContentID=?", (*sets.values(), content_id))
            changed += 1
    if apply:
        kobo.commit()
        print('\nupdated', changed, 'books; integrity:', kobo.execute('pragma integrity_check').fetchone()[0])
        if state_path:
            json.dump(state, open(state_path, 'w'), indent=1)
            print('statistics checksums valid: %d of %d' % kobostats.verify(kobo))

main()
