"""R7a-0 round 5: python3 -I tool/r7a0_ledger.py. Local synthetic amounts only."""

import hashlib
import json
import multiprocessing as mp
import os
import sqlite3
import tempfile
from contextlib import closing, contextmanager
from pathlib import Path


MAX = (1 << 63) - 1
CAP = 300


def check(condition, label):
    if not condition:
        raise AssertionError(label)


def connect(path):
    db = sqlite3.connect(path.as_uri() + '?mode=rw', uri=True, isolation_level=None)
    db.row_factory = sqlite3.Row
    db.execute('PRAGMA synchronous=FULL')
    return db


def create(path):
    with closing(sqlite3.connect(path)) as db, db:
        db.executescript('''
            PRAGMA journal_mode=WAL;
            CREATE TABLE calls(id TEXT PRIMARY KEY, project TEXT, quote TEXT,
                initial INTEGER, held INTEGER, basis TEXT, version INTEGER DEFAULT 0);
            CREATE TABLE claims(receipt TEXT PRIMARY KEY, owner TEXT UNIQUE);
            CREATE TABLE inbox(seq INTEGER PRIMARY KEY, target TEXT, payload TEXT,
                digest TEXT, outcome TEXT, UNIQUE(target,digest));
            CREATE TABLE revisions(owner TEXT, version INTEGER, digest TEXT,
                PRIMARY KEY(owner,version));
            CREATE TABLE frozen(quote TEXT PRIMARY KEY, first_event INTEGER);
            CREATE TABLE excess(owner TEXT PRIMARY KEY, exact_amount TEXT);
        ''')
        db.executemany('INSERT INTO calls VALUES(?,?,?,?,?,?,0)', [
            ('a', 'A', 'shared', 59, 59, 'reserved'),
            ('b', 'B', 'shared', 59, 59, 'reserved'),
            ('c', 'C', 'other', 59, 59, 'reserved'),
            ('d', 'D', 'shared', 59, 59, 'reserved'),
        ])


@contextmanager
def transaction(db):
    db.execute('BEGIN IMMEDIATE')
    try:
        yield
        db.execute('COMMIT')
    except BaseException:
        db.execute('ROLLBACK')
        raise


def call(db, key):
    return db.execute('SELECT * FROM calls WHERE id=?', (key,)).fetchone()


def total(db):
    # SQLite SUM can itself overflow. Each marker replaces one held amount.
    return sum(int(r[0]) for r in db.execute('''SELECT coalesce(e.exact_amount,c.held)
        FROM calls c LEFT JOIN excess e ON c.id=e.owner'''))


def admit(db, quote, amount=59):
    # Read-only simulation of the desktop admission decision, not a reservation.
    with transaction(db):
        if db.execute('SELECT 1 FROM inbox WHERE outcome IS NULL').fetchone():
            return False
        if db.execute('SELECT 1 FROM frozen WHERE quote=?', (quote,)).fetchone():
            return False
        return 0 < amount <= CAP - total(db)


def evidence(target, version=1, units=(3, 1, 1, 1), receipt=None, actual=None):
    return dict(call=target, receipt=receipt or 'receipt-' + target, version=version,
                quote='other' if target == 'c' else 'shared', units=units, actual=actual)


def price(event):
    # Round 4 fixture: quarter-unit rates and independent ceiling, no real quote.
    counts = event['units']
    check(len(counts) == 4 and all(type(n) is int and n >= 0 for n in counts), 'units')
    i, o, cache, tier = counts
    check(tier in (1, 2), 'fixture tier')
    amount = max(5, 2 + sum((n * rate * tier + 3) // 4
                            for n, rate in zip((i, o, cache), (6, 13, 1))))
    if event['actual'] is not None:
        check(type(event['actual']) is int and event['actual'] >= 0, 'actual')
        amount = event['actual']
    return amount, i > 10 or o > 4 or cache > 2


def stage(db, target, event):
    raw = json.dumps(event, sort_keys=True, separators=(',', ':'))
    digest = hashlib.sha256(raw.encode()).hexdigest()
    with transaction(db):
        db.execute('''INSERT INTO inbox(target,payload,digest) VALUES(?,?,?)
                   ON CONFLICT(target,digest) DO NOTHING''', (target, raw, digest))
        return db.execute('SELECT seq FROM inbox WHERE target=? AND digest=?',
                          (target, digest)).fetchone()[0]


def freeze(db, quote, seq):
    db.execute('INSERT OR IGNORE INTO frozen VALUES(?,?)', (quote, seq))
    db.execute("""UPDATE calls SET held=max(initial,held),basis='risk'
               WHERE quote=? AND basis!='actual'""", (quote,))


def apply_next(db, stop=None):
    # Claim, compare evidence, reprice siblings and acknowledge in one transaction.
    with transaction(db):
        item = db.execute('SELECT * FROM inbox WHERE outcome IS NULL ORDER BY seq LIMIT 1').fetchone()
        if item is None:
            return False
        seq, key, raw, digest, _ = item
        event = json.loads(raw)
        r = call(db, key)
        v = event['version']
        check(type(v) is int and v > 0, 'version')
        receipt = event['receipt']
        owner = db.execute('SELECT owner FROM claims WHERE receipt=?', (receipt,)).fetchone()
        prior = db.execute('SELECT receipt FROM claims WHERE owner=?', (key,)).fetchone()
        revision = db.execute('SELECT digest FROM revisions WHERE owner=? AND version=?',
                              (key, v)).fetchone()
        amount, outside = price(event)
        mismatch = (event['call'] != key or event['quote'] != r['quote'] or
                    (owner and owner[0] != key) or (prior and prior[0] != receipt))
        if mismatch:
            outcome = 'ownership-conflict'
            for affected in {key, event['call'], owner[0] if owner else key}:
                row = call(db, affected)
                if row:
                    freeze(db, row['quote'], seq)
        else:
            if not owner:
                db.execute('INSERT INTO claims VALUES(?,?)', (receipt, key))
            if stop == 'claim':
                os._exit(72)
            conflict = revision is not None and revision[0] != digest
            gap = v != r['version'] + 1
            is_actual = event['actual'] is not None
            if conflict or gap:
                outcome = 'conflict' if conflict else 'gap'
            elif amount > MAX:
                outcome = 'overflow'
            elif outside or amount > r['initial'] or (r['basis'] in ('upper', 'actual') and amount > r['held']):
                outcome = 'breach'
            elif r['basis'] == 'actual' and not is_actual:
                outcome = 'regression'
            else:
                outcome = 'accepted'
            if not gap and not conflict:
                db.execute('INSERT INTO revisions VALUES(?,?,?)', (key, v, digest))
                db.execute('UPDATE calls SET version=? WHERE id=?', (v, key))
            if outcome != 'accepted':
                freeze(db, r['quote'], seq)
            if stop == 'freeze':
                os._exit(73)
            frozen = db.execute('SELECT 1 FROM frozen WHERE quote=?', (r['quote'],)).fetchone()
            if amount > MAX:
                old = db.execute('SELECT exact_amount FROM excess WHERE owner=?', (key,)).fetchone()
                wide = max(amount, int(old[0]) if old else 0)
                db.execute('INSERT OR REPLACE INTO excess VALUES(?,?)', (key, str(wide)))
                db.execute("UPDATE calls SET basis='risk',held=max(initial,held) WHERE id=?", (key,))
            elif is_actual and not gap and not conflict:
                db.execute("UPDATE calls SET held=?,basis='actual' WHERE id=?", (amount, key))
            elif frozen:
                db.execute("""UPDATE calls SET held=max(held,initial,?),basis='risk'
                            WHERE id=? AND (basis!='actual' OR held<?)""", (amount, key, amount))
            else:
                db.execute("UPDATE calls SET held=?,basis='upper' WHERE id=?", (amount, key))
        db.execute('UPDATE inbox SET outcome=? WHERE seq=?', (outcome, seq))
    if stop == 'commit':
        os._exit(74)
    return True


def replay(db):
    while apply_next(db):
        pass


def submit(db, key, event):
    seq = stage(db, key, event)
    replay(db)
    return db.execute('SELECT outcome FROM inbox WHERE seq=?', (seq,)).fetchone()[0]


def held(db):
    return tuple(call(db, k)['held'] for k in 'abcd')


def seed(db):
    for key in 'abc':
        check(submit(db, key, evidence(key)) == 'accepted', 'seed')
    submit(db, 'd', evidence('d', actual=7))
    check(held(db) == (12, 12, 12, 7) and total(db) == 43, 'seed totals')


def worker(path, key, event, stop=None, start=None):
    with closing(connect(path)) as db:
        if start is not None:
            start.wait(timeout=10)
        stage(db, key, event)
        if stop == 'stage':
            os._exit(71)
        if stop:
            apply_next(db, stop)
        else:
            replay(db)


def run_children(args, expected):
    children = [mp.get_context('spawn').Process(target=worker, args=a) for a in args]
    try:
        for child in children:
            child.start()
        for child in children:
            child.join(15)
            check(child.exitcode == expected, f'child exit {child.exitcode} vs {expected}')
    finally:
        for child in children:
            if child.is_alive():
                child.kill()
                child.join()


def claims_test(root):
    path = root / 'claim.db'
    create(path)
    with closing(connect(path)) as db:
        event = evidence('a')
        submit(db, 'a', event)
        check(submit(db, 'b', event) == 'ownership-conflict', 'misdirected evidence')
        check(held(db) == (59, 59, 59, 59), 'duplicate release')
    path = root / 'race.db'
    create(path)
    start = mp.get_context('spawn').Barrier(2)
    run_children([(path, k, evidence(k, receipt='one-provider-id'), None, start) for k in 'ab'], 0)
    with closing(connect(path)) as db:
        outcomes = sorted(r[0] for r in db.execute('SELECT outcome FROM inbox'))
        check(outcomes == ['accepted', 'ownership-conflict'], 'race results')
        check(db.execute('SELECT count(*) FROM claims').fetchone()[0] == 1, 'one owner')
        check(total(db) == 236 and not admit(db, 'shared'), 'shared block')
    print('Claim: cross-project replay denied; two processes, one owner, no net release')


def revision_test(root):
    path = root / 'versions.db'
    create(path)
    with closing(connect(path)) as db:
        seed(db)
        submit(db, 'a', evidence('a', 2))
        submit(db, 'a', dict(reversed(list(evidence('a').items()))))
        check(total(db) == 43 and admit(db, 'shared'), 'stale identical replay')
        clash = evidence('a', 2, (11, 4, 2, 2))
        check(submit(db, 'a', clash) == 'conflict', 'same version')
        submit(db, 'a', clash)
        check(db.execute('SELECT count(*) FROM inbox').fetchone()[0] == 6, 'dedup')
        check(held(db) == (62, 59, 12, 7) and total(db) == 140, 'conflict exposure')
        check(not admit(db, 'shared') and admit(db, 'other'), 'scope')
        check(submit(db, 'b', evidence('b', 3)) == 'gap', 'version gap')
        submit(db, 'b', evidence('b', 2))
        check(total(db) == 140, 'no release after freeze')
    with closing(connect(path)) as db:
        check(total(db) == 140 and not admit(db, 'shared'), 'persistent freeze')
    print('Conflict: 43 -> 140 = 62 + 59 + 12 + 7; exact replay, version gap, reopen verified')
    path = root / 'actual.db'
    create(path)
    with closing(connect(path)) as db:
        seed(db)
        check(submit(db, 'a', evidence('a', 2, actual=13)) == 'breach', 'actual above U1')
        check(held(db) == (13, 59, 12, 7) and not admit(db, 'shared'), 'actual vs U1')
    print('Actual above U1 but below U0: 13 booked, sibling restored, other quote and final charge unchanged')


def overflow_test(root):
    path = root / 'wide.db'
    create(path)
    event = evidence('a', 2, (MAX, 4, 2, 2))
    with closing(connect(path)) as db:
        seed(db)
        check(submit(db, 'a', event) == 'overflow', 'wide amount')
    with closing(connect(path)) as db:
        submit(db, 'a', event)
        check(total(db) == 3 * MAX + 29 + 59 + 12 + 7, 'exact wide total')
        check(not admit(db, 'other') and not admit(db, 'shared'), 'desktop over cap')
        check(db.execute('SELECT count(*) FROM frozen').fetchone()[0] == 1, 'persistent freeze')
        print('Overflow: exact total', total(db), 'preserved across reopen, desktop admission denied')
    path = root / 'aggregate.db'
    create(path)
    with closing(connect(path)) as db:
        submit(db, 'a', evidence('a', actual=MAX))
        check(total(db) == MAX + 177 and not admit(db, 'other'), 'aggregate overflow')


def crash_test(root):
    path = root / 'first-claim.db'
    create(path)
    run_children([(path, 'a', evidence('a'), 'claim')], 72)
    with closing(connect(path)) as db:
        check(db.execute('SELECT count(*) FROM claims').fetchone()[0] == 0, 'claim rollback')
        check(total(db) == 236 and not admit(db, 'other'), 'pending receipt blocks release')
        replay(db)
        replay(db)
        check(total(db) == 189 and db.execute('SELECT count(*) FROM claims').fetchone()[0] == 1,
              'first claim applied once')
        check(submit(db, 'c', evidence('c', receipt='receipt-a')) == 'ownership-conflict',
              'cross-quote duplicate')
        check(total(db) == 236 and not admit(db, 'other') and not admit(db, 'shared'),
              'both affected quotes frozen')
    print('First claim interrupted: rollback, double replay 236 -> 189, cross-quote conflict -> 236')
    event = evidence('a', 2, (11, 4, 2, 2))
    for code, point in enumerate(('stage', 'claim', 'freeze', 'commit'), 71):
        path = root / f'correction-{point}.db'
        create(path)
        with closing(connect(path)) as db:
            seed(db)
        run_children([(path, 'a', event, point)], code)
        for _ in range(2):
            with closing(connect(path)) as db:
                check(db.execute('PRAGMA integrity_check').fetchone()[0] == 'ok', 'WAL')
                check(not admit(db, 'shared'), 'pending or frozen blocks approval')
                check(total(db) in (43, 140), 'atomicity')
                replay(db)
                submit(db, 'a', event)
                check(total(db) == 140 and not admit(db, 'shared'), 'crash replay')
    print('Crashes: 4 process exits, two reopens each; pending blocks, replay once, total 140')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='r7a0-ledger-') as tmp:
        base = Path(tmp)
        claims_test(base)
        revision_test(base)
        overflow_test(base)
        crash_test(base)
    check(not base.exists(), 'cleanup')
    print('Temporary ledgers removed')
