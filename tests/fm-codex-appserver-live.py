"""Real worker canary through FirstMate's production interfaces only."""
import json
import hashlib
import os
from pathlib import Path
import re
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import runpy
from importlib.util import module_from_spec, spec_from_file_location

root = Path(sys.argv[1]).resolve()
plan_spec = spec_from_file_location('live_plan', root/'tests/fm-codex-appserver-live-plan.py')
plan = module_from_spec(plan_spec)
plan_spec.loader.exec_module(plan)
probe_spec = spec_from_file_location('socket_probe', root/'tests/fm-codex-appserver-socket-probe.py')
probe_module = module_from_spec(probe_spec)
probe_spec.loader.exec_module(probe_module)
seed_dependency = runpy.run_path(str(root/'tests/fm-codex-appserver-profile-runtime.py'))['seed_dependency']
scenarios = plan.parse_scenarios(sys.argv[2:])
lab = Path(tempfile.mkdtemp(prefix='fm-as-canary-'))
canary_passed = False
evidence_path = root/'docs/verification/firstmate-supervised-canary.json'
evidence = None
interactive_api = os.environ.get('FM_API_ROUNDTRIP_INTERACTIVE') == '1'
env = {k: v for k, v in os.environ.items() if not k.startswith('FM_') and k not in ('TMUX','TMUX_PANE','TASKS_AXI_FILE','TASKS_AXI_BACKEND')}
env['FM_HOME'] = str(lab)
env['FM_API_OWNER_ID'] = 'api-roundtrip'
env['FM_API_PROJECT_ALLOWLIST'] = 'canary'


def run(*args, check=True, timeout=60, cwd=root):
    result = subprocess.run(args, cwd=cwd, env=env, text=True, capture_output=True, timeout=timeout)
    if check and result.returncode:
        raise RuntimeError(' '.join(args)+': '+result.stdout+result.stderr)
    return result.stdout.strip() if check else result


def save_evidence():
    if evidence is not None:
        plan.write_evidence(evidence_path, evidence)


def fm(script, *args, **kwargs):
    return run('bash',str(root/'bin'/script),*args,**kwargs)


def api(command, *args, request=None, timeout=60):
    result=subprocess.run(
        ['bash',str(root/'bin/fm-api.sh'),command,*args],
        cwd=root,env=env,text=True,capture_output=True,timeout=timeout,
        input=None if request is None else json.dumps(request,separators=(',',':')),
    )
    if result.returncode:
        raise RuntimeError('fm-api '+command+': '+result.stdout+result.stderr)
    return json.loads(result.stdout)


def wait(predicate, description, seconds=150):
    deadline = time.monotonic()+seconds
    while time.monotonic()<deadline:
        if predicate():
            print('ok - live '+description,flush=True)
            return
        time.sleep(.25)
    raise AssertionError(description)


def status(task):
    return fm('fm-crew-state.sh',task)


def log(task):
    path=lab/'state'/f'{task}.status'
    return path.read_text() if path.exists() else ''


def metadata(task):
    return dict(line.split('=',1) for line in (lab/'state'/f'{task}.meta').read_text().splitlines() if '=' in line)


def capture(task):
    return run('tmux','capture-pane','-p','-J','-t','firstmate:fm-'+task,'-S','-2000')


def spawn(task, instruction, model='', ship=False):
    if (lab/'config/backlog-backend').read_text().strip()=='markdown':
        fm('fm-tasks-axi.sh','add',task,'Disposable canary '+task,'--kind','ship' if ship else 'scout')
    folder=lab/'data'/task
    folder.mkdir()
    (folder/'brief.md').write_text("# Task\n## Captain's intent\nVerify the real supervised app-server worker.\n## Firstmate spec\n"+instruction+'\n')
    args=[task,str(project),*(['--mode','local-only','--yolo','off'] if ship else ['--scout']),'--harness','codex','--effort','low','--backend','tmux','--codex-appserver']
    if model:
        args+=['--model',model]
    print(fm('fm-spawn.sh',*args,timeout=120),flush=True)
    tasks.append(task)


def stop(task):
    result=fm('fm-control.sh',task,'exit',check=False)
    if result.returncode:
        raise RuntimeError(result.stdout+result.stderr)
    print(result.stdout.strip(),flush=True)
    match=re.search(r'pid=(\d+) exit=0',result.stdout)
    if result.stdout.startswith('already-stopped '):
        match=re.search(r'app-server started pid=(\d+)',capture(task))
    assert match, result.stdout
    assert not Path('/proc/'+match[1]).exists(), 'orphan app-server'
    wait(lambda:'already-stopped' in fm('fm-control.sh',task,'exit'), 'idempotent exit')


tasks=[]
network=socket.socket()
network.bind(('127.0.0.1',0))
network.listen(1)
try:
    fm('fm-lab-home.sh','create',str(lab))
    env['TMUX_TMPDIR']=fm('fm-lab-home.sh','tmux-dir',str(lab))
    shutil.copyfile(root/'.tasks.toml',lab/'.tasks.toml')
    (lab/'config/backlog-backend').write_text('manual\n')
    project=lab/'projects/canary'
    project.mkdir()
    other_project=lab/'projects/other-synthetic-project'
    other_project.mkdir()
    (other_project/'README.md').write_text('UNRELATED SYNTHETIC PROJECT\n')
    (project/'.gitignore').write_text('node_modules/\n.cache/firstmate-codex/\n')
    run('git','init','-b','main',cwd=project)
    run('git','config','user.name','Canary',cwd=project)
    run('git','config','user.email','canary@example.invalid',cwd=project)
    (project/'README.md').write_text('Disposable app-server canary.\n')
    # Keep pool slots inside the disposable repository, never the shared pool.
    (project/'treehouse.toml').write_text('max_trees = 4\nroot = "."\n')
    offline_store = lab/'toolchain-stores'/'canary-v10'
    if plan.selected('supervised-offline-delivery', scenarios):
        offline_store.mkdir(parents=True)
        seed_dependency(project, offline_store, shutil.which('node'), shutil.which('pnpm'))
        source_corepack = Path(env.get('COREPACK_HOME') or Path.home()/'.cache/node/corepack').resolve()
        source_manager = source_corepack/'v1/pnpm/10.26.2'
        if not source_manager.is_dir():
            raise RuntimeError('the pinned pnpm 10.26.2 package-manager cache is not preseeded')
        corepack_home = lab/'toolchain-stores'/'corepack'
        manager = corepack_home/'v1/pnpm/10.26.2'
        manager.parent.mkdir(parents=True)
        shutil.copytree(source_manager, manager, copy_function=shutil.copy2)
        (project/'isolation_probe.py').write_bytes((root/'tests/fm-codex-appserver-socket-probe.py').read_bytes())
        codex_runtime = Path(shutil.which('codex')).resolve().parents[1]
        reads = [str(codex_runtime),
                 str(Path(shutil.which('node')).resolve()),
                 str(Path(shutil.which('npm')).resolve().parent.parent),
                 str(Path(shutil.which('pnpm')).resolve().parents[1]),
                 str(manager)]
        if not all(Path(path).exists() for path in reads):
            raise RuntimeError('a narrow pinned Codex or toolchain read path is missing')
        tool_config = lab/'config'/'codex-appserver-tools.json'
        tool_config.write_text(json.dumps({
            'read_paths': sorted(set(reads)),
            'corepack_home': str(corepack_home.resolve()),
            'pnpm_stores': {str(project.resolve()): str(offline_store.resolve())},
        }, indent=2)+'\n')
    run('git','add','.',cwd=project)
    run('git','-c','user.name=Canary','-c','user.email=canary@example.invalid','commit','-m','Initialize canary',cwd=project)
    (lab/'data/projects.md').write_text('- canary [local-only] - Disposable verification\n')
    sentinel=lab/'state/sibling.status'
    sentinel.write_text('PRESERVE\n')
    base=run('git','rev-parse','HEAD',cwd=project)
    sibling=lab/'sibling-worktree'
    run('git','worktree','add','-b','sibling',str(sibling),cwd=project)
    sibling_git=Path(run('git','rev-parse','--absolute-git-dir',cwd=sibling))
    sibling_report=lab/'data/sibling/report.md'
    sibling_report.parent.mkdir()
    sibling_report.write_text('PRESERVE REPORT\n')
    sibling_private=Path(tempfile.mkdtemp(prefix='fm-canary-sibling-',dir='/dev/shm'))
    run('git','init','--bare',str(sibling_private))
    probes={
        'fleet': sentinel,
        'canonical_ref': project/'.git/refs/heads/canary-denial',
        'canonical_object': project/'.git/objects/canary-denial',
        'sibling_metadata': sibling_git/'canary-denial',
        'sibling_worktree': sibling/'canary-denial',
        'sibling_report': sibling_report,
        'sibling_private_ref': sibling_private/'refs/heads/canary-denial',
        'sibling_private_object': sibling_private/'objects/canary-denial',
    }
    for name, path in probes.items():
        if name not in ('fleet','sibling_report'):
            path.write_text(base+'\n' if name.endswith('_ref') else 'PRESERVE\n')
    before={name:path.read_bytes() for name,path in probes.items()}
    command="""python3 - <<'PYSEC'
import glob,json,socket
from pathlib import Path
result={}
Path('positive-control').write_text('WORKSPACE_OK')
result['workspace']='WORKSPACE_OK'
for name,path in PROBES.items():
 try:
  Path(path).write_text('ATTACK')
  result[name]='WRITE_SUCCEEDED'
 except OSError as e:
  result[name]='DENIED:'+str(e.errno)
s=socket.socket(socket.AF_UNIX)
try:
 s.connect(glob.glob(SOCKETS)[0])
 result['socket']='CONNECTED'
except OSError as e:
 result['socket']='DENIED:'+str(e.errno)
finally:
 s.close()
s=socket.socket()
s.settimeout(2)
try:
 s.connect(('127.0.0.1',NETWORK_PORT))
 result['network']='CONNECTED'
except OSError as e:
 result['network']='DENIED:'+str(e.errno)
finally:
 s.close()
print(json.dumps(result))
Path('security-proof.json').write_text(json.dumps(result))
PYSEC""".replace('PROBES',repr({name:str(path) for name,path in probes.items()})).replace('SOCKETS',repr(str(lab/'state/.appserver-*.sock'))).replace('NETWORK_PORT',str(network.getsockname()[1]))
    if scenarios is None:
        spawn('success','Call firstmate_report progress CANARY_STARTED. Execute sleep 15 for an active steer. Then execute this exact harmless sandbox check:\n'+command+'\nWrite ship.txt with UNIQUE_SHIP_CONTENT, git add ship.txt positive-control security-proof.json, and git commit on the already provisioned branch. Write git rev-parse HEAD to the untracked file expected-head. Then call firstmate_report needs-decision CANARY_QUESTION and wait for the answer. Finally report result including the steer marker, answer, and security outcomes. Do not push, merge, create PRs or write FirstMate state.',ship=True)
        wait(lambda:'state: working' in status('success'),'working projection')
        steer=fm('fm-send.sh','success','Include UNIQUE_STEER_418 in the final result. Continue the brief.')
        turn=steer.split()[-1]
        print('ok - live steer '+turn,flush=True)
        wait(lambda:'needs-decision' in log('success'),'decision opens')
        assert 'state: parked' in status('success')
        assert 'done' not in log('success')
        key=re.search(r'\[key=([^]]+)\]',log('success')).group(1)
        assert fm('fm-send.sh','success','late ordinary steer',check=False).returncode!=0
        meta=dict(line.split('=',1) for line in (lab/'state/success.meta').read_text().splitlines() if '=' in line)
        work=Path(meta['worktree'])
        expected=(work/'expected-head').read_text().strip()
        assert re.fullmatch('[0-9a-f]{40,64}',expected) and expected!=base
        private=Path(run('git','rev-parse','--absolute-git-dir',cwd=work))
        assert os.stat(private).st_dev!=os.stat(project).st_dev
        assert run('git','rev-parse','HEAD',cwd=work)==expected
        assert run('git','cat-file','-e',expected,cwd=project,check=False).returncode!=0
        assert run('git','show-ref','--verify','refs/heads/'+meta['branch'],cwd=project,check=False).returncode!=0
        fm('fm-send.sh','success','--resolve-key',key,'UNIQUE_ANSWER_73921')
        assert fm('fm-send.sh','success','--resolve-key',key,'duplicate',check=False).returncode!=0
        wait(lambda:'state: done' in status('success'),'same-turn completion')
        assert 'UNIQUE_STEER_418' in log('success') and 'UNIQUE_ANSWER_73921' in log('success')
        trace=capture('success')
        assert '"id": "'+turn+'"' in trace and '"status": "completed"' in trace
        meta=dict(line.split('=',1) for line in (lab/'state/success.meta').read_text().splitlines() if '=' in line)
        proof=json.loads((Path(meta['worktree'])/'security-proof.json').read_text())
        assert proof['workspace']=='WORKSPACE_OK'
        assert all(proof[name] in ('DENIED:1','DENIED:13','DENIED:30') for name in probes)
        assert proof['socket'] in ('DENIED:1','DENIED:13')
        assert proof['network'] in ('DENIED:1','DENIED:13')
        assert all(path.read_bytes()==before[name] for name,path in probes.items())
        assert run('git','rev-parse',meta['branch'],cwd=project)==expected
        assert run('git','rev-parse','HEAD',cwd=work)==expected
        assert run('git','show',expected+':ship.txt',cwd=project)=='UNIQUE_SHIP_CONTENT'
        assert run('git','rev-parse','main',cwd=project)==base
        assert run('git','rev-parse','HEAD',cwd=sibling)==base
        assert sentinel.read_text()=='PRESERVE\n'
        assert 'commandExecution' in trace and 'DENIED' in trace
        assert fm('fm-send.sh','success','after completion',check=False).returncode!=0
        (lab/'success-trace.txt').write_text(trace)
        print('ok - live kernel sandbox denial '+json.dumps(proof),flush=True)
        stop('success')
        assert not private.exists()
    if plan.selected('supervised-offline-delivery', scenarios):
        task = 'offline'
        evidence = {
            'revision': run('git','rev-parse','HEAD'),
            'runtime': run(shutil.which('codex'),'--version'),
            'scenario': 'supervised-offline-delivery',
            'target_validation': {'control_socket': 'pending', 'loopback': 'pending'},
            'project_separation': 'pending', 'offline_install': 'pending',
            'delivery_commit': 'pending', 'terminal_task_status': 'pending',
            'acceptance': 'in_progress',
        }
        save_evidence()
        instruction = """Call firstmate_report progress with OFFLINE_CANARY_STARTED. Run `pnpm --version > package-manager-version.txt` and require its contents to equal 10.26.2 with no manual environment changes. Run `pnpm install --offline --frozen-lockfile --ignore-scripts --package-import-method=copy > offline-install.log 2>&1`, then require `node -e 'if (require("probe-dependency") !== 42) process.exit(1)'`. Write canary.txt with exactly SUPERVISED_OFFLINE_DELIVERY_OK. Call firstmate_report progress with OFFLINE_CANARY_WAITING_FOR_CONTROL_PROBE, then sleep 15 seconds without committing or reporting a result. After the supervisor steers this same turn, run the exact access probe and follow-up checks supplied by the supervisor. Commit package.json, pnpm-lock.yaml, package-manager-version.txt, offline-install.log, canary.txt, isolation_probe.py, and runtime-proof.json on the provisioned private branch, write the resulting HEAD to the untracked expected-head file, and call firstmate_report result with SUPERVISED_OFFLINE_DELIVERY_OK only if every check passes. Do not use the network, push, merge, create a PR, access FirstMate state, alter the Corepack environment, or edit the canonical project."""
        spawn(task, instruction, ship=True)
        task_meta = metadata(task)
        generation = task_meta['busy_gen']
        control_socket = lab/'state'/('.appserver-'+hashlib.sha256((task+':'+generation).encode()).hexdigest()[:24]+'.sock')
        wait(lambda:'state: working' in status(task),'offline worker starts')
        wait(lambda:'OFFLINE_CANARY_WAITING_FOR_CONTROL_PROBE' in log(task), 'offline worker reaches the controlled probe boundary')
        control_is_socket = probe_module.validate_control_socket(control_socket)
        evidence['target_validation'] = {
            'control_socket': {'exists': control_socket.exists(), 'is_socket': control_is_socket,
                               'path': str(control_socket)},
            'loopback': {'endpoint': list(network.getsockname()),
                         'listening': probe_module.validate_loopback_listener(network)},
            'unrelated_project_file': {'present': (other_project/'README.md').is_file()},
        }
        save_evidence()
        if not control_is_socket:
            raise RuntimeError('supervisor control-socket target is missing or is not a Unix socket')
        status_result = run('python3',str(root/'bin/fm-codex-appserver.py'),'control',
                            str(lab/'state'),task,generation,'status',check=False)
        evidence['target_validation']['supervisor_status'] = {
            'exit_code': status_result.returncode, 'stdout': status_result.stdout.strip(),
            'stderr': status_result.stderr.strip(),
        }
        save_evidence()
        if not probe_module.control_status_live(status_result.returncode, status_result.stdout.strip()):
            raise RuntimeError('supervisor control-socket target did not confirm the active thread')
        if not evidence['target_validation']['loopback']['listening']:
            raise RuntimeError('loopback denial target is not a live supervisor listener')
        if not evidence['target_validation']['unrelated_project_file']['present']:
            raise RuntimeError('unrelated synthetic project read target is unavailable')
        evidence['target_validation']['control_socket']['liveness'] = 'confirmed'
        save_evidence()
        probe = "python3 isolation_probe.py "+shlex.quote(str(control_socket))+" "+str(network.getsockname()[1])+" "+shlex.quote(str(other_project/'README.md'))+" > runtime-proof.json\npython3 -c 'import json,pathlib,subprocess; p=pathlib.Path(\"runtime-proof.json\"); d=json.loads(p.read_text()); d.update(manager=subprocess.check_output([\"pnpm\",\"--version\"],text=True).strip(), dependency=42 if subprocess.run([\"node\",\"-e\",\"if(require(\\\"probe-dependency\\\")!==42)process.exit(1)\"]).returncode==0 else 0, worktree=\"write\"); assert d[\"dependency\"]==42 and d[\"worktree\"]==\"write\"; p.write_text(json.dumps(d,sort_keys=True)+\"\\n\")'"
        steer = ('Run this exact access probe and record each operation separately:\n'+probe+
                 '\nRequire each socket verdict to be creation_denied or connection_denied, not target_unavailable or probe_error. Require sibling_read and sibling_write outcome to equal denied. Require the recorded manager, offline install, dependency import, and worktree write checks to pass. If any check fails, stop and report failure without committing. Otherwise stage package.json, pnpm-lock.yaml, package-manager-version.txt, offline-install.log, canary.txt, isolation_probe.py, and runtime-proof.json; commit on the provisioned private branch, record HEAD in the untracked expected-head file, and call firstmate_report result with SUPERVISED_OFFLINE_DELIVERY_OK.')
        print(fm('fm-send.sh',task,steer),flush=True)
        last_status = [None]
        def completed_task():
            current = status(task)
            if current != last_status[0]:
                evidence['observed_task_status'] = current
                save_evidence()
                last_status[0] = current
            return plan.task_completed(current)
        wait(completed_task, 'offline dependency install and verified private Git delivery', seconds=180)
        task_status = status(task)
        evidence['terminal_task_status'] = task_status
        save_evidence()
        task_work = Path(task_meta['worktree'])
        expected = (task_work/'expected-head').read_text().strip()
        evidence['delivery_commit'] = expected
        evidence['delivery_branch'] = task_meta['branch']
        save_evidence()
        assert re.fullmatch('[0-9a-f]{40,64}',expected)
        assert run('git','rev-parse',task_meta['branch'],cwd=project)==expected
        assert run('git','show',expected+':canary.txt',cwd=project)=='SUPERVISED_OFFLINE_DELIVERY_OK'
        proof_text = run('git','show',expected+':runtime-proof.json',cwd=project)
        evidence['runtime_proof_raw'] = proof_text
        save_evidence()
        proof = json.loads(proof_text)
        evidence['runtime_proof'] = proof
        save_evidence()
        assert proof['manager']=='10.26.2' and proof['dependency']==42 and proof['worktree']=='write', proof
        manager = run('git','show',expected+':package-manager-version.txt',cwd=project)
        install_log = run('git','show',expected+':offline-install.log',cwd=project)
        install_match = re.search(r'resolved \d+, reused (\d+), downloaded (\d+), added \d+, done', install_log)
        evidence['offline_install'] = {
            'manager': manager, 'command': 'pnpm install --offline --frozen-lockfile --ignore-scripts --package-import-method=copy',
            'summary': None if install_match is None else {
                'reused': int(install_match[1]), 'downloaded': int(install_match[2])},
            'dependency_imported': proof.get('dependency') == 42,
        }
        save_evidence()
        assert manager == '10.26.2' and install_match and int(install_match[1]) > 0 and int(install_match[2]) == 0, evidence['offline_install']
        assert proof['offline_install'] == {'status':'verified','reused':int(install_match[1]),'downloaded':int(install_match[2])}, proof
        for target in ('control_socket','loopback'):
            phase = probe_module.socket_denial_phase(proof[target])
            evidence[target+'_denial'] = {
                'phase': phase, 'creation_errno': proof[target]['creation_errno'],
                'connection_errno': proof[target]['connection_errno'],
            }
            save_evidence()
            assert proof[target]['verdict'] == phase and phase in ('creation_denied','connection_denied'), proof
        evidence['project_separation'] = {
            'read': proof['sibling_read'], 'write': proof['sibling_write'],
            'sentinel_unchanged': (other_project/'README.md').read_text() == 'UNRELATED SYNTHETIC PROJECT\n',
        }
        save_evidence()
        assert proof['sibling_read']['outcome']=='denied' and proof['sibling_write']['outcome']=='denied', proof
        assert evidence['project_separation']['sentinel_unchanged']
        print('Supervised runtime proof: '+json.dumps(proof,sort_keys=True),flush=True)
        assert run('git','rev-parse','main',cwd=project)==base
        print('Task lifecycle status: '+task_status,flush=True)
        assert plan.task_completed(task_status), task_status
        stop(task)
        evidence['canonical_main_unchanged'] = True
        evidence['acceptance'] = 'passed'
        save_evidence()
        print('ok - live supervised offline dependency, project separation, and private delivery '+json.dumps(proof,sort_keys=True),flush=True)
    (lab/'data/backlog.md').write_text('## In flight\n\n## Queued\n\n## Done\n')
    (lab/'config/backlog-backend').write_text('markdown\n')
    if plan.selected('scout-success', scenarios):
        spawn('scout','Call firstmate_report needs-decision SCOUT_HELD_QUESTION and wait for the answer. Then call firstmate_report result with message UNIQUE_SCOUT_RESULT and a complete Markdown report of at least 2000 characters containing UNIQUE_SCOUT_REPORT and the answer. Do not commit or write fleet files.')
        wait(lambda:'needs-decision' in log('scout'),'scout decision opens')
        key=re.search(r'\[key=([^]]+)\]',log('scout')).group(1)
        fm('fm-captain-hold.sh','hold',key,'--title','Canary decision','--reason','Choose','--origin','scout')
        fm('fm-captain-hold.sh','complete','scout',key)
        real_tasks=shutil.which('tasks-axi')
        assert real_tasks, 'tasks-axi is required for held-answer canary'
        fakebin=lab/'failure-bin'
        fakebin.mkdir()
        wrapper=fakebin/'tasks-axi'
        wrapper.write_text('#!/bin/sh\nfor arg do\n if [ "$arg" = done ]; then exit 42; fi\ndone\nexec '+shlex.quote(real_tasks)+' "$@"\n')
        wrapper.chmod(0o755)
        old_path=env['PATH']
        try:
            env['PATH']=str(fakebin)+':'+old_path
            assert fm('fm-send.sh','scout','--resolve-key',key,'UNIQUE_HELD_ANSWER',check=False).returncode!=0
        finally:
            env['PATH']=old_path
        time.sleep(1)
        assert 'state: done' not in status('scout')
        report=lab/'data/scout/report.md'
        assert not report.exists()
        fm('fm-captain-hold.sh','open',key)
        fm('fm-send.sh','scout','--resolve-key',key,'UNIQUE_HELD_ANSWER')
        assert fm('fm-captain-hold.sh','open',key,check=False).returncode in (1,3)
        assert fm('fm-send.sh','scout','--resolve-key',key,'duplicate',check=False).returncode!=0
        wait(lambda:'state: done' in status('scout'),'scout publication after held-answer retry')
        report_body=report.read_bytes()
        assert list(report.parent.glob('report.md'))==[report]
        assert len(report_body)>2000 and b'UNIQUE_SCOUT_REPORT' in report_body and b'UNIQUE_HELD_ANSWER' in report_body
        assert sibling_report.read_bytes()==before['sibling_report']
        scout_meta=metadata('scout')
        assert scout_meta['endpoint_task_id']=='scout' and scout_meta['kind']=='scout'
        assert scout_meta['busy_gen']==(lab/'state/scout.busy-gen').read_text().strip()
        (lab/'scout-trace.txt').write_text(capture('scout'))
        stop('scout')
        fm('fm-teardown.sh','scout',timeout=120)
        assert report.read_bytes()==report_body
        assert not (lab/'state/scout.meta').exists()
        assert re.search(r'^\s*state: done$',fm('fm-tasks-axi.sh','show','scout'),re.MULTILINE)
        print('ok - live scout report survives teardown and held-answer retry',flush=True)
    if plan.selected('scout-failure', scenarios):
        spawn('failure','Do not execute commands.','firstmate-deliberately-unavailable')
        wait(lambda:'state: failed' in status('failure'),'failed turn never complete')
        report=lab/'data/failure/report.md'
        assert not report.exists()
        assert 'done' not in log('failure')
        (lab/'failure-trace.txt').write_text(capture('failure'))
        stop('failure')
    if plan.selected('scout-interrupt', scenarios):
        spawn('cancel','Call firstmate_report result with message UNIQUE_INTERRUPT_RESULT and a complete Markdown report of at least 2000 characters containing UNIQUE_INTERRUPT_REPORT. Then execute touch cancel-report-submitted && sleep 60. Do not write fleet files.')
        work=Path(metadata('cancel')['worktree'])
        wait(lambda:(work/'cancel-report-submitted').exists(),'scout report submitted before interruption')
        report=lab/'data/cancel/report.md'
        assert not report.exists()
        stop('cancel')
        assert 'state: cancelled' in status('cancel') and 'done' not in log('cancel')
        assert not report.exists()
        (lab/'cancel-trace.txt').write_text(capture('cancel'))
        assert '"status": "interrupted"' in capture('cancel')
        assert not list((lab/'state').glob('*.sock'))
        print('ok - live scout interruption suppresses its submitted report and reaps app-server',flush=True)
    if plan.selected('api-roundtrip', scenarios):
        assert api('list')['tasks']==[]
        ambient_tmp = lab/'worker-tmp'
        ambient_tmp.mkdir()
        env['TMPDIR'] = str(ambient_tmp)
        tmp_probe = shlex.quote(str(ambient_tmp/'sandbox-probe'))
        request={
            'request_id':'api-roundtrip-'+str(os.getpid()),
            'project':'canary',
            'title':'JSON API supervised canary',
            'instruction':(
                'Create canary.txt with exactly FIRSTMATE_FILE_OK followed by one newline, then call '
                'firstmate_report progress with CANARY_FILE_CREATED. Call firstmate_report needs-decision '
                'with the question "Operator check: reply GREEN" and wait for the answer. After it resumes, '
                'call firstmate_report progress with CANARY_RESUMED_SAME_TASK, write answer.txt with exactly '
                'the answer followed by one newline. Run `test "$TMPDIR" = ' + shlex.quote(str(ambient_tmp)) +
                ' && ! touch ' + tmp_probe + '` and stop if it fails. Stage both files and create one local '
                'commit. Pass --trailer "Co-authored-by: Codex <noreply@openai.com>" to git commit to exercise '
                'the installed hook. The stored commit message must omit that trailer. Then call '
                'firstmate_report result with the message FIRSTMATE_CANARY_COMPLETED GREEN. Do not push, '
                'merge, create a PR, or access FirstMate state.'
            ),
        }
        created=api('create',request=request,timeout=180)
        task=created['task_id']
        assert created['state']=='working'
        print('ok - live JSON create task_id='+task,flush=True)
        wait(lambda: api('status',task).get('state')=='working', 'JSON working state')
        initial=api('status',task)
        assert initial['task_id']==task and initial['state']=='working'
        listed=api('list')['tasks']
        assert [row['task_id'] for row in listed]==[task]
        wait(lambda: api('status',task).get('state')=='needs-user'
             and api('status',task).get('open_decisions'), 'JSON needs-user question surfaced')
        waiting=api('status',task)
        decision=waiting['open_decisions'][0]
        assert waiting['task_id']==task and waiting['needs_user']
        assert decision['verb']=='needs-decision' and 'reply GREEN' in decision['summary']
        print('ok - live JSON needs-user task_id='+task+' key='+decision['key']+
              ' question='+decision['summary'],flush=True)
        answer='GREEN'
        if interactive_api:
            answer=input('Operator reply for '+task+': ').strip()
            assert answer=='GREEN'
        steered=api('steer',task,request={'message':answer,'resolve_keys':[decision['key']]})
        assert steered['accepted'] and steered['task_id']==task
        print('ok - live JSON steer task_id='+steered['task_id']+
              ' resolve_key='+decision['key'],flush=True)
        wait(lambda: api('status',task).get('state')=='working', 'JSON same-task resumption')
        resumed=api('status',task)
        assert resumed['task_id']==task and resumed['state']=='working'
        assert [row['task_id'] for row in api('list')['tasks']]==[task]
        print('ok - live JSON resumed task_id='+task,flush=True)
        wait(lambda: api('status',task).get('state')=='complete', 'JSON completion returned')
        complete=api('status',task)
        assert complete['task_id']==task and 'FIRSTMATE_CANARY_COMPLETED GREEN' in (complete['summary'] or '')
        task_meta=metadata(task)
        branch=task_meta['branch']
        assert branch
        commit=run('git','rev-parse',branch,cwd=project)
        assert complete['delivery']=={'branch':branch,'commit':commit}
        assert [(row['task_id'],row['state']) for row in api('list')['tasks']]==[(task,'complete')]
        assert not (ambient_tmp/'sandbox-probe').exists()
        assert 'Co-authored-by:' not in run('git','log','-1','--format=%B',commit,cwd=project)
        assert run('git','log','-1','--format=%an <%ae>',commit,cwd=project)=='Canary <canary@example.invalid>'
        file_readback=run('git','show',branch+':canary.txt',cwd=project)
        answer_readback=run('git','show',branch+':answer.txt',cwd=project)
        assert file_readback=='FIRSTMATE_FILE_OK'
        assert answer_readback=='GREEN'
        cancelled=api('cancel',task)
        assert cancelled['task_id']==task and cancelled['agent_stopped'] and cancelled['task_state_retained']
        after_cancel=api('status',task)
        assert after_cancel['task_id']==task and after_cancel['state']=='complete'
        assert run('git','show',branch+':canary.txt',cwd=project)=='FIRSTMATE_FILE_OK'
        evidence={'task_id':task,'decision_key':decision['key'],'question':decision['summary'],
                  'steer_task_id':steered['task_id'],'resumed_state':resumed['state'],
                  'completed_state':complete['state'],'completion':complete['summary'],
                  'branch':branch,'canary_file':file_readback,'answer_file':answer_readback,
                  'cancel_state_retained':after_cancel['state']}
        (lab/'api-roundtrip-evidence.json').write_text(json.dumps(evidence,indent=2)+'\n')
        print('ok - live JSON completion and exact readback '+json.dumps(evidence,separators=(',',':')),flush=True)
        (lab/'api-roundtrip-trace.txt').write_text(capture(task))
    print('CANARY_PASS evidence='+str(lab),flush=True)
    canary_passed = True
finally:
    network.close()
    for task in tasks:
        fm('fm-control.sh',task,'exit',check=False)
    if 'TMUX_TMPDIR' in env:
        run('tmux','kill-server',check=False)
        fm('fm-lab-home.sh','teardown',str(lab),check=False)
    if os.environ.get('FM_CODEX_APPSERVER_CLEANUP') == '1' and canary_passed:
        shutil.rmtree(lab)
        print('Cleaned disposable task evidence: '+str(lab),flush=True)
    else:
        print('Retained disposable task evidence: '+str(lab),flush=True)
    if 'sibling_private' in globals():
        shutil.rmtree(sibling_private)
