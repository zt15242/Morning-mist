"""R7a-0 round 6: python3 -I tool/r7a0_state.py. Synthetic evidence only.

Rebuild one small desktop ledger from the evidence set. This is an experiment,
not an incremental production ledger. The fixture supplies a trusted receipt ID
per call. A verified actual replaces older estimates, never an unresolved fork.
"""
import itertools
import json
import multiprocessing as mp
import os
import runpy
import sqlite3
import tempfile
from collections import defaultdict
from contextlib import closing
from pathlib import Path


previous = runpy.run_path(str(Path(__file__).with_name('r7a0_ledger.py')))
connect, transaction, check, evidence, price = (
    previous[k] for k in ('connect', 'transaction', 'check', 'evidence', 'price'))
CAP, MAX = previous['CAP'], previous['MAX']
QUOTES = {'a': 'shared', 'b': 'shared', 'c': 'other', 'd': 'shared'}
FIELDS = set(evidence('a'))


def create(path):
    with closing(sqlite3.connect(path)) as db:
        db.executescript('''
            PRAGMA journal_mode=WAL;
            CREATE TABLE events(seq INTEGER PRIMARY KEY, target TEXT, body TEXT,
                status TEXT, UNIQUE(target,body));
            CREATE TABLE locks(quote TEXT PRIMARY KEY);
            CREATE TABLE balances(id TEXT PRIMARY KEY, version INTEGER,
                basis TEXT, amount TEXT);
            CREATE TABLE disputed(receipt TEXT PRIMARY KEY, amount TEXT);
        ''')
        with transaction(db):
            rebuild(db)


def stage(db, key, event):
    raw = json.dumps(event, sort_keys=True, separators=(',', ':'))
    with transaction(db):
        db.execute('INSERT OR IGNORE INTO events(target,body) VALUES(?,?)', (key, raw))


def decode(event):
    if not isinstance(event, dict) or set(event) != FIELDS:
        return None
    if any(type(event[k]) is not str or not event[k] for k in ('call', 'quote', 'receipt')):
        return None
    if type(event['version']) is not int or not 1 <= event['version'] <= MAX:
        return None
    u, actual = event['units'], event['actual']
    if (type(u) is not list or len(u) != 4 or any(type(n) is not int or not 0 <= n <= MAX for n in u)
            or u[3] not in (1, 2) or (actual is not None and (type(actual) is not int or actual < 0))):
        return None
    return price(event)


def rebuild(db, stop=None):
    # Caller holds BEGIN IMMEDIATE. A pending event blocks approval even if this rolls back.
    groups = defaultdict(lambda: defaultdict(list))
    locks = {r[0] for r in db.execute('SELECT quote FROM locks')}
    disputes = {}
    status = {}
    for seq, key, raw in db.execute('SELECT seq,target,body FROM events ORDER BY seq'):
        event = json.loads(raw)
        parsed = decode(event)
        if parsed is None:
            status[seq] = 'quarantined'
            if key in QUOTES:
                locks.add(QUOTES[key])
            continue
        amount, outside = parsed
        rid = event['receipt']
        if (key not in QUOTES or event['call'] != key or event['quote'] != QUOTES[key]
                or rid != 'receipt-' + key):
            status[seq] = 'disputed'
            for k, quote in QUOTES.items():
                if k in (key, event['call']) or rid == 'receipt-' + k:
                    locks.add(quote)
            # An unresolved amount is not a second confirmed debit. Keep it separate.
            disputes[rid] = max(disputes.get(rid, 0), amount)
            continue
        groups[key][event['version']].append((seq, amount, event['actual'] is not None, outside))
    if stop == 'classified':
        os._exit(72)
    balances = {}
    for key, quote in QUOTES.items():
        version, basis, held = 0, 'reserved', 59
        blocked = False
        for v, entries in sorted(groups[key].items()):
            if blocked or v != version + 1 or len(entries) != 1:
                blocked = True
                locks.add(quote)
                for seq, value, _, _ in entries:
                    status[seq] = 'fork' if len(entries) > 1 else 'waiting'
                    held = max(held, 59, value)
                basis = 'risk'
                continue
            seq, amount, actual, outside = entries[0]
            if outside or amount > 59 or amount > held or amount > MAX:
                locks.add(quote)
            if actual:
                basis, held = 'actual', amount
            elif basis in ('actual', 'risk') or outside or amount > 59 or amount > held:
                locks.add(quote)
                basis, held = 'risk', max(held, 59, amount)
            else:
                basis, held = 'upper', amount
            status[seq] = 'applied'
            version = v
        balances[key] = (version, basis, held)
    db.executemany('INSERT OR IGNORE INTO locks VALUES(?)', [(q,) for q in locks])
    if stop == 'freeze':
        os._exit(73)
    for key, (v, basis, held) in balances.items():
        if QUOTES[key] in locks and basis != 'actual':
            held, basis = max(59, held), 'risk'
        # One representation for small and wide amounts: no stale overflow shadow row.
        db.execute('INSERT OR REPLACE INTO balances VALUES(?,?,?,?)', (key, v, basis, str(held)))
    db.executemany('INSERT OR REPLACE INTO disputed VALUES(?,?)',
                   [(rid, str(n)) for rid, n in disputes.items()])
    if stop == 'balances':
        os._exit(74)
    db.executemany('UPDATE events SET status=? WHERE seq=?', [(s, i) for i, s in status.items()])


def recover(db, stop=None):
    with transaction(db):
        if db.execute('SELECT 1 FROM events WHERE status IS NULL').fetchone():
            rebuild(db, stop)


def post(db, target, event):
    stage(db, target, event)
    recover(db)


def snapshot(db):
    with transaction(db):
        rows = list(db.execute('SELECT id, version, basis, amount FROM balances ORDER BY id'))
        amounts = tuple(int(r['amount']) for r in rows)
        locks = {r[0] for r in db.execute('SELECT quote FROM locks')}
        unresolved = db.execute("SELECT count(*) FROM events WHERE status IS NULL OR status IN ('disputed','quarantined','waiting','fork')").fetchone()[0]
        risk = sum(int(r[0]) for r in db.execute('SELECT amount FROM disputed'))
        # Admission simulation only. Never use disputed funds as spendable headroom.
        allowed = not unresolved and sum(amounts) + 59 <= CAP
        return (amounts, risk, allowed and 'shared' not in locks, allowed and 'other' not in locks)


def seed(db):
    for key in QUOTES:
        stage(db, key, evidence(key, actual=7 if key == 'd' else None))
    recover(db)
    check(snapshot(db) == ((12, 12, 12, 7), 0, True, True), 'initial balances')


def examples(base):
    for case in ['gap', 'owner', 'wide', 'queue', 'fork', 'bad-owner']:
        path = base / (case + '.db')
        create(path)
        with closing(connect(path)) as db:
            seed(db)
            if case == 'gap':
                high = evidence('a', 3, actual=300)
                post(db, 'a', high)
                check(snapshot(db) == ((300, 59, 12, 7), 0, False, False), 'waiting high')
                post(db, 'a', evidence('a', 2, actual=8))
                post(db, 'a', high)
                check(db.execute("SELECT version,basis FROM balances WHERE id='a'").fetchone()[:] == (3, 'actual'), 'promote v3')
                expected = ((300, 59, 12, 7), 0, False, False)
            elif case in ('owner', 'bad-owner'):
                event = evidence('a', 2, receipt='distinct-id', actual=300)
                target = 'a' if case == 'owner' else 'c'
                post(db, target, event)
                post(db, target, event)
                expected = ((59, 59, 12 if target == 'a' else 59, 7), 300, False, False)
            elif case == 'wide':
                huge = evidence('a', 2, (MAX, 4, 2, 2))
                post(db, 'a', huge)
                check(snapshot(db) == ((3 * MAX + 29, 59, 12, 7), 0, False, False), 'wide retained')
                post(db, 'a', evidence('a', 3, actual=9))
                post(db, 'a', huge)
                expected = ((9, 59, 12, 7), 0, False, True)
            elif case == 'queue':
                stage(db, 'a', evidence('a', 2, (3, 1, 1, 3)))
                stage(db, 'c', evidence('c', 2, actual=83))
                recover(db)
                check(db.execute("SELECT count(*) FROM events WHERE status='quarantined'").fetchone()[0] == 1, 'quarantine')
                expected = ((59, 59, 83, 7), 0, False, False)
            else:
                for v, amount in [(2, 8), (2, 300), (3, 9)]:
                    post(db, 'a', evidence('a', v, actual=amount))
                expected = ((300, 59, 12, 7), 0, False, False)
            check(snapshot(db) == expected, case)
        with closing(connect(path)) as db:
            recover(db)
            check(snapshot(db) == expected, 'reopened ' + case)
            print(case, 'total', sum(expected[0]), 'disputed', expected[1], 'allow shared/other', *expected[2:])


def permutations(base):
    # Independent oracle: once 300 is present, no prefix may lose it. A fork
    # stays disputed even when a later revision says 9. Exercise duplicate v3.
    cases = steps = 0
    for fork in (False, True):
        items = [(2, 8), (3, 300), (3, 300), (4, 9)]
        if fork:
            items.append((3, 11))
        for order in sorted(set(itertools.permutations(items))):
            path = base / f'order-{cases}.db'
            create(path)
            with closing(connect(path)) as db:
                seed(db)
                seen = set()
                for v, n in order:
                    seen.add((v, n))
                    post(db, 'a', evidence('a', v, actual=n))
                    balances, _, shared, other = snapshot(db)
                    both = (3, 11) in seen and (3, 300) in seen
                    complete = {2, 3, 4} <= {w for w, _ in seen}
                    if (3, 300) in seen and (both or not complete):
                        check(balances[0] >= 300 and not shared and not other, (order, seen))
                    if complete and not both:
                        check(balances[0] == 9, 'valid final correction')
                    check(balances[2:] == (12, 7), 'unrelated balances')
                    steps += 1
                check(snapshot(db) == ((300 if fork else 9, 59, 12, 7), 0, False, not fork), order)
            cases += 1
    print('Permutations:', cases, 'orders,', steps, 'prefix checks')


def interrupt(path, stop):
    with closing(connect(path)) as db:
        stage(db, 'a', evidence('a', 2, actual=8))
        if stop == 'staged':
            os._exit(71)
        recover(db, stop)
        os._exit(75)


def crashes(base):
    for code, stop in enumerate(('staged', 'classified', 'freeze', 'balances', 'commit'), 71):
        path = base / f'crash-{code}.db'
        create(path)
        with closing(connect(path)) as db:
            seed(db)
            post(db, 'a', evidence('a', 3, actual=300))
        child = mp.get_context('spawn').Process(target=interrupt, args=(path, stop))
        child.start()
        child.join(10)
        if child.is_alive():
            child.kill()
            child.join()
        check(child.exitcode == code, stop)
        for attempt in range(2):
            with closing(connect(path)) as db:
                pending = db.execute('SELECT count(*) FROM events WHERE status IS NULL').fetchone()[0]
                check(pending == int(attempt == 0 and stop != 'commit'), 'transaction boundary')
                check(snapshot(db) == ((300, 59, 12, 7), 0, False, False), 'risk before replay')
                recover(db)
                check(db.execute("SELECT version FROM balances WHERE id='a'").fetchone()[0] == 3, 'recovered version')
                check(snapshot(db) == ((300, 59, 12, 7), 0, False, False), 'replay')
    print('Crashes: 5 exits, 10 reopens, no transient release')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='r7a0-state-') as tmp:
        root = Path(tmp)
        examples(root)
        permutations(root)
        crashes(root)
    check(not root.exists(), 'cleanup')
    print('Temporary stores removed')
