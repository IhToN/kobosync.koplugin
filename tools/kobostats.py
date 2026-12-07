"""Stage 2: write KOReader reading statistics into Kobo's Event table.

Kobo's statistics screen reads two records per book:
  EventType 46  page turns   (EventCount = number of page turns)
  EventType 3   reading sessions
Both carry the same serialized map in ExtraData, with the total reading
seconds and sessions. Every record is guarded by an MD5 checksum.

Only what KOReader added since the last run is pushed (kept in a state file),
so reading done in Kobo's own reader is preserved and nothing is counted twice.
"""
import copy, datetime, hashlib
from qvariant import Typed, loads, dumps

SESSION_GAP = 300  # seconds without a page turn that end a reading session
INT, UINT, STR, MAP, LIST, INVALID = 2, 3, 10, 8, 9, 0

def checksum(content_id, count, etype, blob, first, last):
    parts = [content_id, str(count), str(etype), blob, first, last]
    data = b''.join(p if isinstance(p, bytes) else p.encode() for p in parts if p is not None)
    return hashlib.md5(data + b'kobo.rules').hexdigest()

def occurrence(ts):
    return datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.000')

def iso(ts):
    return datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')

def get(m, key):
    for k, v in m:
        if k == key: return v
    return None

def put(m, key, value):
    for i, (k, _) in enumerate(m):
        if k == key:
            m[i] = (k, value); return
    m.append((key, value))
    m.sort(key=lambda kv: kv[0], reverse=True)   # Qt writes the keys in descending order

def new_map(content_id, mime):
    fmt = {'application/epub+zip': 'EPUB', 'application/x-kobo-epub+zip': 'KEPUB', 'application/pdf': 'PDF'}.get(mime, 'EPUB')
    ga4 = [('orientation', Typed(STR, 'Portrait')), ('book_type', Typed(STR, 'NotSet')),
           ('book_id', Typed(STR, content_id)), ('book_format', Typed(STR, fmt))]
    m = [('ViewType', Typed(STR, 'ReadingView')), ('StartPercentage', Typed(INVALID, None, 1)),
         ('PagesTurnedThisSession', Typed(INT, 0)), ('Orientation', Typed(STR, 'Portrait')),
         ('GA4', Typed(MAP, ga4)), ('ContentType', Typed(STR, mime)), ('ButtonPressCount', Typed(INVALID, None, 1))]
    m.sort(key=lambda kv: kv[0], reverse=True)
    return m

def koreader_sessions(stats, book_id, after):
    """Page turns KOReader recorded after the timestamp `after`:
    (list of start times, seconds, sessions)"""
    times, seconds, sessions, prev_end = [], 0, 0, None
    for start, dur in stats.execute("select start_time, duration from page_stat_data where id_book=? and start_time>? order by start_time", (book_id, after)):
        if prev_end is None or start - prev_end > SESSION_GAP: sessions += 1
        prev_end = start + dur; seconds += dur; times.append(start)
    return times, seconds, sessions

def push(kobo, content_id, mime, times, seconds, sessions):
    """Add the given KOReader reading to the two Event records of a book."""
    rows = {}
    for etype in (46, 3):
        r = kobo.execute("select EventCount, FirstOccurrence, LastOccurrence, CAST(ExtraData AS BLOB) from Event where EventType=? and ContentID=?", (etype, content_id)).fetchone()
        rows[etype] = r
    base = rows[46] or rows[3]
    m = loads(base[3]) if base and base[3] else new_map(content_id, mime)
    # the type 3 record holds one more timestamp than the type 46 one: start from the page-turn list
    if rows[46] and rows[46][3]: m = loads(rows[46][3])
    stamps = get(m, 'eventTimestamps'); stamps = list(stamps.v) if stamps else []
    counts = get(m, 'wordCounts'); counts = list(counts.v) if counts else []
    stamps += [Typed(UINT, t) for t in times]
    counts += [Typed(INT, 0) for _ in times]
    old_sec = get(m, 'ExtraDataReadingSeconds'); old_ses = get(m, 'ExtraDataReadingSessions')
    put(m, 'ExtraDataReadingSeconds', Typed(INT, (old_sec.v if old_sec else 0) + seconds))
    put(m, 'ExtraDataReadingSessions', Typed(INT, (old_ses.v if old_ses else 0) + sessions))
    if not get(m, 'ExtraDataDateCreated'): put(m, 'ExtraDataDateCreated', Typed(STR, iso(times[0])))
    if not get(m, 'wordsRead'): put(m, 'wordsRead', Typed(INT, 0))
    put(m, 'wordCounts', Typed(LIST, counts))
    last = occurrence(times[-1])

    m46 = copy.deepcopy(m); put(m46, 'eventTimestamps', Typed(LIST, stamps))
    m3 = copy.deepcopy(m);  put(m3, 'eventTimestamps', Typed(LIST, stamps + [Typed(UINT, times[-1])]))
    out = {
        46: ((rows[46][0] if rows[46] else 0) + len(times), (rows[46][1] if rows[46] and rows[46][1] else occurrence(times[0])), last, dumps(m46)),
        3:  ((rows[3][0] if rows[3] else 0) + sessions, (rows[3][1] if rows[3] else None), last, dumps(m3)),
    }
    for etype, (count, first, last_, blob) in out.items():
        kobo.execute("insert or replace into Event (EventType, FirstOccurrence, LastOccurrence, EventCount, ContentID, ExtraData, Checksum) values (?,?,?,?,?,CAST(? AS TEXT),?)",
                     (etype, first, last_, count, content_id, blob, checksum(content_id, count, etype, blob, first, last_)))

def verify(kobo):
    """(valid, total) checksums of the Event table"""
    ok = n = 0
    for cid, cnt, et, blob, first, last, cs in kobo.execute("select ContentID, EventCount, EventType, CAST(ExtraData AS BLOB), FirstOccurrence, LastOccurrence, Checksum from Event"):
        n += 1; ok += checksum(cid, cnt, et, blob, first, last) == cs
        loads(blob)
    return ok, n
