export const WIDTH = 72;

export function columns(s) {
  return [...s].length;
}

const QUOTE = /^(?: {0,3}>[ ]?)+/;
const ITEM = /^( *)([-*+]|\d{1,9}[.)])( {1,4})(?=\S)/;
const FENCE = /^(`{3,}|~{3,})(.*)$/;
const EXEMPT = /^(?:[ \t]*[|<]| {0,3}#{1,6}(?: |$)| {0,3}\[[^\]]+\]:)/;
// A piece that starts like this would be read as list, quote, heading or
// fence on the next pass, which changes how its neighbours are treated.
const BLOCK_START = /^(?:[-*+]|\d{1,9}[.)]|#{1,6})(?: |$)|^>|^(?:`{3,}|~{3,})/;

const BLANK = (c) => c === ' ' || c === '\t' || c === '\v' || c === '\f';

// Same cleanup git's whitespace mode applies, so the result is a fixed point
// of it and a squash commit equals the message byte for byte. Forgejo also
// trims the whole body before git sees it, so the first line loses its
// leading whitespace too.
function normalise(text) {
  const out = [];
  for (const raw of text.replace(/\r\n?/g, '\n').split('\n')) {
    let line = raw.replace(/[ \t\v\f]+$/, '');
    if (out.length === 0) line = line.replace(/^[ \t\v\f]+/, '');
    if (line === '' && (out.length === 0 || out[out.length - 1] === '')) continue;
    out.push(line);
  }
  while (out.length > 0 && out[out.length - 1] === '') out.pop();
  return out;
}

function indentColumns(ws) {
  let n = 0;
  for (const c of ws) n += c === '\t' ? 4 - (n % 4) : 1;
  return n;
}

function closesFence(rest, fence) {
  const m = /^([ \t]*)(`+|~+)[ \t]*$/.exec(rest);
  if (m === null || m[2][0] !== fence.char || m[2].length < fence.size) return false;
  return indentColumns(m[1]) <= Math.max(3, fence.indent);
}

// CommonMark code spans: a run of N backticks opens a span that ends at the
// next run of exactly N; an unmatched run, or one escaped by a backslash
// outside a span, is literal. Splitting inside a span would break it across
// lines. A span too long for a line of its own is not protected: it is split
// wherever it falls, and moving it to a fresh line first would only add a break.
function codeSpanMask(cur, start, maxLength) {
  const mask = new Array(cur.length).fill(false);
  const runEnd = (i) => {
    let j = i;
    while (cur[j] === '`') j++;
    return j;
  };
  let i = start;
  while (i < cur.length) {
    if (cur[i] !== '`') {
      i++;
      continue;
    }
    let slashes = 0;
    while (cur[i - 1 - slashes] === '\\') slashes++;
    if (slashes % 2 === 1) {
      i++;
      continue;
    }
    const open = runEnd(i);
    const size = open - i;
    let k = open;
    let close = -1;
    while (k < cur.length) {
      if (cur[k] !== '`') {
        k++;
        continue;
      }
      const end = runEnd(k);
      if (end - k === size) {
        close = end;
        break;
      }
      k = end;
    }
    if (close < 0) {
      i = open;
      continue;
    }
    if (close - i <= maxLength) mask.fill(true, i, close);
    i = close;
  }
  return mask;
}

function splitPoint(cur, start, inSpan) {
  const attempt = (i) => {
    let head = i;
    while (BLANK(cur[head - 1])) head--;
    let next = i;
    while (next < cur.length && BLANK(cur[next])) next++;
    if (next >= cur.length) return null;
    if (BLOCK_START.test(cur.slice(next, next + 12).join(''))) return null;
    return { head, next };
  };
  const before = (spans) => {
    for (let i = Math.min(WIDTH, cur.length - 1); i > start; i--) {
      if (cur[i] !== ' ' || (spans && inSpan[i])) continue;
      const found = attempt(i);
      if (found) return found;
    }
    return null;
  };
  const after = () => {
    for (let i = WIDTH + 1; i < cur.length; i++) {
      if (cur[i] !== ' ') continue;
      const found = attempt(i);
      if (found) return found;
    }
    return null;
  };
  // A span is split only when no other space at or before column 72 exists.
  // Preferring a space after column 72 outside the span would leave a line the
  // next pass splits inside the span, so the result would not be stable.
  return before(true) ?? before(false) ?? after();
}

function splitLine(line, prefixLength, continuation, out) {
  const pad = [...continuation];
  let cur = [...line];
  // Found once for the whole line: after a split inside a span, the rest must
  // not be rescanned, or its closing backtick would pair with the next span.
  let inSpan = codeSpanMask(cur, prefixLength, WIDTH - pad.length);
  let start = prefixLength;
  while (cur.length > WIDTH) {
    const at = splitPoint(cur, start, inSpan);
    if (!at) break;
    out.push(cur.slice(0, at.head).join(''));
    cur = [...pad, ...cur.slice(at.next)];
    inSpan = [...pad.map(() => false), ...inSpan.slice(at.next)];
    start = pad.length;
  }
  out.push(cur.join(''));
}

export function wrap(text) {
  const out = [];
  let fence = null;
  let list = null;

  for (const line of normalise(String(text ?? ''))) {
    const quote = QUOTE.exec(line)?.[0] ?? '';
    const depth = [...quote].filter((c) => c === '>').length;
    const rest = line.slice(quote.length);

    if (fence) {
      out.push(line);
      if (depth === fence.depth && closesFence(rest, fence)) fence = null;
      continue;
    }
    if (rest === '') {
      out.push(line);
      list = null;
      continue;
    }

    const ws = /^[ \t]*/.exec(rest)[0];
    const indent = indentColumns(ws);
    const continuesItem = list !== null && list.depth === depth && indent >= list.width;
    const keep = continuesItem ? list : null;

    const fenceMatch = indent < 4 || continuesItem ? FENCE.exec(rest.slice(ws.length)) : null;
    if (fenceMatch && !(fenceMatch[1][0] === '`' && fenceMatch[2].includes('`'))) {
      fence = { char: fenceMatch[1][0], size: fenceMatch[1].length, depth, indent };
      out.push(line);
      list = keep;
      continue;
    }
    if ((indent >= 4 && !continuesItem) || EXEMPT.test(rest)) {
      out.push(line);
      list = keep;
      continue;
    }

    const item = indent < 4 || continuesItem ? ITEM.exec(rest) : null;
    if (item) {
      const prefix = item[0];
      const width = indentColumns(prefix);
      splitLine(line, quote.length + prefix.length, quote + ' '.repeat(width), out);
      list = { width, depth };
      continue;
    }

    splitLine(line, quote.length + ws.length, quote + ws, out);
    list = keep;
  }
  return out.join('\n');
}

export function buildMessage({ number, title, description }) {
  const subject = title.trim() + ' (#' + number + ')';
  const body = wrap(description);
  return {
    subject,
    body,
    message: body === '' ? subject : subject + '\n\n' + body,
    subjectTooLong: columns(subject) > WIDTH,
  };
}
