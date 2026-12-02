#!/usr/bin/env python3
"""Run the Swift-authored scenario suite against every real execution path the app has: typed direct calls, the CLI,
and (for an app that serves HTTP) its HTTP listener.
The fixture runs typed direct calls and all assertions; Python only drives transports.
All state, files, credentials and processes are isolated from the installed app.
"""
import base64
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
from macapp import ROOT, generation  # noqa: E402

PRODUCTS = ROOT/'build/Build/Products/Debug'
CONFIG = generation()
APP = CONFIG['coreModule'].removesuffix('Core')
CLI_NAME = CONFIG.get('cliName', APP.lower())
CLI = PRODUCTS/CLI_NAME
FIXTURE = PRODUCTS/(APP + 'AutomationFixture')


def wait_line(process):
    assert select.select([process.stdout], [], [], 20)[0], 'Readiness timed out'
    line = process.stdout.readline()
    assert line, 'Fixture exited before readiness: ' + process.stderr.read()
    return line


def stop(process):
    if process and process.poll() is None:
        process.send_signal(signal.SIGTERM)
        try:
            process.wait(timeout=22)
        except subprocess.TimeoutExpired:
            process.kill(); process.wait()
            raise AssertionError('Shutdown exceeded deadline')


def receive(connection, count):
    data = b''
    while len(data) < count:
        chunk = connection.recv(count-len(data))
        assert chunk, 'Truncated fixture control response'
        data += chunk
    return data


def run(transport):
    """One transport's whole pass: its own fixture, folder, and configuration, so they run side by side."""
    with tempfile.TemporaryDirectory(prefix='operation-scenarios-', dir='/tmp') as temporary:
        root = Path(temporary)
        env = {**os.environ, 'TASKS_AUTOMATION_ROOT': str(root), 'APP_AUTOMATION_ROOT': str(root), 'XDG_CONFIG_HOME': str(root/'config')}
        fixture = server = None
        try:
            fixture = subprocess.Popen([str(FIXTURE), str(root), '--scenarios'], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
            assert wait_line(fixture).strip() == 'ready'

            def control(operation, value=None):
                request_id = str(uuid.uuid4())
                frame = json.dumps(dict(protocolVersion=1, requestId=request_id, operation=operation, input=value or {})).encode()
                with socket.socket(socket.AF_UNIX) as connection:
                    connection.settimeout(20)
                    connection.connect(str(root/'automation.sock'))
                    connection.sendall(struct.pack('>I', len(frame)) + frame)
                    length, = struct.unpack('>I', receive(connection, 4))
                    assert length <= 1_048_576
                    response = json.loads(receive(connection, length))
                assert response['requestId'].lower() == request_id.lower()
                assert 'error' not in response, response.get('error')
                return response['data']

            def run_cli(arguments):
                result = subprocess.run([str(CLI), *arguments, '--json'], capture_output=True, text=True, timeout=20, env=env)
                if result.returncode:
                    assert not result.stdout, 'Errors must use stderr'
                    return json.loads(result.stderr)
                assert not result.stderr, result.stderr
                return json.loads(result.stdout)

            operations = run_cli(['api', 'operations'])['data']['operations']
            required = {op['id'] for op in operations}
            # An app that serves HTTP issues its credential on every pass, so each transport sees the same state.
            if CONFIG.get('http'):
                token = run_cli(['api', 'token', 'create'])['data']['token']
            if transport == 'http':
                server = subprocess.Popen([str(CLI), 'serve', '--port', '0', '--json'], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
                address = json.loads(wait_line(server))['address']
                request = urllib.request.Request(address+'/operations', headers={'Authorization': 'Bearer '+token})
                with urllib.request.urlopen(request, timeout=20) as response:
                    assert json.load(response) == operations, 'HTTP and CLI operation discovery differs'
            while True:
                scenario = control('$scenarioNext')
                if scenario.get('done'):
                    assert set(scenario['verified']) == required, 'Coverage is incomplete'
                    break
                op, values = scenario['definition'], scenario['input']
                assert op in operations, 'Scenario operation differs from generated discovery'
                if transport == 'direct':
                    result = control('$scenarioDirect')
                elif transport == 'cli':
                    args = list(op['command'])
                    values = dict(values)
                    if op['upload']:
                        args += ['--file', str(root/'Transfers'/values.pop('transfer'))]
                    output = root/'exported.bin'
                    if op['download']:
                        args += ['--output', str(output), '--force']
                    payload = root/'input.json'
                    payload.write_text(json.dumps(values))
                    args += ['--input-file', str(payload)]
                    result = run_cli(args)
                    if op['download'] and 'error' not in result:
                        result = {'data': {'download': base64.b64encode(output.read_bytes()).decode()}}
                else:
                    path, query, body = op['path'], {}, {}
                    for field in op['fields']:
                        if field['name'] not in values:
                            continue
                        value = values[field['name']]
                        if field['location'] == 'path':
                            path = path.replace('{'+field['name']+'}', urllib.parse.quote(str(value), safe=''))
                        elif field['location'] == 'query':
                            query[field['name']] = str(value).lower() if isinstance(value, bool) else value
                        else:
                            body[field['name']] = value
                    if query:
                        path += '?' + urllib.parse.urlencode(query)
                    headers = {'Authorization': 'Bearer '+token}
                    if op['upload']:
                        payload = (root/'Transfers'/values['transfer']).read_bytes()
                        headers['Content-Type'] = 'application/octet-stream'
                    elif body or any(f['location'] == 'body' for f in op['fields']):
                        payload = json.dumps(body).encode(); headers['Content-Type'] = 'application/json'
                    else:
                        payload = None
                    request = urllib.request.Request(address+path, data=payload, headers=headers, method=op['method'])
                    try:
                        response = urllib.request.urlopen(request, timeout=20)
                    except urllib.error.HTTPError as error:
                        response = error
                    with response:
                        data = response.read()
                        assert response.headers['X-Request-ID'], 'Missing request correlation ID'
                        if op['download'] and response.status == 200:
                            result = {'data': {'download': base64.b64encode(data).decode()}}
                        else:
                            result = json.loads(data)
                try:
                    control('$scenarioAssert', result)
                except AssertionError as error:
                    raise AssertionError(f'{transport}/{op["id"]}: {error}') from error
            return scenario, f'{transport}: {len(required)} operations verified in {scenario["steps"]} executed Swift scenarios'
        finally:
            stop(server); stop(fixture)


# The transports at once (the CLI pass starts a process per step and takes twice as long as the direct one). Each
# finishes even if another fails, and the first failure in this order is the one reported.
transports = ('direct', 'cli') + (('http',) if CONFIG.get('http') else ())
with ThreadPoolExecutor(max_workers=len(transports)) as pool:
    passes = [pool.submit(run, transport) for transport in transports]
reports = {}
for transport, finished in zip(transports, passes):
    reports[transport], summary = finished.result()
    print(summary)
output = ROOT/'build/verification/scenarios.json'
output.parent.mkdir(parents=True, exist_ok=True)
output.write_text(json.dumps(reports, indent=2, sort_keys=True)+'\n')
print('PASS: identical Swift scenario assertions across ' + ', '.join(transports) + '.')
