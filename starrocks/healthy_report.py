# -*- coding: utf-8 -*-
"""Read-only StarRocks metadata reports; see healthy_report.README.md."""
import argparse
import csv
import getpass
from datetime import datetime
from decimal import Decimal
import io
import json
import math
import os
import re
import statistics
import sys
import warnings

import pymysql

TABLE_FIELDS = ['db_name', 'tb_name', 'data_size', 'avg_tablet_size',
                'partition_count', 'replica_counts', 'sqrt']


class DbHandler:
    """Reuse one connection; retry a read once only on a lost connection."""
    def __init__(self, user, passwd='', db='', host='localhost', port=9030,
                 connect_timeout=10, read_timeout=60, write_timeout=60):
        self.options = dict(host=host, port=port, user=user, password=passwd,
                            charset='utf8mb4', autocommit=True,
                            connect_timeout=connect_timeout,
                            read_timeout=read_timeout, write_timeout=write_timeout)
        if db:
            self.options['db'] = db
        self.connection = None

    def close(self):
        if self.connection is not None:
            self.connection.close()
            self.connection = None

    def query(self, sql, params=None):
        for attempt in range(2):
            try:
                if self.connection is None:
                    self.connection = pymysql.connect(**self.options)
                with self.connection.cursor() as cursor:
                    cursor.execute(sql, params or ())
                    return cursor.description, cursor.fetchall()
            except (pymysql.err.OperationalError, pymysql.err.InterfaceError) as exc:
                self.close()
                if attempt == 0 and exc.args and exc.args[0] in (0, 2006, 2013):
                    continue
                raise

    @staticmethod
    def format(fields, result):
        names = [field[0] for field in fields or ()]
        return [dict(zip(names, row)) for row in result]


def quote_identifier(value):
    return '`' + value.replace('`', '``') + '`'


class BaseCheck:
    def __init__(self, host='', port=9030, user='', passwd='', db='',
                 **timeouts):
        self.db = DbHandler(host=host, port=port, user=user, passwd=passwd,
                            db=db, **timeouts)
        self.errors = []
        self.table_black_list = {'information_schema', '_statistics_', 'starrocks_monitor'}

    @staticmethod
    def convert_size(value):
        """Return non-negative bytes, or None for missing/invalid values."""
        if isinstance(value, bool):
            return None
        if isinstance(value, (int, float, Decimal)):
            try:
                number = float(value)
            except (ValueError, OverflowError):
                return None
        elif isinstance(value, str):
            match = re.fullmatch(r'\s*(\d+(?:\.\d*)?|\.\d+)\s*([A-Za-z]*)\s*', value)
            if not match:
                return None
            units = {'': 1, 'B': 1}
            for power, prefix in enumerate('KMGTP', 1):
                units[prefix + 'B'] = 1024 ** power
                units[prefix + 'IB'] = 1024 ** power
            unit = match.group(2).upper()
            if unit not in units:
                return None
            number = float(match.group(1)) * units[unit]
        else:
            return None
        return number if math.isfinite(number) and number >= 0 else None

    def record_error(self, scope, stage, exc):
        message = f'{stage}: {exc}'
        self.errors.append({'scope': scope, 'stage': stage, 'error': str(exc)})
        print(f'[Warning] {scope}: {message}', file=sys.stderr)

    def get_db_tables(self, databases=None):
        fields, result = self.db.query("SHOW PROC '/dbs'")
        dbs = {str(row[1]).split(':', 1)[-1]: row[0] for row in result}
        selected = list(dict.fromkeys(databases)) if databases is not None else list(dbs)
        tables = {}
        for name in selected:
            if name not in dbs:
                self.record_error(name, 'database', 'Database not found or not visible')
                continue
            if name in self.table_black_list:
                continue
            try:
                fields, result = self.db.query(f"SHOW PROC '/dbs/{int(dbs[name])}'")
                tables[name] = [item['TableName'] for item in self.db.format(fields, result)
                                if item['Type'] in ('OLAP', 'CLOUD_NATIVE')]
            except Exception as exc:
                self.record_error(name, 'list_tables', exc)
        return tables

    def query_rows(self, sql, debug=False):
        if debug:
            print(sql, file=sys.stderr)
        fields, result = self.db.query(sql)
        return self.db.format(fields, result)

    def get_data_totals(self, rows):
        """Use Total once; sum index rows only when no Total row is provided."""
        if not rows:
            raise ValueError('SHOW DATA returned no rows')
        label = 'IndexName' if 'IndexName' in rows[0] else 'TableName'
        totals = [row for row in rows if str(row.get(label, '')).strip().lower() == 'total']
        if len(totals) > 1:
            raise ValueError('SHOW DATA returned multiple Total rows')
        selected = totals or rows
        sizes, counts = [], []
        for row in selected:
            size = self.convert_size(row['Size'])
            if size is None:
                raise ValueError(f"Invalid SHOW DATA Size: {row['Size']!r}")
            raw_count = row['ReplicaCount']
            try:
                count = int(str(raw_count).strip())
            except (ValueError, TypeError):
                raise ValueError(f'Invalid ReplicaCount: {raw_count!r}')
            if count < 0:
                raise ValueError(f'Negative ReplicaCount: {count}')
            sizes.append(size)
            counts.append(count)
        return sum(sizes), sum(counts)

    def collect(self, databases=None, debug=False):
        tables = []
        for db, names in self.get_db_tables(databases).items():
            for name in names:
                row = dict.fromkeys(TABLE_FIELDS)
                row.update(db_name=db, tb_name=name)
                scope = f'{db}.{name}'
                target = f'{quote_identifier(db)}.{quote_identifier(name)}'
                try:
                    data = self.query_rows(f'SHOW DATA FROM {target}', debug)
                    size, replicas = self.get_data_totals(data)
                    row.update(data_size=round(size / 1048576, 2), replica_counts=replicas,
                               avg_tablet_size=round(size / replicas / 1048576, 2) if replicas else None)
                    if size > 0 and replicas == 0:
                        self.record_error(scope, 'data', 'Nonzero Size with zero ReplicaCount; avg_tablet_size is unknown')
                except Exception as exc:
                    self.record_error(scope, 'data', exc)
                try:
                    partitions = self.query_rows(f'SHOW PARTITIONS FROM {target}', debug)
                    row['partition_count'] = len(partitions)
                except Exception as exc:
                    self.record_error(scope, 'partitions', exc)
                try:
                    tablets = self.query_rows(f'SHOW TABLET FROM {target}', debug)
                    if not tablets:
                        # An explicitly empty table has a known zero spread.
                        if row['data_size'] == 0:
                            row['sqrt'] = 0.0
                        else:
                            raise ValueError('SHOW TABLET returned no rows; standard deviation is unknown')
                    else:
                        sizes = [self.convert_size(item['DataSize']) for item in tablets]
                        if any(size is None for size in sizes):
                            raise ValueError('Invalid DataSize in SHOW TABLET result')
                        # Preserve the original positive-size sample convention.
                        samples = [size for size in sizes if size > 0]
                        row['sqrt'] = (round(statistics.stdev(samples) / 1048576, 2)
                                       if len(samples) > 1 else 0.0)
                except Exception as exc:
                    self.record_error(scope, 'tablets', exc)
                tables.append(row)
        return sorted(tables, key=lambda row: (row['db_name'], row['tb_name']))


def format_records_to_csv(records, fieldnames):
    output = io.StringIO(newline='')
    writer = csv.DictWriter(output, fieldnames=fieldnames)
    writer.writeheader()
    for record in records:
        writer.writerow({key: json.dumps(value, ensure_ascii=False)
                         if isinstance(value, (list, dict)) else value
                         for key, value in record.items()})
    return output.getvalue()


def save_to_file(data, output_file, format_type):
    encoding = 'utf-8-sig' if format_type == 'csv' else 'utf-8'
    with open(output_file, 'w', encoding=encoding, newline='') as handle:
        handle.write(data)
    print(f'Data has been saved to {output_file}')


def render_report(records, fields, output_format):
    if output_format == 'csv':
        return format_records_to_csv(records, fields)
    if output_format == 'json':
        return json.dumps(records, ensure_ascii=False, indent=2)
    if output_format == 'yaml':
        import yaml
        return yaml.safe_dump(records, allow_unicode=True, sort_keys=False)
    from prettytable import PrettyTable
    table = PrettyTable(fields)
    for record in records:
        table.add_row(['N/A' if record.get(key) is None else
                       '\n'.join(str(value) for value in record[key])
                       if isinstance(record[key], list) else record[key] for key in fields])
    return str(table)


def positive_int(value):
    number = int(value)
    if number <= 0:
        raise argparse.ArgumentTypeError('must be greater than zero')
    return number


def resolve_password(args, parser):
    """Read credentials without falling back to an echoing input prompt."""
    if args.password_env is not None:
        if args.password_env not in os.environ:
            parser.error('Password environment variable is not set')
        return os.environ[args.password_env]
    if args.password is not None:
        return args.password
    try:
        with warnings.catch_warnings():
            # getpass otherwise falls back to visible stdin on unsupported terminals.
            warnings.simplefilter('error', getpass.GetPassWarning)
            return getpass.getpass('StarRocks password: ')
    except (getpass.GetPassWarning, EOFError, OSError):
        parser.error('Cannot securely prompt for password; use --password-env NAME for non-interactive runs')


def main(argv=None):
    parser = argparse.ArgumentParser(description='StarRocks table size and tablet distribution report')
    parser.add_argument('--host', required=True)
    parser.add_argument('--port', type=positive_int, required=True)
    parser.add_argument('--user', required=True)
    credentials = parser.add_mutually_exclusive_group()
    credentials.add_argument('-p', '--password', nargs='?', metavar='PASSWORD',
                             help='Omit value to prompt securely; explicit values are visible in process arguments')
    credentials.add_argument('--password-env', metavar='NAME',
                             help='Read password from the named environment variable')
    parser.add_argument('--debug', action='store_true')
    parser.add_argument('--format', choices=['table', 'json', 'yaml', 'csv'], default='csv')
    parser.add_argument('--output-dir', default='./reports')
    parser.add_argument('--databases', help='Comma-separated databases; default: all visible user databases')
    parser.add_argument('--connect-timeout', type=positive_int, default=10)
    parser.add_argument('--read-timeout', type=positive_int, default=60)
    parser.add_argument('--write-timeout', type=positive_int, default=60)
    args = parser.parse_args(argv)
    if args.port > 65535:
        parser.error('--port must be <= 65535')
    databases = None
    if args.databases is not None:
        databases = list(dict.fromkeys(name.strip() for name in args.databases.split(',') if name.strip()))
        if not databases:
            parser.error('--databases must contain at least one database')
    try:
        password = resolve_password(args, parser)
    except KeyboardInterrupt:
        print('Password entry cancelled', file=sys.stderr)
        return 130
    checker = BaseCheck(host=args.host, port=args.port, user=args.user, passwd=password,
                        connect_timeout=args.connect_timeout, read_timeout=args.read_timeout,
                        write_timeout=args.write_timeout)
    try:
        tables = checker.collect(databases, args.debug)
        os.makedirs(args.output_dir, exist_ok=True)
        stamp = datetime.now().strftime('%Y%m%d_%H%M%S_%f')
        path = os.path.join(args.output_dir, f'health_report_tablets_{stamp}.{args.format}')
        save_to_file(render_report(tables, TABLE_FIELDS, args.format), path, args.format)
        print(f'Collected {len(tables)} tables; {len(checker.errors)} errors', file=sys.stderr)
        return 2 if checker.errors else 0
    except Exception as exc:
        print(f'Error: {exc}', file=sys.stderr)
        return 1
    finally:
        checker.db.close()


if __name__ == '__main__':
    sys.exit(main())
