// Boundary tests for skills/rex-architect/scripts/workers.sh against a live Rex server.
// Workers run test/fixtures/fake-agent.py, which reports OSC 7501 like Claude Code and
// Codex do (statuses observed in Rex 2026-12: idle at start, working, done, blocked with
// kind and msg, idle after Escape; Codex reports working while it starts).
// The tests open their tabs in a throwaway Rex session and skip outside Rex.
import { after, before, describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const WORKERS = resolve('skills/rex-architect/scripts/workers.sh');
const FAKE = resolve('test/fixtures/fake-agent.py');
const inRex = Boolean(process.env.REX_BLOCK);

let session;
let architect;

const rex = (...args) => spawnSync('rex', args, { encoding: 'utf8' });

function setup(extra = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'rex-workers-'));
  const env = {
    ...process.env,
    REX_BLOCK: architect,
    REX_ARCHITECT_DIR: dir,
    REX_ARCHITECT_POLL: '0.2',
    REX_ARCHITECT_READY_TIMEOUT: '5',
    REX_ARCHITECT_SEND_TIMEOUT: '3',
    REX_ARCHITECT_START_GRACE: '3',
    ...extra,
  };
  const run = (...args) => {
    const r = spawnSync(WORKERS, args, { env, encoding: 'utf8', timeout: 60_000 });
    return { code: r.status, out: r.stdout + r.stderr };
  };
  const background = (...args) => {
    const child = spawn(WORKERS, args, { env });
    let out = '';
    child.stdout.on('data', (d) => (out += d));
    child.stderr.on('data', (d) => (out += d));
    const done = new Promise((ok) => child.on('exit', (code) => ok({ code, out })));
    return { child, done };
  };
  const start = (name, message, mode = 'idle') => run('start', name, tmpdir(), message, '--', FAKE, mode);
  const block = (name) => JSON.parse(readFileSync(join(dir, `${name}.json`), 'utf8')).block;
  const state = (name) => status(block(name));
  return { dir, run, background, start, block, state };
}

// A full block ID names its own session; without -s, rex looks only in the caller's.
const status = (b) => JSON.parse(rex('block', 'call', '-s', b, '-b', b, 'program_status').stdout).records[0]?.state;
const press = (b, key) => rex('send-key', '-s', b, '-b', b, key);

const reports = (out) => out.match(/^== .*$/gm) ?? [];
const sleep = (ms) => new Promise((ok) => setTimeout(ok, ms));
async function until(check, what, ms = 5000) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (check()) return;
    await sleep(100);
  }
  assert.fail(`timed out waiting for ${what}`);
}

describe('rex-architect workers.sh', { skip: !inRex && 'needs a Rex terminal' }, () => {
  before(() => {
    const created = JSON.parse(rex('new', 'rex-workers-test', '--json').stdout);
    session = created.session_id;
    architect = created.initial_windows[0].block_ids[0];
  });
  after(() => rex('kill', session));

  test('start delivers the first message, and its stop is reported once', () => {
    const w = setup();
    assert.equal(w.start('w1', 'hello').code, 0);
    const first = w.run('wait', '--once', '5');
    assert.deepEqual(reports(first.out), ['== w1: done']);
    assert.match(first.out, /REPLY: hello/);
    const second = w.run('wait', '--once', '5');
    assert.deepEqual(reports(second.out), []);
    assert.match(second.out, /No worker is working/);
  });

  test('agent arguments that look like options reach the agent', () => {
    const w = setup();
    assert.equal(w.run('start', 'w1', tmpdir(), 'hello', '--', FAKE, '--model', 'haiku', '-x').code, 0);
    assert.match(w.run('read', 'w1').out, /ARGS: --model haiku -x/);
  });

  test('read returns the last lines, pages or bytes of the screen, status bars included', () => {
    const w = setup();
    w.start('w1', 'print 300');
    w.run('wait', '--once', '5');
    assert.deepEqual(w.run('read', 'w1', '--lines', '3').out.trimEnd().split('\n'), ['LINE 299', 'LINE 300', '────────────']);

    const chars = w.run('read', 'w1', '--chars', '40').out.trimEnd().split('\n');
    assert.equal(chars.at(-1), '────────────');
    assert.ok(chars.slice(0, -1).every((l) => /^LINE \d+$/.test(l)), `whole lines only: ${chars}`);

    const rows = JSON.parse(rex('block', 'call', '-s', w.block('w1'), '-b', w.block('w1'), 'size').stdout).rows;
    const page = w.run('read', 'w1').out.trimEnd().split('\n');
    assert.equal(page.length, rows, 'the default is one page');
    assert.equal(w.run('read', 'w1', '--pages', '2').out.trimEnd().split('\n').length, 2 * rows);
  });

  test('start waits out an agent that reports working while it starts', () => {
    const w = setup();
    assert.equal(w.start('w1', 'hello', 'slow').code, 0);
    assert.match(w.run('wait', '--once', '5').out, /REPLY: hello/);
  });

  test('a multi-line message arrives as one message, its first line typed so a leading command runs', () => {
    const w = setup();
    assert.equal(w.start('w1', '/implement ticket 1\nsecond line').code, 0);
    const out = w.run('wait', '--once', '5').out;
    assert.match(out, /GOT 2 lines: \/implement ticket 1\|second line/);
    assert.match(out, /TYPED: \/implement ticket 1$/m);
  });

  test('a dialog that stays at start stops start, is not reported, and blocks send until answered', () => {
    const w = setup({ REX_ARCHITECT_START_GRACE: '1' });
    const started = w.start('w1', 'hello', 'trust');
    assert.equal(started.code, 1);
    assert.match(started.out, /blocked before its first message \(kind=permission msg=trust this folder\)/);
    assert.match(started.out, /Trust this folder\?/, 'the dialog is shown');
    assert.ok(started.out.includes(`REX_ARCHITECT_DIR=${w.dir} ${WORKERS} answer w1`), 'hint carries registry and script path');
    const retried = w.start('w1', 'hello', 'trust');
    assert.equal(retried.code, 1);
    assert.match(retried.out, /answer w1/, 're-running start at a startup dialog points to answer, not close');
    const waited = w.run('wait', '--once', '2');
    assert.deepEqual(reports(waited.out), []);
    assert.match(waited.out, /answer w1/, 'wait reminds about an unanswered startup dialog');
    assert.match(w.run('send', 'w1', 'hello').out, /is blocked.*answer/);

    assert.match(w.run('answer', 'w1', 'enter').out, /w1 answered; first message sent/);
    const after = w.run('wait', '--once', '5');
    assert.deepEqual(reports(after.out), ['== w1: done']);
    assert.match(after.out, /REPLY: hello/);
    assert.match(readFileSync(join(w.dir, 'answers.log'), 'utf8'), /\tw1\t.*trust this folder.*\tenter$/m);
  });

  test('a dialog that clears by itself while the agent starts does not stop start', () => {
    const w = setup();
    assert.equal(w.start('w1', 'hello', 'signin').code, 0);
    assert.match(w.run('wait', '--once', '5').out, /REPLY: hello/);
  });

  test('a question is answered with typed text', () => {
    const w = setup();
    w.start('w1', 'work 0 question');
    assert.deepEqual(reports(w.run('wait', '--once', '5').out), ['== w1: blocked (kind=question msg=which colour?)']);
    assert.match(w.run('answer', 'w1', '--text', 'teal').out, /w1 answered/);
    const after = w.run('wait', '--once', '5');
    assert.deepEqual(reports(after.out), ['== w1: done']);
    assert.match(after.out, /ANSWER: teal/);
  });

  test('answer refuses a worker that shows no dialog', () => {
    const w = setup();
    w.start('w1', 'hello');
    const answered = w.run('answer', 'w1', 'enter');
    assert.equal(answered.code, 1);
    assert.match(answered.out, /shows no dialog/);
  });

  test('an agent that reports no status cannot be a worker', () => {
    const w = setup({ REX_ARCHITECT_STATUS_TIMEOUT: '2' });
    const started = w.start('w1', 'hello', 'silent');
    assert.equal(started.code, 1);
    assert.match(started.out, /no OSC 7501 status for 2s/);
  });

  test('a dialog that hides the status at start is answered, then the worker takes its message', () => {
    const w = setup({ REX_ARCHITECT_STATUS_TIMEOUT: '2' });
    const t = Date.now();
    const started = w.start('w1', 'hello', 'hidden');
    assert.equal(started.code, 1);
    assert.ok(Date.now() - t < 8000, `start gave up after ${Date.now() - t} ms`);
    assert.match(started.out, /Trust this folder\?/);
    assert.match(started.out, /workers\.sh answer w1/);
    const refused = w.run('send', 'w1', 'hello');
    assert.equal(refused.code, 1, 'a message typed into a dialog would answer it');
    assert.match(refused.out, /no status yet/);
    assert.match(w.run('answer', 'w1', 'enter').out, /w1 answered; first message sent/);
    const after = w.run('wait', '--once', '5');
    assert.deepEqual(reports(after.out), ['== w1: done']);
    assert.match(after.out, /REPLY: hello/);
  });

  test('a status-less dialog that follows another is shown for its own answer', () => {
    const w = setup({ REX_ARCHITECT_STATUS_TIMEOUT: '2' });
    assert.equal(w.start('w1', 'hello', 'hidden2').code, 1);
    const first = w.run('answer', 'w1', 'enter');
    assert.equal(first.code, 1);
    assert.match(first.out, /Review hooks\?/);
    assert.match(first.out, /workers\.sh answer w1/);
    assert.match(w.run('answer', 'w1', 'enter').out, /w1 answered; first message sent/);
    assert.match(w.run('wait', '--once', '5').out, /REPLY: hello/);
  });

  test('ls forgets a worker whose terminal was closed', () => {
    const w = setup();
    w.start('w1', 'hello');
    rex('block', 'close', '-s', w.block('w1'), w.block('w1'));
    assert.match(w.run('ls').out, /^w1\tgone .*forgotten/m);
    assert.match(w.run('ls').out, /No workers registered/);
  });

  test('a dialog on a child record stops start while the root record says working, and the first message waits for the agent to be ready', () => {
    const w = setup({ REX_ARCHITECT_START_GRACE: '1' });
    const started = w.start('w1', 'hello', 'child');
    assert.equal(started.code, 1);
    assert.match(started.out, /blocked before its first message \(id=startup\/trust kind=permission msg=trust this folder\)/);
    assert.match(w.run('send', 'w1', 'hello').out, /is blocked.*answer/);
    assert.match(w.run('answer', 'w1', 'enter').out, /w1 answered; first message sent/);
    const after = w.run('wait', '--once', '5');
    assert.deepEqual(reports(after.out), ['== w1: done']);
    assert.match(after.out, /REPLY: hello/);
  });

  test('an agent that exits while starting is reported with its exit code', () => {
    const w = setup();
    const started = w.start('w1', 'hello', 'crash');
    assert.equal(started.code, 1);
    assert.match(started.out, /ended before it was ready \(exit code 7\)/);
    assert.match(started.out, /fake agent crashed/);
  });

  test('one wait reports every worker that stopped, including stops before it began', async () => {
    const w = setup();
    w.start('w1', 'work 0');
    w.start('w2', 'work 0');
    await until(() => w.state('w1') === 'done' && w.state('w2') === 'done', 'both done');
    assert.deepEqual(reports(w.run('wait', '--once', '5').out).sort(), ['== w1: done', '== w2: done']);
  });

  test('staggered stops: each wait reports only new stops and names who still works', () => {
    const w = setup();
    w.start('w1', 'work 0');
    w.start('w2', 'work 3');
    const first = w.run('wait', '--once', '10');
    assert.deepEqual(reports(first.out), ['== w1: done']);
    assert.match(first.out, /Still working: w2/);
    assert.deepEqual(reports(w.run('wait', '--once', '10').out), ['== w2: done']);
  });

  test('a worker waiting on the user keeps the wait going until the user answers', async () => {
    const w = setup();
    w.start('w1', 'work 0 blocked');
    assert.deepEqual(reports(w.run('wait', '--once', '5').out), ['== w1: blocked (kind=permission msg=approve fake step 1)']);
    const waiting = w.background('wait', '--once', '10');
    await sleep(1000);
    press(w.block('w1'), 'enter'); // the user answers
    assert.deepEqual(reports((await waiting.done).out), ['== w1: done']);
  });

  test('a worker whose tab moved to another session is still followed', () => {
    const w = setup();
    const other = JSON.parse(rex('new', 'rex-workers-test-other', '--json').stdout).session_id;
    try {
      w.start('w1', 'work 2');
      const window = JSON.parse(rex('block', 'inspect', '-s', w.block('w1'), w.block('w1'), '--json').stdout).block.window_id;
      const moved = rex('api', 'call', '-s', session, 'session.transfer_window',
        JSON.stringify({ window_id: window, to_session_id: other, focus: false }));
      assert.equal(moved.status, 0, moved.stderr);
      assert.deepEqual(reports(w.run('wait', '--once', '10').out), ['== w1: done']);
      assert.equal(w.run('close', 'w1').code, 0);
    } finally {
      rex('kill', other);
    }
  });

  test('a stop wakes the wait at once, not at the next recheck', () => {
    const w = setup({ REX_ARCHITECT_RECHECK: '20' });
    w.start('w1', 'work 1');
    const t = Date.now();
    assert.deepEqual(reports(w.run('wait', '--once', '15').out), ['== w1: done']);
    assert.ok(Date.now() - t < 6000, `woke after ${Date.now() - t} ms`);
  });

  test('without the event stream, wait still finds the stop by polling', () => {
    const shim = mkdtempSync(join(tmpdir(), 'rex-shim-'));
    const real = spawnSync('sh', ['-c', 'command -v rex'], { encoding: 'utf8' }).stdout.trim();
    writeFileSync(join(shim, 'rex'), `#!/bin/sh\n[ "$1" = events ] && exit 1\nexec "${real}" "$@"\n`, { mode: 0o755 });
    const w = setup({ PATH: `${shim}:${process.env.PATH}`, REX_ARCHITECT_RECHECK: '20' });
    w.start('w1', 'work 1');
    const t = Date.now();
    assert.deepEqual(reports(w.run('wait', '--once', '15').out), ['== w1: done']);
    assert.ok(Date.now() - t < 6000, `found after ${Date.now() - t} ms`);
  });

  test('a wait ends when the architect terminal closes', async () => {
    const own = JSON.parse(rex('window', 'new', 'architect', '-s', session, '--focus=false', '--json').stdout).block_ids[0];
    const w = setup({ REX_BLOCK: own, REX_ARCHITECT_RECHECK: '20' });
    w.start('w1', 'work 30');
    const waiting = w.background('wait', '--once', '15');
    await sleep(1000);
    rex('block', 'close', '-s', own, own);
    const t = Date.now();
    const { out } = await waiting.done;
    assert.match(out, /architect's terminal is closed/);
    assert.ok(Date.now() - t < 5000, `ended after ${Date.now() - t} ms`);
  });

  test('a killed wait loses no stop', async () => {
    const w = setup();
    w.start('w1', 'work 2');
    const killed = w.background('wait', '--once', '10');
    await sleep(500);
    killed.child.kill('SIGTERM');
    assert.equal((await killed.done).code, 143);
    assert.deepEqual(reports(w.run('wait', '--once', '10').out), ['== w1: done']);
  });

  test('a second wait defers to the running one, and a stale lock does not', async () => {
    const w = setup();
    w.start('w1', 'work 2');
    const first = w.background('wait', '--once', '10');
    await sleep(500);
    const second = w.run('wait', '--once', '10');
    assert.equal(second.code, 0);
    assert.match(second.out, /already running/);
    assert.deepEqual(reports((await first.done).out), ['== w1: done']);

    writeFileSync(join(w.dir, '.wait.pid'), '999999\n');
    assert.match(w.run('wait', '--once', '2').out, /No worker is working/);
  });

  test('every permission prompt in a turn is reported once, then the end of the turn', () => {
    const w = setup();
    w.start('w1', 'work 0 blocked2');
    assert.deepEqual(reports(w.run('wait', '--once', '5').out), ['== w1: blocked (kind=permission msg=approve fake step 1)']);
    w.run('answer', 'w1', 'enter');
    assert.deepEqual(reports(w.run('wait', '--once', '5').out), ['== w1: blocked (kind=permission msg=approve fake step 2)']);
    w.run('answer', 'w1', 'enter');
    assert.deepEqual(reports(w.run('wait', '--once', '5').out), ['== w1: done']);
  });

  test('an error state is reported as a stop', () => {
    const w = setup();
    w.start('w1', 'work 0 error');
    assert.deepEqual(reports(w.run('wait', '--once', '5').out), ['== w1: error']);
  });

  test('an agent that exits mid-turn is reported once, and send refuses it', () => {
    const w = setup();
    w.start('w1', 'work 0 exit:3');
    const first = w.run('wait', '--once', '5');
    assert.deepEqual(reports(first.out), ['== w1: exit (exit code 3)']);
    assert.match(first.out, /EXITING/);
    assert.deepEqual(reports(w.run('wait', '--once', '2').out), []);
    const sent = w.run('send', 'w1', 'hello');
    assert.equal(sent.code, 1);
    assert.match(sent.out, /has ended/);
    assert.match(sent.out, /read w1.*close w1/);
  });

  test('a tab the user closed is reported once, and its name can be reused', () => {
    const w = setup();
    w.start('w1', 'hello');
    w.run('wait', '--once', '5');
    assert.equal(w.start('w1', 'hello').code, 1, 'a live worker name is taken');
    rex('block', 'close', '-s', w.block('w1'), w.block('w1'));
    assert.deepEqual(reports(w.run('wait', '--once', '5').out), ['== w1: gone (the terminal is closed)']);
    const sent = w.run('send', 'w1', 'hello');
    assert.equal(sent.code, 1);
    assert.doesNotMatch(sent.out, /read w1/, 'a closed tab cannot be read');
    assert.deepEqual(reports(w.run('wait', '--once', '2').out), []);
    assert.equal(w.start('w1', 'hello').code, 0);
  });

  test('a worker started during a background wait is reported without its startup', async () => {
    const w = setup();
    w.start('w1', 'work 5');
    const waiting = w.background('wait', '--once', '15');
    await sleep(500);
    assert.equal(w.start('w2', 'hello', 'slow').code, 0);
    const { out } = await waiting.done;
    assert.deepEqual(reports(out), ['== w2: done']);
    assert.match(out, /Still working: w1/);
  });

  test('interrupt ends the turn without waking the wait, and the next message arrives alone', () => {
    const w = setup();
    w.start('w1', 'work 10\nsecond line');
    const interrupted = w.run('interrupt', 'w1');
    assert.equal(interrupted.code, 0);
    assert.match(interrupted.out, /w1 interrupted: idle/);
    assert.deepEqual(reports(w.run('wait', '--once', '2').out), []);
    w.run('send', 'w1', 'hello');
    const after = w.run('wait', '--once', '5');
    assert.deepEqual(reports(after.out), ['== w1: done']);
    assert.match(after.out, /GOT 1 lines: hello/, 'the interrupted message put back in the input is cleared');
  });

  test('a message the agent never acts on fails send instead of hanging the wait', () => {
    const w = setup();
    const started = w.start('w1', 'ignore');
    assert.equal(started.code, 1);
    assert.match(started.out, /did not start a turn within 3s/);
    assert.match(started.out, /IGNORED/);
  });

  test('a wait with only working workers returns at its deadline and names them', () => {
    const w = setup();
    w.start('w1', 'work 10');
    const waited = w.run('wait', '--once', '1');
    assert.equal(waited.code, 0);
    assert.match(waited.out, /No new stop within 1s; wait again\.\nStill working: w1/);
  });

  test('close refuses a working worker unless forced, and closes its tab', () => {
    const w = setup();
    w.start('w1', 'work 10');
    const b = w.block('w1');
    assert.equal(w.run('close', 'w1').code, 1);
    assert.equal(w.run('close', 'w1', '--force').code, 0);
    assert.equal(rex('block', 'inspect', '-s', b, b).status, 3);
    assert.match(w.run('ls').out, /No workers registered/);
  });

  test('an adopted terminal reports only the stops after adoption, and close leaves it open', async () => {
    const w = setup();
    const created = JSON.parse(
      rex('window', 'new', 'advisor', '-s', session, '--focus=false', '--json', '--', FAKE).stdout,
    );
    const advisor = created.block_ids[0];
    await until(() => status(advisor) === 'idle', 'the advisor to start');
    rex('send', '-s', advisor, '-b', advisor, 'hello');
    press(advisor, 'enter');
    await until(() => status(advisor) === 'done', 'the advisor to finish the user task');
    assert.equal(w.run('adopt', 'a1', advisor).code, 0);
    assert.deepEqual(reports(w.run('wait', '--once', '2').out), []);
    w.run('send', 'a1', 'hello');
    assert.deepEqual(reports(w.run('wait', '--once', '5').out), ['== a1: done']);
    assert.equal(w.run('close', 'a1').code, 0);
    assert.equal(status(advisor), 'done', 'close leaves the user\'s terminal open');
  });

  test('with no workers, wait returns at once', () => {
    const w = setup();
    const waited = w.run('wait');
    assert.equal(waited.code, 0);
    assert.match(waited.out, /No workers registered/);
  });
});
