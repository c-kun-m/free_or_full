"""Test the release evidence checker without launching iOS or using a device."""
from contextlib import closing, redirect_stdout
from io import StringIO
import json
from pathlib import Path
import runpy
import sqlite3
import tempfile
import unittest

proof = runpy.run_path(str(Path(__file__).with_name('check-ios-advisor.py')))


def edit(path, sql, *parameters):
    with closing(sqlite3.connect(path)) as db:
        with db:
            db.execute(sql, parameters)


class AdvisorEvidenceTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.support = Path(directory.name).resolve()
        self.trips = self.support / 'PersonalFootprints/trips.sqlite'
        self.book = self.support / 'PrivateDayBook/daybook.sqlite'
        self.host = self.support / 'host.sqlite'
        for path in (self.trips, self.book):
            path.parent.mkdir()
        self.start = 1_800_000_000_000
        self.end = self.start + 900_000
        edit(self.book, 'CREATE TABLE day_entries(kind,stamp)')
        edit(self.book, "INSERT INTO day_entries VALUES ('agenda', ?)", self.start)
        edit(self.trips, 'CREATE TABLE suggestion_seen(id,stamp)')
        edit(self.trips, "INSERT INTO suggestion_seen VALUES ('offered-goal-abc', ?)", self.end + 203)
        edit(self.trips, "INSERT INTO suggestion_seen VALUES ('goal-abc', ?)", self.end + 2200)
        edit(self.trips, 'CREATE TABLE spots(id)')
        edit(self.trips, 'CREATE TABLE notes(id)')
        edit(self.host, 'CREATE TABLE goals(state,priority,body)')
        for priority, finished in [(2, self.start - 30), (1, self.end - 29_000)]:
            edit(self.host, "INSERT INTO goals VALUES ('done', ?, ?)", priority, self.data(finished))
        edit(self.host, 'CREATE TABLE records(id)')
        edit(self.host, 'CREATE TABLE goal_tombstones(id)')

    @staticmethod
    def data(finished):
        return json.dumps({'attempts': 1, 'steps': [{'finished_ms': finished}]})

    def verify(self):
        with redirect_stdout(StringIO()):
            proof['verify_window'](self.support, self.host)

    def test_independent_timestamps_and_nonmatching_old_goal(self):
        self.verify()
        proof['verify_client'](self.trips, False)
        proof['verify_host'](self.host, False)
        for offset in (0, 14_999, -1, 15_000, 900_000):
            edit(self.trips, "UPDATE suggestion_seen SET stamp=? WHERE id LIKE 'offered-%'", self.end+offset)
            if 0 <= offset < 15_000:
                self.verify()
            else:
                with self.assertRaises(RuntimeError):
                    self.verify()

    def test_wrong_completion_or_ambiguous_time_is_not_proof(self):
        for value in (self.start-1, self.start, self.end, self.end+40, None, str(self.end-20)):
            edit(self.host, 'UPDATE goals SET body=? WHERE priority=1', self.data(value))
            with self.assertRaises(RuntimeError):
                self.verify()
        edit(self.host, 'UPDATE goals SET body=? WHERE priority=1', self.data(self.end-2000))
        edit(self.book, 'INSERT INTO day_entries SELECT * FROM day_entries')
        with self.assertRaises(RuntimeError):
            self.verify()

    def test_capture_cannot_substitute_a_duplicate_wrong_read_or_private_write(self):
        edit(self.trips, "INSERT INTO suggestion_seen SELECT * FROM suggestion_seen WHERE id LIKE 'offered-%'")
        with self.assertRaises(RuntimeError):
            self.verify()
        with self.assertRaises(RuntimeError):
            proof['verify_client'](self.trips, False)
        edit(self.trips, 'DELETE FROM suggestion_seen WHERE rowid=(SELECT MAX(rowid) FROM suggestion_seen)')
        edit(self.trips, "UPDATE suggestion_seen SET id='goal-other' WHERE id='goal-abc'")
        with self.assertRaises(RuntimeError):
            proof['verify_client'](self.trips, False)
        edit(self.trips, "DELETE FROM suggestion_seen WHERE id='goal-other'")
        proof['verify_client'](self.trips, True)
        edit(self.trips, "INSERT INTO notes VALUES ('unexpected')")
        with self.assertRaises(RuntimeError):
            proof['verify_client'](self.trips, True)

    def test_rerun_and_extra_chat_invalidate_the_run(self):
        edit(self.host, "UPDATE goals SET body=? WHERE priority=1", json.dumps({'attempts': 2}))
        with self.assertRaises(RuntimeError):
            proof['verify_host'](self.host, False)
        edit(self.host, "DELETE FROM goals WHERE priority=1")
        edit(self.host, "INSERT INTO goal_tombstones VALUES ('result')")
        proof['verify_host'](self.host, True)
        edit(self.host, "INSERT INTO records VALUES ('unexpected')")
        with self.assertRaises(RuntimeError):
            proof['verify_host'](self.host, True)
