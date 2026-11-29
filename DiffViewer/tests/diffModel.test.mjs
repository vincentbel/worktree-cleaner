import assert from 'node:assert/strict';
import { test } from 'node:test';
import { parseDiff } from '../src/diffModel.ts';

const patch = `diff --git a/example.txt b/example.txt
index 1111111..2222222 100644
--- a/example.txt
+++ b/example.txt
@@ -1,4 +1,4 @@
-before
+after
 line 2
 line 3
 line 4
`;

test('a change at the end of a file has no remaining context', () => {
  const diff = parseDiff(patch, 'example.txt', {
    oldContents: 'before\nline 2\nline 3\nline 4\n',
    newContents: 'after\nline 2\nline 3\nline 4\n',
  });
  const last = diff.hunks.at(-1);
  assert.equal(diff.isPartial, false);
  assert.equal(diff.additionLines.length, last.additionStart - 1 + last.additionCount);
  assert.equal(diff.deletionLines.length, last.deletionStart - 1 + last.deletionCount);
});

test('context after the final hunk is available without enlarging the initial hunk', () => {
  const trailing = 'line 5\nline 6\nline 7\n';
  const diff = parseDiff(patch, 'example.txt', {
    oldContents: 'before\nline 2\nline 3\nline 4\n' + trailing,
    newContents: 'after\nline 2\nline 3\nline 4\n' + trailing,
  });
  assert.equal(diff.isPartial, false);
  assert.equal(diff.hunks[0].additionCount, 4);
  assert.equal(diff.additionLines.slice(4).join(''), trailing);
  assert.equal(diff.deletionLines.slice(4).join(''), trailing);
});
