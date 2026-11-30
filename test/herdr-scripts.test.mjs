import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

// Each skill installs alone, so skills that drive workers through herdr-core carry
// their own copy of these scripts. herdr-architect holds the source; copies must match.
const SOURCE = 'skills/herdr-architect/scripts';
const COPIES = ['skills/app-competitor-research/scripts'];
const SCRIPTS = ['start-worker.sh', 'wait-workers.sh'];

for (const dir of COPIES) {
  for (const name of SCRIPTS) {
    test(`${dir}/${name} matches ${SOURCE}/${name}`, () => {
      assert.equal(
        readFileSync(`${dir}/${name}`, 'utf8'),
        readFileSync(`${SOURCE}/${name}`, 'utf8'),
        `copy ${SOURCE}/${name} to ${dir}/`,
      );
    });
  }
}
