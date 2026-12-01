import assert from 'node:assert/strict';
import { test } from 'node:test';

import {
  WIDTH,
  buildMessage,
  columns,
  wrap,
} from '../custom/public/assets/js/wrap-commit.js';

const w = 'aaaa';
const words = (n, word = w) => Array(n).fill(word).join(' ');
const long = words(40);
const lines = (s) => s.split('\n');

test('width is 72 and columns counts code points', () => {
  assert.strictEqual(WIDTH, 72);
  assert.strictEqual(columns('abc'), 3);
  assert.strictEqual(columns('⏭λ'), 2);
  assert.strictEqual(columns('😀'), 1);
});

test('empty input gives an empty string', () => {
  assert.strictEqual(wrap(''), '');
  assert.strictEqual(wrap(' \n\n '), '');
});

test('normalises line endings, trailing space and blank lines', () => {
  assert.strictEqual(wrap('a \r\nb\r\n\r\n\r\nc\n\n'), 'a\nb\n\nc');
  assert.strictEqual(wrap('a\rb'), 'a\nb');
  assert.strictEqual(wrap('\n\na\t\n'), 'a');
});

test('leading whitespace of the first line goes, as Forgejo trims the body', () => {
  assert.strictEqual(wrap('  hello\nworld'), 'hello\nworld');
  assert.strictEqual(wrap('\thello'), 'hello');
  assert.strictEqual(wrap(' \t\v\fhello'), 'hello');
  assert.strictEqual(wrap('\n\n   - item\n   - two'), '- item\n   - two');
  assert.strictEqual(wrap('  \n\t\n  hello'), 'hello');
  for (const text of ['  hello\nworld', '\thello', '  ' + long]) {
    const out = wrap(text);
    assert.strictEqual(wrap(out), out);
  }
});

test('trims Go Unicode whitespace at the body boundaries', () => {
  for (const space of ['\u00a0', '\u3000', '\u0085', '\u2028']) {
    for (const text of [
      `${space}hello\nworld`,
      `hello\nworld${space}`,
      `${space}\nhello\nworld\n${space}`,
    ]) {
      const out = wrap(text);
      assert.strictEqual(out, 'hello\nworld');
      assert.strictEqual(wrap(out), out);
    }
    assert.strictEqual(wrap(`${space}\n${space}`), '');
  }
});

test('preserves interior Unicode whitespace and a boundary BOM', () => {
  const body = '\ufefffirst\u00a0\n\u3000\n\u3000last\ufeff';
  const out = wrap(` \n${body}\n\u00a0`);
  assert.strictEqual(out, body);
  assert.strictEqual(wrap(out), out);
});

test('does not split long lines at leading whitespace', () => {
  const text = `first\n\n\v    ${'x'.repeat(75)}`;
  assert.strictEqual(wrap(text), text);
});

test('a 72 column line is kept', () => {
  const line = words(14) + ' ' + 'a'.repeat(2);
  assert.strictEqual(columns(line), 72);
  assert.strictEqual(wrap(line), line);
});

test('splits at the last space at or before column 72', () => {
  assert.strictEqual(
    wrap(words(19)),
    words(14) + '\n' + words(5),
  );
});

test('splits at a space that is exactly at index 72', () => {
  const head = words(14) + ' ' + 'b'.repeat(2);
  assert.strictEqual(columns(head), 72);
  assert.strictEqual(wrap(head + ' tail'), head + '\ntail');
});

test('a word longer than 72 goes on its own line', () => {
  const url = 'https://example.com/' + 'a'.repeat(80);
  assert.strictEqual(wrap('see ' + url), 'see\n' + url);
  assert.strictEqual(wrap(url), url);
  assert.strictEqual(wrap('a'.repeat(100)), 'a'.repeat(100));
  assert.strictEqual(wrap(url + ' tail'), url + '\ntail');
});

test('counts code points, not UTF-16 units', () => {
  assert.strictEqual(
    wrap(words(37, 'λ')),
    words(36, 'λ') + '\nλ',
  );
  const emoji = words(36, '⏭');
  assert.strictEqual(columns(emoji), 71);
  assert.strictEqual(wrap(emoji), emoji);
  const astral = words(37, '😀');
  assert.strictEqual(wrap(astral), words(36, '😀') + '\n😀');
});

test('list items continue indented by the marker width', () => {
  for (const [marker, pad] of [
    ['- ', 2],
    ['* ', 2],
    ['+ ', 2],
    ['12. ', 4],
    ['1) ', 3],
  ]) {
    const out = lines(wrap(marker + long));
    assert.ok(out.length > 1, marker);
    assert.ok(out[0].startsWith(marker + w), marker);
    for (const line of out.slice(1)) {
      assert.ok(line.startsWith(' '.repeat(pad) + w), marker);
      assert.ok(!line.startsWith(' '.repeat(pad + 1)), marker);
    }
    for (const line of out) assert.ok(columns(line) <= WIDTH, marker);
  }
});

test('nested list items indent from their own marker', () => {
  const out = lines(wrap('- a\n  - ' + long));
  assert.strictEqual(out[0], '- a');
  assert.ok(out[1].startsWith('  - aaaa'));
  for (const line of out.slice(2)) assert.ok(line.startsWith('    aaaa'));
});

test('block quotes continue with the same prefix', () => {
  const out = lines(wrap('> ' + long));
  assert.ok(out.length > 1);
  for (const line of out) {
    assert.ok(line.startsWith('> aaaa'));
    assert.ok(columns(line) <= WIDTH);
  }
  const nested = lines(wrap('> > ' + long));
  for (const line of nested) assert.ok(line.startsWith('> > aaaa'));
});

test('a list inside a quote continues with the quote and the marker width', () => {
  const out = lines(wrap('> - ' + long));
  assert.ok(out.length > 1);
  assert.ok(out[0].startsWith('> - aaaa'));
  for (const line of out.slice(1)) {
    assert.ok(line.startsWith('>   aaaa'));
    assert.ok(!line.startsWith('>    '));
  }
  for (const line of out) assert.ok(columns(line) <= WIDTH);
});

test('a plain indented line keeps its indentation', () => {
  const out = lines(wrap('intro\n  ' + long)).slice(1);
  assert.ok(out.length > 1);
  for (const line of out) {
    assert.ok(line.startsWith('  aaaa'));
    assert.ok(columns(line) <= WIDTH);
  }
});

test('a line indented by the marker width continues the list item', () => {
  const out = lines(wrap('- item\n    ' + long));
  assert.strictEqual(out[0], '- item');
  assert.ok(out.length > 2);
  for (const line of out.slice(1)) {
    assert.ok(line.startsWith('    aaaa'));
    assert.ok(!line.startsWith('     '));
    assert.ok(columns(line) <= WIDTH);
  }
});

test('a blank line ends the list item, so deep indent is code again', () => {
  const code = '    ' + long;
  assert.strictEqual(wrap('- item\n\n' + code), '- item\n\n' + code);
});

test('exempt lines stay as they are, however long', () => {
  const cases = {
    'backtick fence': '```\n' + long + '\n```',
    'tilde fence': '~~~\n' + long + '\n~~~',
    'fence with info': '```js\n' + long + '\n```',
    'longer closing fence': '```\n' + long + '\n````',
    'indented code': 'para\n\n    ' + long,
    'tab code': 'para\n\n\t' + long,
    'table row': '| ' + long + ' |',
    html: '<summary>' + long + '</summary>',
    'indented html': 'intro\n  <p>' + long,
    heading: '## ' + long,
    'link reference': '[ref]: https://x ' + long,
    'fence in a quote': '> ```\n> ' + long + '\n> ```',
    'fence in a list item': '- item\n  ```\n  ' + long + '\n  ```',
  };
  for (const [name, text] of Object.entries(cases)) {
    assert.ok(columns(long) > 100);
    assert.strictEqual(wrap(text), text, name);
  }
});

test('a fence is not closed by a different marker or a shorter one', () => {
  const text = '```\n~~~\n' + long + '\n``\n```';
  assert.strictEqual(wrap(text), text);
  const text2 = '````\n```\n' + long + '\n````';
  assert.strictEqual(wrap(text2), text2);
});

test('text after a closed fence wraps again', () => {
  const out = wrap('```\nx\n```\n' + long);
  assert.strictEqual(lines(out)[3], words(14));
});

test('three backticks in the middle of a line are not a fence', () => {
  const out = wrap('```inline```\n' + long + '\n' + long);
  assert.ok(lines(out).every((line) => columns(line) <= WIDTH));
});

test('a long line is not split before a Markdown block marker', () => {
  const head = 'x'.repeat(70);
  assert.strictEqual(wrap(head + ' - tail'), head + ' -\ntail');
  assert.strictEqual(wrap(head + ' 2026. tail'), head + ' 2026.\ntail');
  assert.strictEqual(wrap(head + ' # tail'), head + ' #\ntail');
  assert.strictEqual(wrap(head + ' ``` tail'), head + ' ```\ntail');
  assert.strictEqual(wrap(head + ' >tail'), head + ' >tail');
  assert.strictEqual(wrap(head + ' #12 tail'), head + '\n#12 tail');
});

test('lines are not joined, and short lines stay as they are', () => {
  const text = 'one\ntwo\n\n- three\nfour';
  assert.strictEqual(wrap(text), text);
});

test('interior runs of spaces survive; only the split point loses them', () => {
  assert.strictEqual(wrap('a  b'), 'a  b');
  const out = wrap(words(14) + '    ' + words(5));
  assert.strictEqual(out, words(14) + '\n' + words(5));
});

test('a tab before the split point is dropped with the spaces', () => {
  const out = wrap('a'.repeat(60) + '\t ' + 'b'.repeat(30));
  assert.strictEqual(out, 'a'.repeat(60) + '\n' + 'b'.repeat(30));
  assert.strictEqual(wrap(out), out);
  const after = wrap('a'.repeat(60) + ' \t' + 'b'.repeat(30));
  assert.strictEqual(after, 'a'.repeat(60) + '\n' + 'b'.repeat(30));
  const inList = wrap('- ' + 'a'.repeat(60) + ' \t ' + 'b'.repeat(30));
  assert.strictEqual(inList, '- ' + 'a'.repeat(60) + '\n  ' + 'b'.repeat(30));
  assert.strictEqual(wrap(inList), inList);
});

test('a fence in a deeply indented list item closes at its own indent', () => {
  const cases = {
    'nested list': '- a\n  - b\n    ```\n    code\n    ```\n',
    'two digit marker': '10. item\n    ```\n    code\n    ```\n',
    'closer less indented': '10. item\n      ```\n      code\n    ```\n',
  };
  for (const [name, block] of Object.entries(cases)) {
    const out = lines(wrap(block + long));
    assert.deepStrictEqual(out.slice(-3), [
      words(14),
      words(14),
      words(12),
    ], name);
    assert.ok(out.every((line) => columns(line) <= WIDTH), name);
  }
});

test('a deeper line does not close a fence', () => {
  const text = '10. item\n    ```\n    code\n      ```\n    ' + long + '\n    ```';
  assert.strictEqual(wrap(text), text);
});

test('a split keeps an inline code span whole', () => {
  const span = '`pr-title / check (pull_request)`';
  const text = '- ' + words(12) + ' ' + span + '; and then more words';
  const old = text.slice(0, text.lastIndexOf(' ', 72));
  assert.ok(old.endsWith('`pr-title'), 'a plain wrap would cut the span');
  assert.strictEqual(
    wrap(text),
    '- ' + words(12) + '\n  ' + span + '; and then more words',
  );
});

test('a double backtick span holding a single backtick stays whole', () => {
  const span = '``a ` bbbbbbbbbb c``';
  assert.strictEqual(
    wrap(words(12) + ' ' + span + ' tail'),
    words(12) + '\n' + span + ' tail',
  );
});

test('an unmatched backtick does not stop a split', () => {
  assert.strictEqual(
    wrap(words(12) + ' `aaaa bbbb cccc dddd eeee ffff gggg'),
    words(12) + ' `aaaa bbbb\ncccc dddd eeee ffff gggg',
  );
  assert.strictEqual(
    wrap(words(12) + ' ``aaaa bbbb cccc ` dddd eeee ffff gggg'),
    words(12) + ' ``aaaa bbbb\ncccc ` dddd eeee ffff gggg',
  );
});

test('a backslash escaped backtick does not open a span', () => {
  assert.strictEqual(
    wrap(words(12) + ' \\`aaaa bbbb cccc dddd eeee` ffff'),
    words(12) + ' \\`aaaa bbbb\ncccc dddd eeee` ffff',
  );
});

test('an escaped backslash before a backtick leaves the backtick live', () => {
  const span = '`aaaa bbbb cccc dddd eeee`';
  assert.strictEqual(
    wrap(words(12) + ' \\\\' + span + ' ffff'),
    words(12) + '\n\\\\' + span + ' ffff',
  );
});

test('a form feed or vertical tab at a split point is dropped like a tab', () => {
  for (const c of ['\f', '\v']) {
    const before = wrap('a'.repeat(60) + c + ' ' + 'b'.repeat(30));
    assert.strictEqual(before, 'a'.repeat(60) + '\n' + 'b'.repeat(30));
    assert.strictEqual(wrap(before), before);
    const after = wrap('a'.repeat(60) + ' ' + c + 'b'.repeat(30));
    assert.strictEqual(after, 'a'.repeat(60) + '\n' + 'b'.repeat(30));
    assert.strictEqual(wrap(after), after);
    const inList = wrap('- ' + 'a'.repeat(60) + c + ' ' + 'b'.repeat(30));
    assert.strictEqual(inList, '- ' + 'a'.repeat(60) + '\n  ' + 'b'.repeat(30));
    assert.strictEqual(wrap(inList), inList);
  }
});

test('a word glued to a span that straddles column 72 is split off before it', () => {
  const text = 'a'.repeat(70) + ' `b c` tail';
  const out = wrap(text);
  assert.strictEqual(out, 'a'.repeat(70) + '\n`b c` tail');
  assert.strictEqual(wrap(out), out);
  const glued = 'a'.repeat(70) + '`b c` tail';
  const gluedOut = wrap(glued);
  assert.strictEqual(wrap(gluedOut), gluedOut);
  assert.ok(lines(gluedOut).every((line) => !/[ \t]$/.test(line)), gluedOut);
});

test('a span that cannot fit on a line is split like any other text', () => {
  const span = '`' + words(25) + '`';
  assert.ok(columns(span) > WIDTH);
  assert.strictEqual(wrap(span), '`' + words(14) + '\n' + words(11) + '`');
  assert.strictEqual(
    wrap('- ' + span),
    '- `' + words(14) + '\n  ' + words(11) + '`',
  );
  const intro = lines(wrap('intro ' + span + ' outro'));
  assert.ok(intro[0].startsWith('intro `aaaa aaaa'), intro.join('\n'));
  assert.ok(intro.every((line) => columns(line) <= WIDTH), intro.join('\n'));
});

test('a span too long for a line of its own is not moved first', () => {
  const text =
    'Run with `REDEXTAPE_PROBE=1` (`pnpm exec vitest run --project browser' +
    ' tests/browser/buffer-affordability.test.ts` in a scope): exit 0.';
  assert.strictEqual(
    wrap(text),
    'Run with `REDEXTAPE_PROBE=1` (`pnpm exec vitest run --project browser\n' +
      'tests/browser/buffer-affordability.test.ts` in a scope): exit 0.',
  );
});

test('a span whose first space is past column 72 is split there', () => {
  const text = '`' + 'a'.repeat(75) + ' bbb` tail';
  assert.strictEqual(wrap(text), '`' + 'a'.repeat(75) + '\nbbb` tail');
});

test('a split inside a span does not re-pair the later backticks', () => {
  const text =
    '- `cargo llvm-cov nextest --workspace --features redextape-mc/arm64' +
    ' --fail-under-lines 90` after `cargo llvm-cov clean`, as CI runs it:' +
    ' exit 0, 95.57% of lines; `ll_text.rs` 96.83%, `shared.rs` 100%.';
  const out = wrap(text);
  assert.ok(out.includes('`cargo llvm-cov clean`'), out);
  assert.ok(out.includes('`ll_text.rs`') && out.includes('`shared.rs`'), out);
  assert.ok(lines(out).every((line) => columns(line) <= WIDTH), out);
  assert.strictEqual(wrap(out), out);
});

test('the spaces of a span in a quote or list item are not split points', () => {
  const span = '`pr-title / check (pull_request)`';
  const text = '> ' + words(12) + ' ' + span + ' more';
  assert.strictEqual(wrap(text), '> ' + words(12) + '\n> ' + span + ' more');
});

test('wrap is idempotent on a mix of everything', () => {
  const fixture = [
    long,
    '',
    '- ' + long,
    '12. ' + long,
    '1) ' + long,
    '- item',
    '    ' + long,
    '  - nested ' + long,
    '',
    '> ' + long,
    '> - ' + long,
    '> > ' + long,
    '  ' + long,
    '',
    '```',
    long,
    '```',
    '~~~',
    long,
    '~~~',
    '',
    '    ' + long,
    '| ' + long + ' |',
    '<summary>' + long + '</summary>',
    '## ' + long,
    '[ref]: https://x ' + long,
    'x'.repeat(70) + ' - tail',
    'y'.repeat(69) + ' 12. ' + long,
    'z'.repeat(70) + ' ``` ' + long,
    'para ' + 'q'.repeat(66) + ' - not a list ' + long,
    '    indented code after a wrapped paragraph ' + long,
    'https://example.com/' + 'a'.repeat(100) + ' ' + long,
    '- https://example.com/' + 'a'.repeat(100) + ' ' + long,
    words(37, 'λ'),
    'a \r',
    '- ' + words(12) + ' `pr-title / check (pull_request)`; and then more words',
    words(12) + ' ``a ` bbbbbbbbbb c`` tail',
    words(12) + ' `aaaa bbbb cccc dddd eeee ffff gggg',
    words(12) + ' \\`aaaa bbbb cccc dddd eeee` ffff',
    'intro `' + words(25) + '` outro',
    '`' + words(25) + '` ' + words(12),
    '`' + 'a'.repeat(75) + ' bbb` tail',
    '- `' + words(25) + '` tail',
    '- `cargo llvm-cov nextest --workspace --features redextape-mc/arm64' +
      ' --fail-under-lines 90` after `cargo llvm-cov clean`, as CI runs it:' +
      ' exit 0, 95.57% of lines; `ll_text.rs` 96.83%, `shared.rs` 100%.',
    words(14) + ' ```a b c d e f``` ' + words(5),
    '> - ' + words(11) + ' `a b c d e f g h` ' + words(5),
    'a'.repeat(60) + '\t ' + 'b'.repeat(30),
    'a'.repeat(60) + ' \t' + 'b'.repeat(30),
    '- ' + 'a'.repeat(60) + ' \t ' + 'b'.repeat(30),
    '10. item',
    '    ```',
    '    ' + long,
    '    ```',
    long,
    '',
    '',
  ].join('\n');
  const once = wrap(fixture);
  assert.notStrictEqual(once, fixture);
  assert.strictEqual(wrap(once), once);
});

test('wrap changes only line breaks and whitespace', () => {
  const fixture = [long, '- ' + long, '  ' + long, '```', long, '```'].join('\n');
  const strip = (s) => s.replace(/\s/g, '');
  assert.strictEqual(strip(wrap(fixture)), strip(fixture));
});

test('buildMessage with an empty description', () => {
  assert.deepStrictEqual(
    buildMessage({ number: 12, title: '  Fix it ', description: '' }),
    {
      subject: 'Fix it (#12)',
      body: '',
      message: 'Fix it (#12)',
      subjectTooLong: false,
    },
  );
});

test('buildMessage treats a missing description as empty', () => {
  const built = buildMessage({ number: 3, title: 'T' });
  assert.strictEqual(built.body, '');
  assert.strictEqual(built.message, 'T (#3)');
});

test('buildMessage joins the subject and the wrapped description', () => {
  const description = long + '\r\n\r\n\r\n- ' + long;
  const built = buildMessage({ number: 7, title: 'Title', description });
  assert.strictEqual(built.subject, 'Title (#7)');
  assert.strictEqual(built.body, wrap(description));
  assert.strictEqual(built.message, built.subject + '\n\n' + built.body);
});

test('buildMessage never wraps or shortens the subject', () => {
  const title = words(30);
  const built = buildMessage({ number: 1, title, description: 'd' });
  assert.strictEqual(built.subject, title + ' (#1)');
  assert.strictEqual(built.subjectTooLong, true);
});

test('subjectTooLong flips between 72 and 73 columns', () => {
  const at72 = buildMessage({ number: 1, title: 'a'.repeat(72 - 5), description: '' });
  assert.strictEqual(columns(at72.subject), 72);
  assert.strictEqual(at72.subjectTooLong, false);
  const at73 = buildMessage({ number: 1, title: 'a'.repeat(73 - 5), description: '' });
  assert.strictEqual(columns(at73.subject), 73);
  assert.strictEqual(at73.subjectTooLong, true);
});

test('subjectTooLong counts code points', () => {
  const built = buildMessage({ number: 1, title: 'λ'.repeat(72 - 5), description: '' });
  assert.strictEqual(built.subjectTooLong, false);
});
