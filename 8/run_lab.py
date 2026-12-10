import argparse
import json
import os
import queue
import subprocess
import tempfile
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path


ROOT = Path(__file__).resolve().parent
REPO = ROOT.parent


class Session:
    def __init__(self, command, env, log):
        self.log = log.open('w', encoding='utf-8')
        self.lines = queue.Queue()
        self.process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT, text=True, encoding='utf-8', env=env)
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()
        self.run("SET statement_timeout = '15s'; SET lock_timeout = '10s'; SET deadlock_timeout = '100ms';")
        self.pid = int(self.run('SELECT pg_backend_pid();')[-1])

    def read(self):
        for line in self.process.stdout:
            self.log.write(line)
            self.log.flush()
            self.lines.put(line.rstrip('\n'))
        self.lines.put(None)

    def run(self, sql, allow_error=False):
        marker = 'done_' + uuid.uuid4().hex
        self.log.write('\nSQL> ' + sql + '\n')
        self.log.flush()
        self.process.stdin.write(sql + '\n\\echo ' + marker + '\n')
        self.process.stdin.flush()
        result = []
        deadline = time.monotonic() + 25
        while True:
            line = self.lines.get(timeout=max(0.01, deadline - time.monotonic()))
            if line is None:
                raise RuntimeError('psql closed unexpectedly')
            if line == marker:
                break
            result.append(line)
        if not allow_error and any('ERROR:' in line or 'FATAL:' in line for line in result):
            raise RuntimeError('\n'.join(result))
        return result

    def close(self):
        if self.process.poll() is None:
            self.process.stdin.write('ROLLBACK;\n\\q\n')
            self.process.stdin.flush()
            self.process.wait(timeout=20)
        self.reader.join(timeout=5)
        self.log.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--pg-bin', type=Path, default=Path(r'C:\Program Files\PostgreSQL\18\bin'))
    parser.add_argument('--port', type=int, default=55489)
    parser.add_argument('--runs', type=int, default=5)
    args = parser.parse_args()
    if args.runs < 1:
        parser.error('--runs must be positive')
    output = ROOT / ('results_' + datetime.now().strftime('%Y%m%d_%H%M%S_%f'))
    output.mkdir()
    cluster = Path(tempfile.mkdtemp(prefix='lab8-'))
    env = dict(os.environ, PGCLIENTENCODING='UTF8', LC_MESSAGES='C')
    for key in ('PGOPTIONS', 'PGSERVICE', 'PGSERVICEFILE'):
        env.pop(key, None)
    psql = [str(args.pg_bin / 'psql.exe'), '-X', '-w', '-h', '127.0.0.1',
            '-p', str(args.port), '-U', 'postgres', '-d', 'postgres', '-qAt',
            '-v', 'VERBOSITY=verbose', '-P', 'pager=off', '-f', '-']
    sessions = []
    checks = []
    started = False

    def command(name, *parameters):
        with (output / (name + '.txt')).open('a', encoding='utf-8') as log:
            subprocess.run([str(args.pg_bin / (name + '.exe')), *map(str, parameters)],
                           stdout=log, stderr=subprocess.STDOUT, env=env, check=True)

    def check(name, condition, **details):
        checks.append(dict(name=name, passed=bool(condition), **details))
        (output / 'checks.json').write_text(json.dumps(checks, indent=2), encoding='utf-8')
        if not condition:
            raise AssertionError(name + ': ' + str(details))
        print(name + ': OK', flush=True)

    def wait_blocked(waiter, blocker):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if control.run(f'SELECT {blocker.pid} = ANY(pg_blocking_pids({waiter.pid}));') == ['t']:
                return
            time.sleep(0.03)
        raise TimeoutError('Expected blocking did not occur')

    try:
        command('initdb', '-D', cluster / 'data', '-U', 'postgres', '-A', 'trust', '--no-locale', '-E', 'UTF8')
        command('pg_ctl', '-D', cluster / 'data', '-l', cluster / 'server.log',
                '-o', f'-p {args.port} -h 127.0.0.1', '-w', 'start')
        started = True
        for name in ('control', 'session_a', 'session_b'):
            sessions.append(Session(psql, env, output / (name + '.txt')))
        control, a, b = sessions
        for path in (REPO / '4' / 'create.sql', REPO / '4' / 'seed.sql', ROOT / 'operations.sql'):
            control.run(path.read_text(encoding='utf-8-sig'))
        (output / 'environment.json').write_text(json.dumps({
            'server': control.run('SELECT version();'), 'port': args.port,
            'cluster': str(cluster), 'runs': args.runs,
            'isolation': control.run('SHOW transaction_isolation;')}, indent=2), encoding='utf-8')
        line1, line2 = map(int, control.run('SELECT line_id FROM public.line WHERE is_free ORDER BY line_id LIMIT 2;'))
        flights = list(map(int, control.run(f"""
            INSERT INTO public.flight(airplane_id, employee_id, takeoff_line_id,
                destination_airport_id, planned_takeoff_time, planned_land_time)
            SELECT airplane_id, employee_id, {line1}, destination_airport_id,
                clock_timestamp() + interval '1 day', clock_timestamp() + interval '1 day 2 hours'
            FROM public.flight ORDER BY flight_id LIMIT 2 RETURNING flight_id;
        """)))
        usages = list(map(int, control.run(f"""
            INSERT INTO public.runway_usage(line_id, flight_id, operation_type, assigned_at)
            VALUES ({line1}, {flights[0]}, 'takeoff', clock_timestamp()),
                   ({line1}, {flights[1]}, 'takeoff', clock_timestamp()) RETURNING usage_id;
        """)))
        u1, u2 = usages
        fixture = {'line_ids': [line1, line2], 'usage_ids': usages, 'flight_ids': flights}
        (output / 'fixture.json').write_text(json.dumps(fixture, indent=2), encoding='utf-8')

        def reset():
            control.run(f"""
                UPDATE public.runway_usage SET occupied_at = NULL
                WHERE usage_id IN ({u1}, {u2});
                UPDATE public.line SET is_free = true WHERE line_id IN ({line1}, {line2});
            """)

        def invariant():
            return control.run((ROOT / 'check.sql').read_text(encoding='utf-8')) == []

        def occupied():
            return int(control.run(f"SELECT count(*) FROM public.runway_usage WHERE line_id = {line1} AND occupied_at IS NOT NULL AND released_at IS NULL;")[-1])

        def naive_read(session, usage):
            return session.run((ROOT / 'naive_read.sql').read_text().replace(':usage_id', str(usage))) == ['t']

        def naive_write(session, usage):
            session.run((ROOT / 'naive_write.sql').read_text().replace(':usage_id', str(usage)))

        reset()
        check('initial_invariant', invariant())
        check('naive_first_available', naive_read(a, u1))
        naive_write(a, u1)
        check('naive_second_rejected_sequentially', not naive_read(b, u2))
        b.run('ROLLBACK;')
        check('naive_sequential_invariant', occupied() == 1 and invariant())

        with ThreadPoolExecutor(max_workers=2) as pool:
            reset()
            check('naive_a_reads_free', naive_read(a, u1))
            check('naive_b_reads_free', naive_read(b, u2))
            futures = [pool.submit(naive_write, a, u1), pool.submit(naive_write, b, u2)]
            for future in futures:
                future.result()
            check('race_reproduced', occupied() == 2 and not invariant(), occupied=occupied())

            for method in ('occupy_locked', 'occupy_atomic'):
                for iteration in range(args.runs):
                    reset()
                    first, second = (a, b) if iteration % 2 == 0 else (b, a)
                    first.run('BEGIN ISOLATION LEVEL READ COMMITTED;')
                    second.run('BEGIN ISOLATION LEVEL READ COMMITTED;')
                    check(f'{method}_{iteration}_first', first.run(f'SELECT lab8.{method}({u1});') == ['t'])
                    pending = pool.submit(second.run, f'SELECT lab8.{method}({u2});')
                    wait_blocked(second, first)
                    first.run('COMMIT;')
                    check(f'{method}_{iteration}_second', pending.result() == ['f'])
                    second.run('COMMIT;')
                    check(f'{method}_{iteration}_invariant', occupied() == 1 and invariant())

                check(method + '_unknown_usage', a.run(f'SELECT lab8.{method}(-1);') == ['f'])
                check(method + '_repeat_usage', a.run(f'SELECT lab8.{method}({u1});') == ['f'])
                reset()
                a.run('BEGIN;')
                a.run(f'SELECT lab8.{method}({u1});')
                a.run('ROLLBACK;')
                check(method + '_rollback', occupied() == 0 and invariant())
                a.run('BEGIN;')
                b.run('BEGIN;')
                a.run(f'SELECT lab8.{method}({u1});')
                pending = pool.submit(b.run, f'SELECT lab8.{method}({u2});')
                wait_blocked(b, a)
                a.run('ROLLBACK;')
                check(method + '_waiter_after_rollback', pending.result() == ['t'])
                b.run('COMMIT;')
                check(method + '_rollback_invariant', occupied() == 1 and invariant())
                reset()
                control.run(f'UPDATE public.runway_usage SET line_id = {line2} WHERE usage_id = {u2};')
                a.run('BEGIN;')
                b.run('BEGIN;')
                a.run(f'SELECT lab8.{method}({u1});')
                check(method + '_independent_runways', b.run(f'SELECT lab8.{method}({u2});') == ['t'])
                a.run('COMMIT;')
                b.run('COMMIT;')
                check(method + '_independent_invariant', invariant())
                reset()
                control.run(f'UPDATE public.runway_usage SET line_id = {line1} WHERE usage_id = {u2};')

            reset()
            a.run('BEGIN;')
            b.run('BEGIN;')
            a.run(f'SELECT line_id FROM public.line WHERE line_id = {line1} FOR UPDATE;')
            b.run(f'SELECT line_id FROM public.line WHERE line_id = {line2} FOR UPDATE;')
            pending = pool.submit(a.run, f'SELECT line_id FROM public.line WHERE line_id = {line2} FOR UPDATE;', True)
            wait_blocked(a, b)
            result_b = b.run(f'SELECT line_id FROM public.line WHERE line_id = {line1} FOR UPDATE;', True)
            result_a = pending.result()
            errors = [line for line in result_a + result_b if 'ERROR:' in line]
            check('deadlock_40P01', len(errors) == 1 and '40P01' in errors[0], errors=errors)
            a.run('ROLLBACK;')
            b.run('ROLLBACK;')

            ordered = f'SELECT line_id FROM public.line WHERE line_id IN ({line1}, {line2}) ORDER BY line_id FOR UPDATE;'
            a.run('BEGIN;')
            b.run('BEGIN;')
            a.run(ordered)
            pending = pool.submit(b.run, ordered)
            wait_blocked(b, a)
            a.run('COMMIT;')
            check('ordered_locks_no_deadlock', pending.result() == [str(line1), str(line2)])
            b.run('COMMIT;')
            check('final_invariant', invariant())
        print('Results: ' + str(output), flush=True)
    finally:
        for session in reversed(sessions):
            session.close()
        if started:
            command('pg_ctl', '-D', cluster / 'data', '-m', 'fast', '-w', 'stop')
        print('Retained cluster: ' + str(cluster), flush=True)


if __name__ == '__main__':
    main()
