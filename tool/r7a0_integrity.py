"""R7a-0 round 7: python3 -I tool/r7a0_integrity.py. Synthetic SQLite only.

A complete local journal is assumed authoritative. Its checkpoint catches partial
loss, not a coordinated rollback of journal and checkpoint. Review decisions below
are pinned test vectors, not a real identity service or an approval bypass.
"""
import hashlib
import itertools
import json
import multiprocessing as mp
import os
import runpy
import sqlite3
import tempfile
from contextlib import closing
from pathlib import Path


r6 = runpy.run_path(str(Path(__file__).with_name('r7a0_state.py')))
connect, transaction, check, evidence = (r6[k] for k in ('connect', 'transaction', 'check', 'evidence'))


def encode(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'))


def digest(value):
    return hashlib.sha256(encode(value).encode()).hexdigest()


BAD = evidence('a', 2, (3, 1, 1, 3))
DISPUTE = evidence('a', 2, actual=300, receipt='distinct-id')
REPLACEMENT = evidence('a', 2, actual=8)
# Model independently checked evidence: a malformed duplicate was superseded,
# or the disputed document was verified unrelated to this desktop's calls.
DECISIONS = {digest(['a', BAD]): 'corrected-duplicate',
             digest(['a', DISPUTE]): 'verified-unrelated'}


class Blocked(Exception):
    pass


def require(ok, why):
    if not ok:
        raise Blocked(why)


def create(path):
    r6['create'](path)
    with closing(connect(path)) as db, transaction(db):
        db.execute('CREATE TABLE journal(seq INTEGER PRIMARY KEY, payload TEXT UNIQUE NOT NULL)')
        db.execute('CREATE TABLE checkpoint(id INTEGER PRIMARY KEY CHECK(id=1), head TEXT NOT NULL, ledger TEXT NOT NULL)')
        db.execute('INSERT INTO checkpoint VALUES(1,?,?)', (digest([]), os.urandom(24).hex()))
        for key in r6['QUOTES']:
            append(db, ['receipt', key, evidence(key, actual=7 if key == 'd' else None)])
        install(db, derive(db, history(db)))


def history(db):
    records = [tuple(r) for r in db.execute('SELECT seq,payload FROM journal ORDER BY seq')]
    head = db.execute('SELECT head FROM checkpoint WHERE id=1').fetchone()
    require(head and head[0] == digest(records), 'journal mismatch')
    return [json.loads(raw) for _, raw in records]


def append(db, item):
    db.execute('INSERT INTO journal(payload) VALUES(?)', (encode(item),))
    rows = [tuple(r) for r in db.execute('SELECT seq,payload FROM journal ORDER BY seq')]
    db.execute('UPDATE checkpoint SET head=? WHERE id=1', (digest(rows),))


TABLES = ('events', 'balances', 'disputed', 'locks')


def projection(db):
    return {table: [tuple(row) for row in db.execute(f'SELECT * FROM {table} ORDER BY 1')]
            for table in TABLES}


def review_head(db, items):
    # Synthetic per-instance binding only. The Dart host also checks external registration.
    ledger = db.execute('SELECT ledger FROM checkpoint WHERE id=1').fetchone()[0]
    return digest(['offline', ledger, items])


def derive(db, items):
    # Start with empty locks. A missing version pauses admission while the gap
    # exists; an actual cap breach remains visible on every historical replay.
    active, removed = {}, set()
    for i, (kind, key, value) in enumerate(items):
        if kind == 'receipt':
            active[digest([key, value])] = (key, value)
        else:
            require(kind == 'review' and key in active and key not in removed, 'invalid review target')
            require(key in DECISIONS and value == [review_head(db, items[:i]), DECISIONS[key], 'independent-QA'],
                    'stale or unsupported review')
            require(digest(['a', REPLACEMENT]) in active, 'missing replacement')
            removed.add(key)
    with closing(sqlite3.connect(':memory:', isolation_level=None)) as scratch:
        scratch.row_factory = sqlite3.Row
        scratch.executescript('''
            CREATE TABLE events(seq INTEGER PRIMARY KEY,target TEXT,body TEXT,status TEXT);
            CREATE TABLE balances(id TEXT PRIMARY KEY,version INTEGER,basis TEXT,amount TEXT);
            CREATE TABLE disputed(receipt TEXT PRIMARY KEY,amount TEXT);
            CREATE TABLE locks(quote TEXT PRIMARY KEY);
        ''')
        for token, (key, event) in active.items():
            if token not in removed:
                r6['stage'](scratch, key, event)
        r6['rebuild'](scratch)
        return projection(scratch)


def install(db, expected, stop=None):
    for table in TABLES:
        db.execute(f'DELETE FROM {table}')
        if stop == 'partial' and table == 'balances':
            os._exit(73)
        rows = expected[table]
        if rows:
            marks = ','.join('?' for _ in rows[0])
            db.executemany(f'INSERT INTO {table} VALUES({marks})', rows)


def verified(db):
    items = history(db)
    expected = derive(db, items)
    require(projection(db) == expected, 'projection mismatch')
    return items, expected


def change(db, additions, stop=None):
    with transaction(db):
        items, _ = verified(db)
        seen = {encode(item) for item in items}
        for entry in additions:
            # Python considers 8 == 8.0 and 1 == True; the receipt schema does not.
            payload = encode(entry)
            if payload in seen:
                continue
            append(db, entry)
            seen.add(payload)
        if stop == 'journal':
            os._exit(72)
        expected = derive(db, history(db))
        install(db, expected, stop)
        if stop == 'installed':
            os._exit(74)
    if stop == 'commit':
        os._exit(75)


def repair(db):
    # Only a verified journal can restore derived rows. Never reset the journal.
    with transaction(db):
        install(db, derive(db, history(db)))
        verified(db)


def inspect(db):
    with transaction(db):
        items, state = verified(db)
        amounts = tuple(int(row[3]) for row in state['balances'])
        unresolved = any(row[3] != 'applied' for row in state['events'])
        locked = {row[0] for row in state['locks']}
        allowed = not unresolved and sum(amounts) + 59 <= r6['CAP']
        return (amounts, allowed and 'shared' not in locked, allowed and 'other' not in locked,
                review_head(db, items))


def denied(fn, *args):
    try:
        fn(*args)
    except Blocked:
        return
    raise AssertionError('expected refusal: ' + fn.__name__)


def receipt(event, key='a'):
    return ['receipt', key, event]


def decision(event, head, reviewer='independent-QA'):
    key = digest(['a', event])
    return ['review', key, [head, DECISIONS[key], reviewer]]


def damaged(base):
    for i, sql in enumerate(("DELETE FROM balances WHERE id='c'",
                             "DELETE FROM locks WHERE quote='other'",
                             "UPDATE balances SET amount='0' WHERE id='c'",
                             "DELETE FROM events WHERE target='c'",
                             'DELETE FROM disputed',
                             'DELETE FROM journal WHERE seq=(SELECT max(seq) FROM journal)',
                             'DELETE FROM checkpoint')):
        path = base / f'loss{i}.db'
        create(path)
        with closing(connect(path)) as db:
            change(db, [receipt(evidence('c', 2, actual=83 if i == 1 else 260), 'c')])
            if i == 4:
                change(db, [receipt(DISPUTE)])
            before = inspect(db)
            if i == 0:
                check(sum(before[0]) == 291 and not before[1], '291 + 59 exceeds cap')
            if i == 1:
                check(before[1:3] == (True, False), 'lock scope')
            db.execute(sql)
            check(db.execute('PRAGMA integrity_check').fetchone()[0] == 'ok', 'logical loss only')
            denied(inspect, db)
        with closing(connect(path)) as db:
            denied(inspect, db)
            denied(change, db, [receipt(REPLACEMENT)])
            if i < 5:
                repair(db)
                check(inspect(db) == before, 'rebuild mismatch')
            else:
                denied(repair, db)
                denied(inspect, db)
    print('Integrity: 7 logical losses blocked before/after restart; 5 restored exactly, 2 refused repair')


def ordering(base):
    count = prefixes = 0
    for high in (False, True):
        values = {2: 8, 3: 300 if high else 7, 4: 6}
        for order in sorted(set(itertools.permutations((2, 3, 3, 4)))):
            for batched in (False, True):
                path = base / f'order{count}.db'
                create(path)
                seen = set()
                with closing(connect(path)) as db:
                    for part in ([order] if batched else [(v,) for v in order]):
                        change(db, [receipt(evidence('a', v, actual=values[v])) for v in part])
                        seen.update(part)
                        amounts, shared, other, _ = inspect(db)
                        if len(seen) != max(seen) - 1:
                            check(not shared and not other, 'unresolved gap')
                            if high and 3 in seen:
                                check(amounts[0] >= 300, 'early release')
                        prefixes += 1
                with closing(connect(path)) as db:
                    expected = ((6, 59 if high else 12, 12, 7), not high, True)
                    check(inspect(db)[:3] == expected, (order, high, batched))
                count += 1
    for order in [(2, 3), (3, 2)]:
        path = base / f'exact{order[0]}.db'
        create(path)
        with closing(connect(path)) as db:
            for v in order:
                change(db, [receipt(evidence('a', v, actual=10-v))])
            check(inspect(db)[:3] == ((7, 12, 12, 7), True, True), 'original 38 vs 85')
    variants = 0
    for amount, malformed in ((8, 8.0), (1, True)):
        valid = receipt(evidence('a', 2, actual=amount))
        invalid = receipt(evidence('a', 2, actual=malformed))
        for pair in ((valid, invalid), (invalid, valid)):
            for batched in (False, True):
                path = base / f'types{variants}.db'
                create(path)
                with closing(connect(path)) as db:
                    if batched:
                        change(db, pair)
                    else:
                        for item in pair:
                            change(db, [item])
                    change(db, pair)
                with closing(connect(path)) as db:
                    check(inspect(db)[:3] == ((amount, 59, 12, 7), False, False), 'type collision')
                    statuses = [row[3] for row in projection(db)['events']]
                    check(len(history(db)) == 6 and statuses.count('quarantined') == 1,
                          'typed evidence lost or duplicated')
                variants += 1
    print('Typed duplicates:', variants, 'orders and batches, malformed evidence quarantined')
    print('Ordering: original 38 vs 85 -> 38 both; scenarios', count, 'prefixes', prefixes,
          'historical breach stays locked')


def reviews(base):
    path = base / 'review.db'
    create(path)
    with closing(connect(path)) as db:
        change(db, [receipt(BAD), receipt(DISPUTE)])
        stale = decision(BAD, inspect(db)[3])
        denied(change, db, [stale])
        change(db, [receipt(REPLACEMENT)])
        before = inspect(db)
        check(before[1:3] == (False, False), 'replacement alone')
        denied(change, db, [stale])
        denied(change, db, [decision(BAD, before[3], 'owner')])
        denied(change, db, [decision(DISPUTE, before[3])[:2] + [[before[3], 'corrected-duplicate', 'independent-QA']]])
        check(inspect(db) == before, 'failed review changed state')
        first = decision(BAD, before[3])
        change(db, [first])
        check(inspect(db)[1:3] == (False, False), 'unresolved dispute')
        second = decision(DISPUTE, inspect(db)[3])
        change(db, [second])
        after = inspect(db)
        check(after[:3] == ((8, 12, 12, 7), True, True), 'verified disposition')
        change(db, [first, second, receipt(DISPUTE)])
        check(inspect(db) == after, 'duplicate review')
    with closing(connect(path)) as db:
        check(inspect(db) == after and len(history(db)) == 9, 'review audit')
        change(db, [receipt(evidence('a', 2, actual=300))])
        change(db, [first, second])
        check(inspect(db)[:3] == ((300, 59, 12, 7), False, False), 'fork after approval')
    print('Review: missing correction, stale, self and wrong decision denied; 2 scoped reviews persisted; new fork blocks')


def cross_ledger(base):
    paths = [base / f'ledger-{name}.db' for name in ('A', 'B')]
    for path in paths:
        create(path)
        with closing(connect(path)) as db:
            change(db, [receipt(DISPUTE), receipt(REPLACEMENT)])
    with closing(connect(paths[0])) as a, closing(connect(paths[1])) as b:
        check(history(a) == history(b), 'different test content')
        foreign = decision(DISPUTE, inspect(a)[3])
        before = inspect(b)
        check(before[:3] == ((8, 59, 12, 7), False, False), 'initial risk')
        denied(change, b, [foreign])
        check(inspect(b) == before and history(a) == history(b), 'foreign review consumed')
        check([int(r[1]) for r in projection(b)['disputed']] == [300], 'lost dispute')
        local = decision(DISPUTE, before[3])
        change(b, [local])
    with closing(connect(paths[1])) as b:
        denied(change, b, [foreign])
        change(b, [local])
        check(inspect(b)[:3] == ((8, 12, 12, 7), True, True) and len(history(b)) == 7,
              'local decision must apply exactly once')
    print('C1: identical journals, foreign review denied at 86 + disputed 300; local review -> 39 once')


def crash(path, stop):
    with closing(connect(path)) as db:
        change(db, [decision(DISPUTE, inspect(db)[3])], stop)


def crashes(base):
    for code, stop in enumerate(('journal', 'partial', 'installed', 'commit'), 72):
        path = base / f'exit-{code}.db'
        create(path)
        with closing(connect(path)) as db:
            change(db, [receipt(DISPUTE), receipt(REPLACEMENT)])
            prior = inspect(db)
            approval = decision(DISPUTE, prior[3])
        child = mp.get_context('spawn').Process(target=crash, args=(path, stop))
        child.start()
        child.join(10)
        if child.is_alive():
            child.kill()
            child.join()
        check(child.exitcode == code, stop)
        for i in range(2):
            with closing(connect(path)) as db:
                if i == 0 and stop != 'commit':
                    check(inspect(db) == prior, 'partial approval')
                else:
                    check(inspect(db)[:3] == ((8, 12, 12, 7), True, True), 'lost decision')
                change(db, [approval])
                check(len(history(db)) == 7, 'duplicate decision')
    print('Review crashes: 4 exits, 8 reopens, no partial release or duplicate decision')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='r7a0-integrity-') as temp:
        root = Path(temp)
        cross_ledger(root)
        damaged(root)
        ordering(root)
        reviews(root)
        crashes(root)
    check(not root.exists(), 'cleanup')
    print('Temporary databases removed')
