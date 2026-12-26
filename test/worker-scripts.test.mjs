import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

// Each skill installs alone, so skills that drive worker agents in Rex carry their own
// copy of workers.sh. rex-architect holds the source; copies must match.
const SOURCE = 'skills/rex-architect/scripts/workers.sh';
const COPIES = [
  'skills/app-competitor-research/scripts/workers.sh',
  'skills/rex-workers/scripts/workers.sh',
];

for (const copy of COPIES) {
  test(`${copy} matches ${SOURCE}`, () => {
    assert.equal(readFileSync(copy, 'utf8'), readFileSync(SOURCE, 'utf8'), `copy ${SOURCE} to ${copy}`);
  });
}
