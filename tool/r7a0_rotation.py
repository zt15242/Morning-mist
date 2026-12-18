"""R7a-0 round 3: python3 -I tool/r7a0_rotation.py (synthetic, no keychain)."""

import multiprocessing as mp
import os
import sqlite3
import tempfile
from contextlib import closing
from pathlib import Path


def check(ok, case):
    if not ok:
        raise AssertionError(case)


def open_host(root):
    db = sqlite3.connect(root / 'host.db', isolation_level=None)
    db.execute('PRAGMA journal_mode=WAL')
    db.execute('PRAGMA synchronous=FULL')
    db.execute('''CREATE TABLE IF NOT EXISTS state(
        epoch INTEGER, active INTEGER, frozen INTEGER, ticket INTEGER)''')
    if not db.execute('SELECT 1 FROM state').fetchone():
        db.execute('INSERT INTO state VALUES (0, NULL, 1, NULL)')
    # Startup under the assumed single writer: invalidate, never thaw.
    db.execute('UPDATE state SET epoch=epoch+1, ticket=NULL')
    return db


def begin(db):
    return db.execute('''UPDATE state SET epoch=epoch+1, frozen=1, ticket=NULL
                         RETURNING epoch''').fetchone()[0]


def publish(db, generation):
    return db.execute('''UPDATE state SET active=?, frozen=0
                         WHERE frozen=1 AND epoch=?''',
                      (generation, generation)).rowcount == 1


def issue(db):
    return db.execute('''UPDATE state SET epoch=epoch+1, ticket=epoch+1
                         WHERE frozen=0 RETURNING ticket, active''').fetchone()


def consume(db, ticket):
    return db.execute('''UPDATE state SET ticket=NULL
                         WHERE frozen=0 AND ticket=? AND active=?''', ticket).rowcount == 1


def write(root, slot, marker):
    # Independent store, holding only synthetic labels. No cross-store transaction.
    with closing(sqlite3.connect(root / 'markers.db', isolation_level=None)) as db:
        db.execute('CREATE TABLE IF NOT EXISTS slots(id INTEGER PRIMARY KEY, marker TEXT)')
        db.execute('INSERT OR REPLACE INTO slots VALUES (?,?)', (slot, marker))


def read(root, slot):
    with closing(sqlite3.connect(root / 'markers.db')) as db:
        return db.execute('SELECT marker FROM slots WHERE id=?', (slot,)).fetchone()[0]


def crash(root, point, pipe):
    db = open_host(root)
    initial = begin(db)
    write(root, initial, 'A')
    check(publish(db, initial), 'initial publication')
    ticket = issue(db)
    pipe.send(ticket)
    if point == 'issued':
        os._exit(71)
    version = begin(db)
    check(issue(db) is None and not consume(db, ticket), 'freeze before write')
    if point == 'frozen':
        os._exit(72)
    write(root, version, 'B')
    if point == 'written':
        os._exit(73)
    check(publish(db, version), 'publication')
    pipe.send(issue(db))
    os._exit(74)


def restart(root, point, expected):
    root.mkdir()
    ctx = mp.get_context('spawn')
    rx, tx = ctx.Pipe(duplex=False)
    proc = ctx.Process(target=crash, args=(root, point, tx))
    proc.start()
    tx.close()
    proc.join(10)
    if proc.is_alive():
        proc.kill()
        proc.join()
    check(proc.exitcode == expected, point)
    tickets = [rx.recv()]
    if point == 'published':
        tickets.append(rx.recv())
    rx.close()
    with closing(open_host(root)) as db:
        check(db.execute('PRAGMA integrity_check').fetchone() == ('ok',), point)
        check(all(not consume(db, t) for t in tickets), 'pre-restart replay')
        frozen = point in ('frozen', 'written')
        fresh = issue(db)
        check((fresh is None) == frozen, 'restart must preserve freeze')
        if frozen:
            check(not publish(db, tickets[0][0] + 1), 'stale completion after restart')
            if point == 'written':
                check(read(root, tickets[0][0] + 1) == 'B', 'unpublished write exists')
        else:
            check(read(root, fresh[1]) == ('A' if point == 'issued' else 'B'), point)
            check(consume(db, fresh) and not consume(db, fresh), 'single use')
    return len(tickets)


def reordered(root, shared):
    root.mkdir()
    with closing(open_host(root)) as db:
        slow = begin(db)
        fast = begin(db)
        # Deterministically release the older write only after the newer one commits.
        write(root, 0 if shared else fast, 'new')
        check(publish(db, fast), 'newer completion')
        ticket = issue(db)
        write(root, 0 if shared else slow, 'old')
        check(not publish(db, slow), 'older callback rejected')
        observed = read(root, 0 if shared else ticket[1])
        check(observed == ('old' if shared else 'new'), 'write ordering')
        if shared:
            return
        failed = begin(db)
        with closing(sqlite3.connect(root / 'markers.db', isolation_level=None)) as store:
            try:
                store.execute('PRAGMA query_only=ON')
                store.execute('INSERT INTO slots VALUES (?,?)', (failed, 'failed'))
            except sqlite3.OperationalError as error:
                check(error.sqlite_errorcode == sqlite3.SQLITE_READONLY, 'write failure')
            else:
                raise AssertionError('failure injection')
            check(issue(db) is None and not consume(db, ticket), 'failed rotation')
            store.execute('PRAGMA query_only=OFF')
            begin(db)
            store.execute('DELETE FROM slots WHERE id=?', (fast,))
            check(issue(db) is None, 'deleted')
        replacement = begin(db)
        write(root, replacement, 'new')
        check(publish(db, replacement), 'same label recreated')
        fresh = issue(db)
        check(fresh[1] != fast and not consume(db, ticket), 'recreated identity')
        write(root, replacement, 'external')
        write(root, replacement, 'new')
        check(read(root, fresh[1]) == 'new' and consume(db, fresh), 'external ABA counterexample')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='r7a0-rotation-') as tmp:
        base = Path(tmp)
        points = ('issued', 'frozen', 'written', 'published')
        count = sum(restart(base / p, p, code) for code, p in enumerate(points, 71))
        print(f'WAL: {len(points)} abrupt exits, {count} prior tickets denied; 2 pending rotations frozen')
        reordered(base / 'shared', True)
        reordered(base / 'distinct', False)
        print('Late write: shared slot overwritten despite stale callback rejection; versioned slot preserved')
        print('Failed write and managed recreation fenced; unobserved external ABA still accepted')
    check(not base.exists(), 'cleanup')
    print('Temporary stores removed')
