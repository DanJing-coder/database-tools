"""Offline checks: python3 -B -m unittest discover -s starrocks/tests -v."""
import csv
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import MagicMock, patch

spec = importlib.util.spec_from_file_location('healthy_report', Path(__file__).parents[1] / 'healthy_report.py')
report = importlib.util.module_from_spec(spec)
spec.loader.exec_module(report)


def result(rows):
    keys = list(rows[0]) if rows else ['PartitionName']
    return [(key,) for key in keys], [tuple(row[key] for key in keys) for row in rows]


class FakeDb:
    format = staticmethod(report.DbHandler.format)

    def __init__(self, fail=None):
        self.sql = []
        self.fail = fail
        self.close = MagicMock()

    def query(self, sql):
        self.sql.append(sql)
        if self.fail and sql.startswith(self.fail):
            raise RuntimeError('simulated read failure')
        if sql == "SHOW PROC '/dbs'":
            return result([dict(DbId=1, DbName='db1'), dict(DbId=2, DbName='db2')])
        if sql.startswith('SHOW PROC'):
            return result([dict(TableName='表,"名', Type='OLAP')])
        if sql.startswith('SHOW DATA'):
            return result([dict(TableName='t', IndexName='base', Size='6 MB', ReplicaCount=6),
                           dict(TableName='', IndexName='rollup', Size='2 MB', ReplicaCount=2),
                           dict(TableName='', IndexName='Total', Size='8 MB', ReplicaCount=8)])
        if sql.startswith('SHOW PARTITIONS'):
            return result([dict(PartitionName='p0'), dict(PartitionName='p1')])
        if sql.startswith('SHOW TABLET'):
            return result([dict(DataSize='1 MB'), dict(DataSize='3 MB'), dict(DataSize='0 B')])
        raise AssertionError(sql)


class ReportTests(unittest.TestCase):
    def collect(self, fail=None):
        checker = report.BaseCheck()
        checker.db = FakeDb(fail)
        return checker, checker.collect(databases=['db1'])

    def test_exact_columns_and_metric_sources(self):
        checker, rows = self.collect()
        row = rows[0]
        self.assertEqual(list(row), ['db_name', 'tb_name', 'data_size', 'avg_tablet_size',
                                     'partition_count', 'replica_counts', 'sqrt'])
        self.assertEqual(row['data_size'], 8)
        self.assertEqual(row['avg_tablet_size'], 1)
        self.assertEqual(row['replica_counts'], 8)
        self.assertEqual(row['partition_count'], 2)
        self.assertEqual(row['sqrt'], 1.41)
        self.assertFalse(checker.errors)
        self.assertEqual(len(checker.db.sql), 5)
        self.assertFalse(any('CREATE' in sql or '/dbs/2' in sql for sql in checker.db.sql))

    def test_show_data_total_not_double_counted_and_fallback(self):
        checker = report.BaseCheck()
        detail = [dict(IndexName='base', Size='6 MB', ReplicaCount=6),
                  dict(IndexName='rollup', Size='2 MB', ReplicaCount=2)]
        self.assertEqual(checker.get_data_totals(detail), (8 * 1048576, 8))
        self.assertEqual(checker.get_data_totals(detail + [dict(IndexName='Total', Size='8 MB', ReplicaCount=8)]),
                         (8 * 1048576, 8))
        with self.assertRaises(ValueError):
            checker.get_data_totals([dict(IndexName='Total', Size='unknown', ReplicaCount=8)])
        with self.assertRaises(ValueError):
            checker.get_data_totals([dict(IndexName='Total', Size='1 MB', ReplicaCount='1.5')])

    def test_size_parser(self):
        from decimal import Decimal
        for value, expected in [(0, 0), ('0 B', 0), (' 1.5 MiB ', 1572864), (Decimal('1024'), 1024)]:
            self.assertEqual(report.BaseCheck.convert_size(value), expected)
        for value in (None, '', 'unknown', '1 XB', -1, float('nan'), True, '1 MB garbage', 10 ** 400):
            self.assertIsNone(report.BaseCheck.convert_size(value))

    def test_partial_failure_preserves_other_metrics(self):
        for stage, missing in [('SHOW DATA', ['data_size', 'avg_tablet_size', 'replica_counts']),
                               ('SHOW PARTITIONS', ['partition_count']), ('SHOW TABLET', ['sqrt'])]:
            checker, rows = self.collect(stage)
            self.assertTrue(checker.errors)
            for key in report.TABLE_FIELDS[2:]:
                if key in missing:
                    self.assertIsNone(rows[0][key])
                else:
                    self.assertIsNotNone(rows[0][key])

    def test_empty_table_and_single_sample(self):
        checker = report.BaseCheck()
        checker.db = FakeDb()
        query = checker.db.query
        def empty(sql):
            if sql.startswith('SHOW DATA'):
                return result([dict(IndexName='Total', Size='0 B', ReplicaCount=0)])
            if sql.startswith(('SHOW PARTITIONS', 'SHOW TABLET')):
                return result([])
            return query(sql)
        checker.db.query = empty
        row = checker.collect(['db1'])[0]
        self.assertEqual((row['data_size'], row['partition_count'], row['replica_counts'], row['sqrt']), (0, 0, 0, 0))
        self.assertIsNone(row['avg_tablet_size'])
        self.assertFalse(checker.errors)
        checker.db.query = lambda sql: result([dict(DataSize='2 MB')]) if sql.startswith('SHOW TABLET') else query(sql)
        self.assertEqual(checker.collect(['db1'])[0]['sqrt'], 0)

    def test_csv_and_json_exact_schema(self):
        _, rows = self.collect()
        reader = csv.DictReader(io.StringIO(report.render_report(rows, report.TABLE_FIELDS, 'csv'), newline=''))
        self.assertEqual(reader.fieldnames, report.TABLE_FIELDS)
        self.assertEqual(list(reader)[0]['tb_name'], '表,"名')
        self.assertEqual(json.loads(report.render_report(rows, report.TABLE_FIELDS, 'json')), rows)
        reader = csv.DictReader(io.StringIO(report.render_report([], report.TABLE_FIELDS, 'csv')))
        self.assertEqual(reader.fieldnames, report.TABLE_FIELDS)
        self.assertEqual(list(reader), [])

    def test_missing_database(self):
        checker = report.BaseCheck()
        checker.db = FakeDb()
        self.assertEqual(checker.collect(['missing']), [])
        self.assertTrue(checker.errors)

    def test_escaped_identifiers(self):
        self.assertEqual(report.quote_identifier('a`b'), '`a``b`')

    def test_connection_reuse_timeouts_and_bounded_reconnect(self):
        connection = MagicMock()
        cursor = connection.cursor.return_value.__enter__.return_value
        cursor.description = [('x',)]
        cursor.fetchall.return_value = ((1,),)
        db = report.DbHandler('user', read_timeout=7)
        with patch.object(report.pymysql, 'connect', return_value=connection) as connect:
            db.query('SHOW X')
            db.query('SHOW Y')
            self.assertEqual(connect.call_count, 1)
            self.assertEqual(connect.call_args.kwargs['read_timeout'], 7)
            cursor.execute.side_effect = [report.pymysql.err.OperationalError(2013, 'lost'), None]
            db.query('SHOW Z')
            self.assertEqual(connect.call_count, 2)
            cursor.execute.side_effect = report.pymysql.err.OperationalError(2013, 'lost')
            with self.assertRaises(report.pymysql.err.OperationalError):
                db.query('SHOW FAIL')
            self.assertEqual(connect.call_count, 3)
        db.close()

    def test_permission_error_not_retried(self):
        connection = MagicMock()
        cursor = connection.cursor.return_value.__enter__.return_value
        cursor.execute.side_effect = report.pymysql.err.OperationalError(1142, 'denied')
        db = report.DbHandler('user')
        with patch.object(report.pymysql, 'connect', return_value=connection) as connect:
            with self.assertRaises(report.pymysql.err.OperationalError):
                db.query('SHOW X')
            self.assertEqual(connect.call_count, 1)
        db.close()

    def test_main_exit_codes_and_single_csv(self):
        for failure, expected in [(None, 0), ('SHOW TABLET', 2), ("SHOW PROC '/dbs'", 1), ('write', 1)]:
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as directory:
                fake = FakeDb(failure if failure != 'write' else None)
                with patch.object(report, 'DbHandler', return_value=fake):
                    args = ['--host', 'fe', '--port', '9030', '--user', 'root', '--password', '',
                            '--databases', ' db1, db1, ', '--output-dir', directory]
                    if failure == 'write':
                        with patch.object(report, 'save_to_file', side_effect=OSError('disk full')):
                            self.assertEqual(report.main(args), expected)
                    else:
                        self.assertEqual(report.main(args), expected)
                        files = list(Path(directory).iterdir())
                        self.assertEqual(len(files), 0 if expected == 1 else 1)
                        if files:
                            self.assertEqual(files[0].suffix, '.csv')
                            self.assertTrue(files[0].read_bytes().startswith(b'\xef\xbb\xbf'))
                fake.close.assert_called_once()

    def test_password_prompt_and_explicit_values(self):
        from argparse import Namespace
        parser = MagicMock()
        with patch.object(report.getpass, 'getpass', return_value='test-only-secret') as prompt:
            self.assertEqual(report.resolve_password(Namespace(password=None, password_env=None), parser), 'test-only-secret')
            prompt.assert_called_once()
        for value in ('', 'explicit-test-value'):
            with patch.object(report.getpass, 'getpass') as prompt:
                self.assertEqual(report.resolve_password(Namespace(password=value, password_env=None), parser), value)
                prompt.assert_not_called()

    def test_password_from_environment_missing_and_empty(self):
        from argparse import ArgumentParser, Namespace
        args = Namespace(password=None, password_env='TEST_SR_PASSWORD')
        with patch.dict(report.os.environ, {'TEST_SR_PASSWORD': 'test-only-secret'}, clear=True):
            self.assertEqual(report.resolve_password(args, ArgumentParser()), 'test-only-secret')
        with patch.dict(report.os.environ, {'TEST_SR_PASSWORD': ''}, clear=True):
            self.assertEqual(report.resolve_password(args, ArgumentParser()), '')
        with patch.dict(report.os.environ, {}, clear=True):
            with self.assertRaises(SystemExit):
                report.resolve_password(args, ArgumentParser())

    def test_prompt_fallback_is_disabled(self):
        from argparse import ArgumentParser, Namespace
        def insecure_prompt(*args):
            report.warnings.warn('terminal cannot disable echo', report.getpass.GetPassWarning)
            self.fail('Must stop before reading visible input')
        with patch.object(report.getpass, 'getpass', side_effect=insecure_prompt):
            with self.assertRaises(SystemExit):
                report.resolve_password(Namespace(password=None, password_env=None), ArgumentParser())

    def test_cli_password_paths_and_cancellation(self):
        base = ['--host', 'fe', '--port', '9030', '--user', 'root']
        for options in ([], ['-p'], ['--password'], ['--password-env', 'TEST_SR_PASSWORD']):
            with tempfile.TemporaryDirectory() as directory:
                fake = FakeDb()
                with patch.object(report, 'DbHandler', return_value=fake) as handler, \
                     patch.object(report.getpass, 'getpass', return_value='test-only-secret'), \
                     patch.dict(report.os.environ, {'TEST_SR_PASSWORD': 'test-only-secret'}):
                    self.assertEqual(report.main(base + options + ['--output-dir', directory]), 0)
                    self.assertEqual(handler.call_args.kwargs['passwd'], 'test-only-secret')
        with patch.object(report.getpass, 'getpass', side_effect=KeyboardInterrupt), \
             patch.object(report, 'BaseCheck') as checker:
            self.assertEqual(report.main(base), 130)
            checker.assert_not_called()
        with patch.object(report, 'BaseCheck') as checker:
            with self.assertRaises(SystemExit):
                report.main(base + ['--password', 'dummy', '--password-env', 'TEST_SR_PASSWORD'])
            checker.assert_not_called()

    def test_invalid_options_before_connection(self):
        base = ['--host', 'fe', '--port', '9030', '--user', 'root', '--password', '']
        for args in (['--databases', ' , '], ['--read-timeout', '0'], ['--module', 'replicas']):
            with patch.object(report, 'BaseCheck') as checker:
                with self.assertRaises(SystemExit) as exc:
                    report.main(base + args)
                self.assertEqual(exc.exception.code, 2)
                checker.assert_not_called()


if __name__ == '__main__':
    unittest.main()
