import argparse
import csv
import json
import os
import statistics
import subprocess
import tempfile
from datetime import datetime
from pathlib import Path


ROOT = Path(__file__).resolve().parent
REPO = ROOT.parent


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--pg-bin', type=Path, default=Path(r'C:\Program Files\PostgreSQL\18\bin'))
    parser.add_argument('--port', type=int, default=55488)
    parser.add_argument('--runs', type=int, default=5)
    args = parser.parse_args()
    if args.runs < 3:
        parser.error('--runs must be at least 3')
    output = ROOT / ('results_' + datetime.now().strftime('%Y%m%d_%H%M%S_%f'))
    output.mkdir()
    cluster = Path(tempfile.mkdtemp(prefix='lab7-'))
    env = dict(os.environ, PGCLIENTENCODING='UTF8', LC_MESSAGES='C')
    env.pop('PGOPTIONS', None)
    env.pop('PGSERVICE', None)
    env.pop('PGSERVICEFILE', None)
    started = False

    def command(binary, *parameters):
        log_path = output / f'{binary}.txt'
        with log_path.open('a', encoding='utf-8') as log:
            result = subprocess.run([str(args.pg_bin / (binary + '.exe')), *map(str, parameters)],
                                    stdout=log, stderr=subprocess.STDOUT, env=env)
        message = log_path.read_text(encoding='utf-8', errors='replace')
        if result.returncode:
            raise RuntimeError(message)
        return message

    def sql(text):
        result = subprocess.run([
            str(args.pg_bin / 'psql.exe'), '-X', '-w', '-h', '127.0.0.1',
            '-p', str(args.port), '-U', 'postgres', '-d', 'postgres',
            '-v', 'ON_ERROR_STOP=1', '-At', '-P', 'pager=off', '-f', '-'
        ], input="SET TIME ZONE 'UTC';\n" + text, capture_output=True,
            encoding='utf-8', errors='strict', env=env)
        if result.returncode:
            raise RuntimeError(result.stdout + result.stderr)
        return result.stdout.removeprefix('SET\n').strip()

    def load(path):
        return sql(path.read_text(encoding='utf-8-sig'))

    queries = {(n, stage): (ROOT / f'query_{n}_{stage}.sql').read_text(encoding='utf-8').strip().rstrip(';')
               for n in (2, 3) for stage in ('before', 'after')}
    for (n, stage), query in queries.items():
        (output / f'query_{n}_{stage}.sql').write_text(query + ';\n', encoding='utf-8')
    checks = []

    def verify(label, extra='', assertions=''):
        statements = ['BEGIN;', extra]
        for n in (2, 3):
            for stage in ('before', 'after'):
                statements.append(f'CREATE TEMP VIEW q{n}_{stage} AS {queries[n, stage]};')
            statements.append(f'''
DO $$ BEGIN
    IF EXISTS (
        (SELECT * FROM q{n}_before EXCEPT ALL SELECT * FROM q{n}_after)
        UNION ALL
        (SELECT * FROM q{n}_after EXCEPT ALL SELECT * FROM q{n}_before)
    ) THEN
        RAISE EXCEPTION 'Query {n}: results differ';
    END IF;
END $$;
''')
        statements.extend([assertions, 'ROLLBACK;'])
        sql('\n'.join(statements))
        checks.append({'dataset': label, 'query_2_equal': True, 'query_3_equal': True})
        print(f'{label}: results match', flush=True)

    samples = []

    def measure(stage, filenames):
        for n in (2, 3):
            query = queries[n, filenames]
            sql('EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) ' + query)
            for iteration in range(1, args.runs + 1):
                plan = json.loads(sql('EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) ' + query))
                (output / f'query_{n}_{stage}_{iteration}.json').write_text(
                    json.dumps(plan, indent=2), encoding='utf-8')
                top = plan[0]['Plan']
                samples.append({'query': n, 'stage': stage, 'run': iteration,
                                'execution_ms': plan[0]['Execution Time'],
                                'planning_ms': plan[0]['Planning Time'],
                                'cost': top['Total Cost'], 'estimated_rows': top['Plan Rows'],
                                'actual_rows': top['Actual Rows'],
                                'shared_hit': top.get('Shared Hit Blocks', 0),
                                'shared_read': top.get('Shared Read Blocks', 0),
                                'temp_read': top.get('Temp Read Blocks', 0),
                                'temp_written': top.get('Temp Written Blocks', 0)})
            (output / f'query_{n}_{stage}.txt').write_text(
                sql('EXPLAIN (ANALYZE, BUFFERS) ' + query) + '\n', encoding='utf-8')
            print(f'Query {n}, {stage}: measured', flush=True)

    try:
        command('initdb', '-D', cluster / 'data', '-U', 'postgres', '-A', 'trust', '--no-locale', '-E', 'UTF8')
        command('pg_ctl', '-D', cluster / 'data', '-l', cluster / 'server.log',
                '-o', f'-p {args.port} -h 127.0.0.1', '-w', 'start')
        started = True
        load(REPO / '4' / 'create.sql')
        verify('empty')
        load(REPO / '4' / 'seed.sql')
        verify('seed')
        assertions = '''
DO $$ BEGIN
    IF (SELECT max_continuous_use_time FROM q3_after WHERE line_id = 23) IS DISTINCT FROM INTERVAL '20 minutes' THEN
        RAISE EXCEPTION 'Continuous usage calculation failed';
    END IF;
    IF (SELECT active_airplanes FROM q2_after WHERE employee_id = 15) IS DISTINCT FROM 3::bigint THEN
        RAISE EXCEPTION 'Distinct active airplanes calculation failed';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM q2_after WHERE full_name = 'Dispatcher Idle' AND no_assignments_in_period AND active_airplanes = 0) THEN
        RAISE EXCEPTION 'Idle dispatcher missing';
    END IF;
END $$;
'''
        verify('boundaries', (ROOT / 'edge_data.sql').read_text(), assertions)
        load(ROOT / 'data.sql')
        sql('VACUUM (ANALYZE);')
        tables = ('employee', 'plane_positions', 'airplane_master', 'flight', 'landing', 'runway_usage', 'line')
        counts = {table: int(sql(f'SELECT COUNT(*) FROM {table}')) for table in tables}
        settings = json.loads(sql("SELECT json_object_agg(name, setting) FROM pg_settings WHERE name IN ('server_version', 'work_mem', 'shared_buffers', 'random_page_cost', 'seq_page_cost', 'max_parallel_workers_per_gather', 'jit')"))
        (output / 'environment.json').write_text(json.dumps({
            'rows': counts, 'settings': settings, 'runs': args.runs,
            'warmup_runs': 1, 'cluster': str(cluster),
            'source_queries': '5/queries.sql, queries 2 and 3',
            'data': 'deterministic synthetic history added to 4/seed.sql',
            'timing': 'one warmup per stage; EXPLAIN ANALYZE; median of measured runs; shared/OS cache not reset'
        }, indent=2), encoding='utf-8')
        verify('large_before_indexes')
        measure('before', 'before')
        load(ROOT / 'indexes.sql')
        sql('ANALYZE;')
        measure('indexes_only', 'before')
        measure('after', 'after')
        verify('large_after_indexes')
        verify('boundaries_after_indexes', (ROOT / 'edge_data.sql').read_text())
        unused = load(ROOT / 'unused_index.sql')
        (output / 'unused_index.txt').write_text(unused + '\n', encoding='utf-8')
        if 'Seq Scan' not in unused or 'Index Scan' in unused or 'Index Only Scan' in unused or 'Bitmap' in unused:
            raise RuntimeError('Expected sequential scan for a nonselective predicate')
        checks.append({'unused_index_example': True})
        (output / 'checks.json').write_text(json.dumps(checks, indent=2), encoding='utf-8')
        with (output / 'measurements.csv').open('w', newline='', encoding='utf-8') as handle:
            writer = csv.DictWriter(handle, fieldnames=list(samples[0]))
            writer.writeheader()
            writer.writerows(samples)
        comparison = []
        for n in (2, 3):
            before = statistics.median(s['execution_ms'] for s in samples if s['query'] == n and s['stage'] == 'before')
            for stage in ('before', 'indexes_only', 'after'):
                ms = statistics.median(s['execution_ms'] for s in samples if s['query'] == n and s['stage'] == stage)
                comparison.append({'query': n, 'stage': stage, 'median_ms': ms, 'speedup': round(before / ms, 3)})
        with (output / 'comparison.csv').open('w', newline='', encoding='utf-8') as handle:
            writer = csv.DictWriter(handle, fieldnames=list(comparison[0]))
            writer.writeheader()
            writer.writerows(comparison)
        print(json.dumps(comparison, indent=2), flush=True)
        print(f'Results: {output}', flush=True)
    finally:
        if started:
            command('pg_ctl', '-D', cluster / 'data', '-m', 'fast', '-w', 'stop')
        print(f'Temporary cluster retained: {cluster}', flush=True)


if __name__ == '__main__':
    main()
