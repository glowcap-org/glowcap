"""Recording Docker executable for the installed host deployment checks."""

import sys


def docker_fixture(scratch):
    fakebin = scratch / "fake tools"
    fakebin.mkdir()
    docker = fakebin / "docker"
    docker.write_text(
        f"#!{sys.executable} -S\n"
        + """
import json, os, pathlib, signal, sys, time
a = sys.argv[1:]
with open(os.environ['DOCKER_LOG'], 'a') as f:
    f.write(json.dumps(a) + '\\n')
if a[:1] == ['compose'] and a[1:2] != ['version'] and 'EXPECT_SESSION_ENV_FILE' in os.environ:
    assert os.environ.get('GLOWCAP_ROOMS_SESSION_ENV_FILE') == os.environ['EXPECT_SESSION_ENV_FILE']
if a[:1] == ['compose'] and os.environ.get('COMPOSE_PROJECT_NAME') == 'unrelated':
    raise AssertionError('base project overridden by the shell')
if 'ADMIN_SCENARIO' in os.environ:
    scenario = pathlib.Path(os.environ['ADMIN_SCENARIO'])
    case = json.loads(scenario.read_text())
    storage = case.get('storage', {}).get(str(case.get('current')))
    if a[:2]==['image','inspect'] and 'org.glowcap.rooms.release-check' in ' '.join(a):
        print('' if case.get('old_image') else '1')
        sys.exit(0)
    if 'RELEASE_SESSION' in os.environ:
        if a[0]=='run' and a[-2:] == ['check-released','/session-state']:
            staged = '-wren-' in a[a.index('--mount')+1]
            assert (staged or not case['containers']) and '--network=none' in a and '--pull=never' in a
            assert '--read-only' in a and '--cap-drop=ALL' in a and '--security-opt=no-new-privileges' in a
            assert a[a.index('--mount')+1].endswith('_session-state,dst=/session-state,volume-nocopy')
            verifier = pathlib.Path(os.environ['RELEASE_CLI']).parents[1] / 'libexec/rooms-session'
            os.execv(verifier, [str(verifier),'check-released',os.environ['RELEASE_STAGED' if staged else 'RELEASE_SESSION']])
        if a[:2] == ['ps','--no-trunc']:
            for cid, service in [('c'*64, 'session'), ('d'*64, 'directory')]:
                print(json.dumps([cid, 'running', 'healthy', os.environ['RELEASE_ROOT'], 'glowcap-rooms', service]))
            for cid, project, directory, service in case['containers']:
                if service == 'bot' and case.get('agent_stopped'): continue
                health = 'unhealthy' if service == 'bot' else 'healthy'
                state = 'restarting' if service == 'bot' and case.get('restarting') else 'running'
                print(json.dumps([cid, state, health, directory, project, service]))
            sys.exit(0)
        if a[:2] == ['exec', 'd'*64] and a[-1] == 'locator':
            print(os.environ['RELEASE_LOCATOR'])
            sys.exit(0)
        if a[:2] == ['exec', 'c'*64] and 'ready' in a:
            cli = os.environ['RELEASE_CLI']
            os.execv(cli, [cli, 'apps', 'rooms', 'session', 'ready', '--file=' + os.environ['RELEASE_OWNER']])
        if a[:2] == ['exec', 'b'*64]:
            cmd = [os.environ['RELEASE_CLI'], *a[3:]]
            for i, arg in enumerate(cmd):
                if arg == '--file=/run/rooms-session/use.sturdyref': cmd[i] = '--file=' + os.environ['RELEASE_READY']
                if arg == '--dir=/session-state': cmd[i] = '--dir=' + os.environ['RELEASE_SESSION']
            os.execv(cmd[0], cmd)
    removed = case.setdefault('removed', [])
    if a[:4] == ['ps', '--all', '--no-trunc', '--format'] and 'containers' in case:
        if case['running']['iris']:
            for row in case['containers']: print(json.dumps(row))
        sys.exit(0)
    if 'containers' in case and a[:2] == ['container', 'inspect']:
        cid, project, directory, service = next(row for row in case['containers'] if row[0]==a[-1])
        if '.HostConfig.Mounts' in a[-2]:
            actual = [('session-state','/session-state')] if service == 'member-session' else [('bot-state','/bot-state'),('bot-home','/bot-state/home')]
            if service == 'member-session' and case.get('old_override'): project = 'another-store'
            mounts = [dict(Type='volume',Destination=path,Name=project+'_'+key,Source='/data') for key,path in actual]
            if service == 'member-session' and case.get('extra_bind'):
                mounts.append(dict(Type='bind',Source='/data/notes',Destination='/notes'))
            specs = [dict(Target='/session-state',VolumeOptions=dict(Subpath='other'))] if case.get('subpath') else None
            tmpfs = {'/run/rooms-session':'mode=0700'}
            if case.get('nested'): tmpfs['/session-state/data'] = ''
            args = ['apps','rooms','session','serve','--dir=/session-state','--readiness-file=/run/rooms-session/use.sturdyref']
            if case.get('redirect'): args[-1] = '--readiness-file=/elsewhere'
            image = 'sha256:' + ('b' if case.get('foreign_image') else 'a')*64
            print(json.dumps(dict(mounts=mounts,specs=specs,tmpfs=tmpfs,args=args,path='/runtime/bin/glowcap',image=image)))
            sys.exit(0)
        state = 'running'
        if service == 'bot':
            if case.get('agent_stopped'): state = 'exited'
            elif case.get('restarting'): state = 'restarting'
        print(state)
        sys.exit(0)
    if 'containers' in case and a[0] == 'exec' and a[-3:] == ['bot', 'status', '--dir=/bot-state']:
        assert a[1] == case['containers'][0][0]
        assert not case.get('restarting')
        busy = int(case['current'] in case['busy'])
        print(json.dumps(dict(running=True, status=dict(open_turns=busy, sending=0, queued=0))))
        sys.exit(0)
    if 'containers' in case and a[0] in ('stop', 'rm'):
        assert a[-1] in [row[0] for row in case['containers']]
        if a[0] == 'stop' and 'RELEASE_SESSION' in os.environ and a[-1] == 'a'*64:
            case['agent_stopped'] = True
            scenario.write_text(json.dumps(case))
        if a[0] == 'stop' and 'RELEASE_SESSION' in os.environ and a[-1] == 'b'*64:
            import subprocess
            session = [os.environ['RELEASE_CLI'],'apps','rooms','session','--dir='+os.environ['RELEASE_SESSION']]
            if case.get('late_grant'):
                subprocess.run([*session[:4],'access','issue',session[-1],'--id=late','--label=late','--rights=observer'],check=True,capture_output=True)
            subprocess.run([*session[:4],'stop',session[-1]],check=True,capture_output=True)
        if a[0] == 'rm':
            case['containers'] = [row for row in case['containers'] if row[0] != a[-1]]
            case['running']['iris'] = bool(case['containers'])
            case['stopped'] = not case['running']['iris']
            scenario.write_text(json.dumps(case))
        sys.exit(0)
    def withdraw(default):
        # The host removes the file at `grant_path`, or at `default` without one.
        # `grant_text` makes it write that text there instead, and `grant_mode`
        # makes it change that file's mode instead.
        path = pathlib.Path(case.get('grant_path', default))
        if 'grant_mode' in case: os.chmod(path, case['grant_mode'])
        elif 'grant_text' in case: path.write_text(case['grant_text'])
        else: path.unlink(missing_ok=True)
    def present(name):
        if name == case.get('gone', {}).get(str(case.get('current'))): return False
        return name not in removed and name.rsplit('_', 1)[1] not in case.get('missing', [])
    if a[:3] == ['volume', 'ls', '--quiet']:
        # `ungrant_when` maps a request to the volume check that changes the
        # file at `grant_path`: `before_stop` or `after_stop` of the bot.
        late = case.get('ungrant_when', {}).get(str(case.get('current')))
        if late == 'before_stop' and not case.get('stopped') or late == 'after_stop' and case.get('stopped'):
            withdraw(case['grant_path'])
        # `lock_after_stop` changes a mode once a volume check follows the stop.
        lock = case.get('lock_after_stop')
        if lock and case.get('stopped'):
            os.chmod(lock['path'], lock['mode'])
        for expr in a[4::2]:
            value = expr.removeprefix('name=')
            # Docker matches a name filter as a substring of each volume's name.
            # The volumes are those in `held` and the one the filter names whole.
            volumes = [name for name in case.get('held', []) if name not in removed]
            if '_' in value and present(value) and value not in volumes: volumes.append(value)
            for name in volumes:
                if value in name: print(name)
        sys.exit(0)
    if a[:2] == ['volume', 'inspect']:
        # `start_on_check` maps a request to a member that starts as its volumes are inspected.
        started = case.get('start_on_check', {}).pop(str(case.get('current')), None)
        if started:
            case.setdefault('running', {})[started] = True
            scenario.write_text(json.dumps(case))
        if not all(present(name) for name in a[2:]):
            print('Error: No such volume', file=sys.stderr)
            sys.exit(1)
        volumes = []
        for name in a[2:]:
            project, key = name.split('_')
            labels = {'com.docker.compose.project': project, 'com.docker.compose.volume': key}
            created = case.get('created', {}).get(name, '2026-01-01T00:00:00Z')
            volumes.append(dict(Name=name, Driver='local', Options=None, Labels=labels, CreatedAt=created))
        # `vanished` takes the last volume away between listing and inspecting. Docker
        # then prints the volumes it found, fails, and lists one fewer for this request.
        if storage == 'vanished':
            case.setdefault('gone', {})[str(case.get('current'))] = volumes.pop()['Name']
            scenario.write_text(json.dumps(case))
            print(json.dumps(volumes))
            print('Error response from daemon: get volume: no such volume', file=sys.stderr)
            sys.exit(1)
        if storage == 'wrong-label':
            volumes[-1]['Labels']['com.docker.compose.project'] = 'other'
        print(json.dumps(volumes))
        sys.exit(0)
    if a[:2] == ['volume', 'rm']:
        siblings = [name for name in removed if name.startswith(a[2].rsplit('_', 1)[0] + '_')]
        # A hook runs one command while the controller holds the deployment lock.
        hook = case.pop('rm_hook', None)
        if hook:
            env = {k: v for k, v in os.environ.items() if k != 'ADMIN_SCENARIO'}
            import subprocess
            hooked = subprocess.run(hook['argv'], env=env, capture_output=True, text=True, timeout=10)
            pathlib.Path(hook['result']).write_text(json.dumps(dict(code=hooked.returncode, stderr=hooked.stderr)))
        # `lost` refuses every removal. `partial` refuses after the first.
        if storage == 'lost' or (storage == 'partial' and siblings):
            sys.exit(1)
        # `killed` ends the client before the first removal, as a timeout does.
        if storage == 'killed' and not siblings:
            os.kill(os.getpid(), signal.SIGKILL)
        removed.append(a[2])
        scenario.write_text(json.dumps(case))
        # `rm_chmod` changes a mode once the named volume is gone.
        after = case.get('rm_chmod')
        if after and a[2].endswith('_' + after['after']):
            os.chmod(after['path'], after['mode'])
        sys.exit(0)
    if a[:3] == ['ps', '--all', '--format'] and case.get('start_after_stop') and case.get('stopped'):
        # `start_after_stop` names a member that starts as a volume check follows its stop.
        case['running'][case['start_after_stop']] = True
        scenario.write_text(json.dumps(case))
        print(a[-1].split('=')[1].split('_')[0] + '!bot-1')
        sys.exit(0)
    if a[:3] == ['ps', '--all', '--format'] and storage == 'attached':
        print(a[-1].split('=')[1].split('_')[0] + '!bot-1')
        sys.exit(0)
    # `shared` has a container Compose did not start hold a volume, as `docker run -v` leaves one.
    if a[:3] == ['ps', '--all', '--format'] and storage == 'shared':
        print('!stray')
        sys.exit(0)
if 'ADMIN_SCENARIO' in os.environ and '--project-directory' in a:
    project = pathlib.Path(a[a.index('--project-directory') + 1])
    member = project.name
    running = case.setdefault('running', {})
    current = case.get('current')
    if a[-3:] == ['config', '--format', 'json']:
        prefix = a[a.index('--project-name') + 1] + '_'
        volumes = {}
        services = {'bot': {'volumes': []}, 'member-session': {'volumes': []}}
        for key, target in [('session-state','/session-state'), ('bot-state','/bot-state'), ('bot-home','/bot-state/home')]:
            service = 'member-session' if key == 'session-state' else 'bot'
            mount_type = 'bind' if storage == 'bind' else 'volume'
            services[service]['volumes'].append(dict(source=key, target=target, type=mount_type))
            volumes[key] = dict(name=prefix + key, external=storage == 'external')
        if case.get('extra_bind'):
            services['member-session']['volumes'].append(dict(source='/data/notes',target='/notes',type='bind'))
        # `extra` declares a named volume beyond the member's three.
        if storage == 'extra':
            volumes['cache'] = dict(name=prefix + 'cache', external=False)
        print(json.dumps(dict(services=services, volumes=volumes)))
        sys.exit(0)
    if a[-3:] == ['ps', '-q', 'bot']:
        if running.get(member): print('active')
        sys.exit(0)
    if a[-3:] == ['bot', 'ready', '--dir=/bot-state']:
        assert running[member]
        sys.exit(int(current in case.get('unready', [])))
    if a[-3:] == ['bot', 'status', '--dir=/bot-state']:
        assert running[member]
        busy = int(current in case['busy'])
        # `unreported` maps a request to the one status read, counted from 1,
        # that the bot does not report as running.
        reads = case.setdefault('status_reads', {})
        reads[str(current)] = reads.get(str(current), 0) + 1
        scenario.write_text(json.dumps(case))
        reports = case.get('unreported', {}).get(str(current)) != reads[str(current)]
        print(json.dumps(dict(running=reports, status=dict(open_turns=busy, sending=0, queued=0))))
        sys.exit(0)
    if ('up' in a and a[-1] == 'bot') or a[-2:] == ['stop', 'bot'] or 'down' in a:
        # `down_fails` lists the requests whose `down` Compose refuses, with the bot still up.
        if 'down' in a and current in case.get('down_fails', []):
            print('Error response from daemon: network has active endpoints', file=sys.stderr)
            sys.exit(1)
        running[member] = 'up' in a
        # `ungrant_when` maps a request to `down`: the host changes the file
        # while the bot stops. It is `admin-delete` unless `grant_path` names one.
        when = case.get('ungrant_when', {}).get(str(current))
        if when == 'down' and 'down' in a:
            withdraw(project / 'admin-delete')
        if 'down' in a:
            case['stopped'] = True
        if current in case.get('revoke', []):
            (project / 'admin-access').unlink()
        if current in case.get('started_without_receipt', []) and running[member]:
            scenario.write_text(json.dumps(case))
            sys.exit(1)
    if 'exec' in a and 'session' in a:
        verb = a[a.index('rooms') + 2]
        if verb == 'join' and member == 'iris' and case.pop('fail_first_join', False):
            scenario.write_text(json.dumps(case))
            sys.exit(1)
        if verb == 'status':
            if 'member-session' not in a:
                print(json.dumps(case['owner']))
            elif member == 'bot-admin':
                print(json.dumps(case['admin']))
            else:
                # `swap_on_lookup` maps a request to a bot the host replaces while its rooms are read.
                if case.get('swap_on_lookup', {}).get(str(case.get('current'))) == member:
                    (project / 'project-id').write_text('b' * 32)
                rooms = [dict(kind='room', name='workshop', seat='seat-token'),
                         dict(kind='room', name='departed', seat=None),
                         dict(kind='direct', peer='private-peer')]
                print(json.dumps(dict(ok=True, workspace=dict(conversations=rooms))))
            sys.exit(0)
        if verb == 'tick':
            assert member == 'bot-admin'
            row = case['inbox'][0]
            if '--wait=0' in a:
                pending = [row] if row['id'] in case.get('queued', []) else []
                print(json.dumps(dict(ok=True, gap=None, pending=pending, more=False)))
                sys.exit(0)
            notice = row['event']['notice']
            if notice['text'] == 'confirm':
                notice['text'] += ' ' + case['code']
            # A phone capitalizes the first word and may capitalize the code.
            if notice['text'] == 'Confirm':
                notice['text'] += ' ' + case['code'].upper()
            print(json.dumps(dict(ok=True, gap=None, pending=[row])))
            sys.exit(0)
        if verb == 'dismiss':
            row = case['inbox'].pop(0)
            assert '--id=' + str(row['id']) in a
            case['current'] = row['id']
            rebind = case.get('rebind', {}).get(str(row['id']))
            if rebind:
                for marker in ('project-id', 'admin-delete'):
                    (project.parent / rebind / marker).write_text('b' * 32)
            # `on_dismiss` maps a request to files the host removes as it is read.
            for path in case.get('on_dismiss', {}).get(str(row['id']), []):
                (project.parent / path).unlink()
            # `copy_on_dismiss` maps a request to directories the host copies as it is read.
            for source, target in case.get('copy_on_dismiss', {}).get(str(row['id']), []):
                import shutil
                shutil.copytree(project.parent / source, project.parent / target)
            check = case.get('before_approval', {}).get(str(row['id']))
            if check:
                name, expected = check
                role = project.parent / name / 'instructions/role.md'
                assert (role.read_text() if role.exists() else None) == expected
            scenario.write_text(json.dumps(case))
            print(json.dumps(dict(ok=True, acknowledged=int(row['id'] not in case['dismissed']))))
            sys.exit(0)
        if verb == 'reply':
            assert member == 'bot-admin' and '--conversation=remote' in a
            text = next(x[7:] for x in a if x.startswith('--text='))
            if 'Send confirm ' in text:
                case['code'] = text.split('Send confirm ')[1].split()[0]
    scenario.write_text(json.dumps(case))
if os.environ.get('MEMBER_WAIT') and a[-2:] == ['120', 'member-session']:
    marker = pathlib.Path(os.environ['MEMBER_WAIT'])
    marker.touch()
    deadline = time.monotonic() + 8
    while marker.exists():
        if time.monotonic() >= deadline: sys.exit(9)
        time.sleep(0.01)
if os.environ.get('HANG_PROBE') or (os.environ.get('HANG_BUILD') and a[:1] == ['build']):
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    pathlib.Path(os.environ['DOCKER_PID']).write_text(str(os.getpid()))
    os.write(1, b'partial stdout before hang\\n')
    os.write(2, b'last stderr before hang\\n')
    os.close(1); os.close(2)
    time.sleep(60)
phase = os.environ.get('STREAM_PHASE')
if (phase == 'query' and a[:2] == ['version', '--format']) or (phase == 'action' and a == ['version']):
    # Exceed a pipe's capacity and omit newlines: forwarding must not depend
    # on line buffering or wait for the process to exit.
    os.write(1, (phase + '-stdout|').encode() * 8192)
    os.write(2, (phase + '-stderr').encode())
    release = pathlib.Path(os.environ['STREAM_RELEASE'])
    until = time.monotonic() + 10
    while not release.exists() and time.monotonic() < until: time.sleep(0.01)
    if not release.exists(): sys.exit(8)
if os.environ.get('FAIL_QUERY') and a[:2] == ['version', '--format']:
    os.write(1, b'query failure on stdout\\n')
    os.write(2, b'query failure on stderr\\n')
    sys.exit(9)
if os.environ.get('FAIL_INSPECT') and a[:2] == ['image', 'inspect'] and '--format' not in a:
    os.write(1, b'inspect failure on stdout\\n')
    os.write(2, b'inspect failure on stderr\\n')
    sys.exit(1)
if a[:2] == ['ps', '--all'] and 'label=org.glowcap.rooms.member=true' in a:
    print(os.environ.get('MEMBER_ROWS', ''))
    if 'label=com.docker.compose.oneoff=False' not in a and 'MEMBER_ONEOFF_ROW' in os.environ:
        print(os.environ['MEMBER_ONEOFF_ROW'])
if os.environ.get('EXISTING_VOLUME'):
    workspace = pathlib.Path(os.environ['DOCKER_LOG'] + '.workspace')
    services = {'a' * 64: 'session', 'b' * 64: 'directory'}
    custom = os.environ.get('CUSTOM_VOLUMES')
    if a[:1] == ['compose'] and a[-4:] == ['ps', '--all', '--no-trunc', '--quiet']:
        workspace.write_text(a[a.index('--project-directory') + 1])
        for identity in services: print(identity)
    if a[:3] == ['inspect', '--type', 'container']:
        for identity in a[5:]:
            service = services[identity]
            folder = '/other' if os.environ.get('OTHER_DEPLOYMENT') else workspace.read_text()
            labels = [service, 'glowcap-rooms', folder]
            name = 'custom-' + service if custom else 'glowcap-rooms-' + service + '-state'
            target = '/session-state' if service == 'session' else '/state'
            mounts = [dict(Type='volume', Destination=target, Source='/data', Name=name)]
            print(identity, json.dumps(labels), json.dumps(mounts), sep='\\t')
    if a[:2] == ['volume', 'inspect']:
        key = 'session-state' if 'session' in a[-1] else 'directory-state'
        project = 'other' if os.environ.get('FOREIGN_VOLUME') else 'glowcap-rooms'
        labels = {'com.docker.compose.project': project, 'com.docker.compose.volume': key}
        print(json.dumps([dict(Name=a[-1], Driver='local', Labels=labels, CreatedAt='2026-01-01')]))
    if a[:1] == ['ps'] and a[-1].startswith('volume=') and not os.environ.get('DETACHED_VOLUME'):
        print(('a' if 'session' in a[-1] else 'b') * 64)
elif a[:4] == ['ps', '--all', '--quiet', '--no-trunc']:
    print(os.environ.get('MEMBER_CONTAINER', ''))
image = 'sha256:' + 'a' * 64
if a[:2] == ['volume', 'ls'] and os.environ.get('EXISTING_VOLUME'):
    print('glowcap-rooms-session-state\\nglowcap-rooms-directory-state\\noperator-extra-volume')
    if os.environ.get('CUSTOM_VOLUMES'): print('custom-session\\ncustom-directory')
if a[:1] == ['compose'] and a[-3:] == ['config', '--format', 'json']:
    if '--project-name' in a and 'MEMBER_MODEL' in os.environ:
        print(os.environ['MEMBER_MODEL'])
        sys.exit(0)
    prefix = 'custom-' if os.environ.get('CUSTOM_VOLUMES') else 'glowcap-rooms-'
    names = ['session', 'directory'] if os.environ.get('CUSTOM_VOLUMES') else ['session-state', 'directory-state']
    model = {'services': {}, 'volumes': {}}
    for service, source, target, name in zip(['session', 'directory'], ['session-state', 'directory-state'], ['/session-state', '/state'], names):
        model['services'][service] = {'volumes': [{'type': 'volume', 'source': source, 'target': target}]}
        model['volumes'][source] = {'name': prefix + name, 'external': bool(os.environ.get('EXTERNAL_VOLUMES'))}
    if os.environ.get('PRIVATE_SETTING'):
        model['services']['session']['environment'] = {'PRIVATE_SETTING': os.environ['PRIVATE_SETTING']}
    if os.environ.get('BIND_VOLUME'): model['services']['session']['volumes'][0]['type'] = 'bind'
    if os.environ.get('SHARED_VOLUME'): model['volumes']['directory-state']['name'] = model['volumes']['session-state']['name']
    print(json.dumps(model))
if a[:2] == ['volume', 'rm'] and os.environ.get('FAIL_VOLUME') == a[-1]:
    sys.exit(9)
if a[:2] == ['build', '--tag']:
    assert a[2] == 'glowcap-rooms-member-bot' and (pathlib.Path(a[-1]) / 'Dockerfile').is_file(), a
    if os.environ.get('FAIL_AGENT_BUILD'): sys.exit(9)
elif a[:1] == ['build']:
    if os.environ.get('FAIL_BUILD'):
        os.write(1, b'build failure on stdout\\n')
        os.write(2, b'build failure on stderr\\n')
        sys.exit(9)
    root = pathlib.Path(a[-1])
    receipt = 'share/glowcap/installation.manifest'
    expected = {receipt}
    for row in (root / receipt).read_text().splitlines():
        digest, mode, name = row.split(' ', 2)
        expected.add(name)
        import hashlib
        assert hashlib.sha256((root / name).read_bytes()).hexdigest() == digest
    assert {p.relative_to(root).as_posix() for p in root.rglob('*') if p.is_file()} == expected
    assert a[a.index('--platform') + 1] in ('linux/amd64', 'linux/arm64')
    assert pathlib.Path(a[a.index('--file') + 1]).is_relative_to(root)
    pathlib.Path(a[a.index('--iidfile') + 1]).write_text(image + '\\n')
    pathlib.Path(os.environ['DOCKER_LOG'] + '.label').write_text(a[a.index('--label') + 1].split('=', 1)[1])
elif a[:2] == ['image', 'inspect'] and 'Labels' in ' '.join(a):
    label = pathlib.Path(os.environ['DOCKER_LOG'] + '.label')
    print(label.read_text() if label.exists() else '<no value>')
elif a[:2] == ['image', 'inspect']: print(image)
elif 'exec' in a and a[-5:] == ['apps', 'rooms', 'bot', 'status', '--dir=/bot-state']:
    if os.environ.get('MEMBER_BOT_STOPPED'):
        print('service "bot" is not running', file=sys.stderr)
        sys.exit(1)
    print(json.dumps({'running': True, 'status': {'unanswered': {'kind': 'sign-in'}}}))
elif 'exec' in a and 'member-session' in a:
    if 'join' in a and os.environ.get('MEMBER_CAPTP_FAILURE'):
        print(json.dumps({'error': {'class': 'captp', 'message': 'ocapn://fixture/s/private-route'}}))
        print('private-diagnostic', file=sys.stderr)
        sys.exit(9)
    if 'join' in a and os.environ.get('SLOW_MEMBER_JOIN'):
        rooms = [arg for arg in a if arg.startswith('--room=')]
        assert len(rooms) == 1
        time.sleep(0.06)
        if rooms[0] == os.environ.get('REFUSED_ROOM'):
            print(json.dumps({'ok': False, 'error': {'class': 'no-such-room'}}))
            sys.exit(9)
    if 'issue' in a:
        print(json.dumps({'ok': True, 'id': 'deployment-bot', 'link': 'ocapn://fixture/s/fixture-bearer'}))
        if os.environ.get('FAIL_MEMBER_ISSUE'):
            print('fixture-bearer', file=sys.stderr)
            sys.exit(9)
    else: print(json.dumps({'ok': True}))
elif 'exec' in a:
    # One distinct answer per operand, so a print that swaps or drops a read fails.
    page = '' if os.environ.get('ROOMS_FIXTURE_NO_PAGE') else 'https://glowcap.org/rooms/app/?server=http%3A%2F%2Flocalhost%3A8080%2F'
    answers = [('page', page), ('locator', 'ocapn://fixture-directory.tcp'), ('revision', 'fixture-browser-revision'),
               ('capabilities', 'ROOMS-OPERATOR ocapn://fixture-directory.tcp/s/operator'),
               ('--print-link', 'ocapn://127.0.0.1%3A9300.tcp/s/eA?captp-websocket=ws%3A%2F%2F127.0.0.1%3A9300%2Fcaptp&trace-publish=ws%3A%2F%2F127.0.0.1%3A9300%2Fpublish'),
               ('--file=/session-state/management.sturdyref', 'ocapn://management'),
               ('--file=/run/rooms-session/use.sturdyref', 'ocapn://fixture')]
    print(dict(answers)[a[-1]])
if a[:1] == ['compose'] and '--project-directory' in a:
    config = pathlib.Path(a[a.index('-f') + 1]).parent
    project = pathlib.Path(a[a.index('--project-directory') + 1])
    if '--project-name' in a:
        assert pathlib.Path(a[a.index('-f') + 1]).is_file()
        assert a[a.index('--project-name') + 1] == 'glowcap-member-' + project.name + '-' + (project / 'project-id').read_text()
    else: assert project == config
"""
    )
    docker.chmod(0o755)
    return fakebin
