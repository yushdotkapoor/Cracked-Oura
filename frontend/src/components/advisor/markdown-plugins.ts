/**
 * Tiny, dependency-free remark plugins for the advisor's answers: numbers with units become
 * highlighted spans (dates are kept on one line), and a caret follows the last word while streaming.
 */
interface MdNode {
    type: string;
    value?: string;
    children?: MdNode[];
    data?: unknown;
}

const SKIP_PARENTS = new Set(['link', 'linkReference', 'inlineCode', 'code', 'html']);

const MONTH =
    '(?:Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|June?|July?|Aug(?:ust)?|Sep(?:t(?:ember)?)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\\.?';
const UNIT =
    '(?:%|°\\s?[CF]|ms|bpm|kcal|steps?|hours?|hrs?|h|minutes?|mins?|min|seconds?|secs?|breaths?\\s?/\\s?min|/min|points?|pts|years?|km|mi)';
/**
 * Groups: 1 prefix, 2 a date to leave alone, 3 duration, 4 clock time, 5 number (+ unit).
 * The prefix group stands in for a lookbehind (older iOS Safari can't parse those).
 */
const NUMBER_RE = new RegExp(
    [
        '(^|[^\\p{L}\\p{N}_.])',
        '(?:',
        `(\\d{4}-\\d{2}-\\d{2}|${MONTH}\\s\\d{1,2}(?!\\d)(?:,\\s?\\d{4})?)`,
        '|(\\d+\\s?h(?:\\s?\\d{1,2}\\s?m(?:in)?)?)(?![\\p{L}\\p{N}])',
        '|(\\d{1,2}:\\d{2}(?:\\s?[AaPp]\\.?[Mm]\\.?)?)(?![\\p{N}])',
        `|([+\\-−]?\\d[\\d,]*(?:\\.\\d+)?(?:\\s?${UNIT})?)(?![\\p{L}\\p{N}])`,
        ')',
    ].join(''),
    'gu',
);

function spanNode(text: string, className: string): MdNode {
    return { type: 'advisorNumber', data: { hName: 'span', hProperties: { className: [className] } }, children: [{ type: 'text', value: text }] };
}

/** Splits a text value into text + highlighted-number nodes. */
export function splitNumbers(value: string): MdNode[] {
    const out: MdNode[] = [];
    let last = 0;
    NUMBER_RE.lastIndex = 0;
    for (let m = NUMBER_RE.exec(value); m; m = NUMBER_RE.exec(value)) {
        const prefix = m[1] ?? '';
        const start = m.index + prefix.length;
        const token = m[0].slice(prefix.length);
        if (!token) {
            NUMBER_RE.lastIndex = m.index + 1;
            continue;
        }
        const isDate = Boolean(m[2]);
        // A bare year ("November 2026") isn't a measurement.
        const isYear = Boolean(m[5]) && /^(19|20)\d\d$/.test(token);
        if (!isYear) {
            if (start > last) out.push({ type: 'text', value: value.slice(last, start) });
            // Dates stay on one line but aren't highlighted; measurements are.
            out.push(spanNode(token, isDate ? 'md-date' : 'md-num'));
            last = start + token.length;
        }
    }
    if (last === 0) return [{ type: 'text', value }];
    if (last < value.length) out.push({ type: 'text', value: value.slice(last) });
    return out;
}

function highlightIn(node: MdNode) {
    if (!node.children || SKIP_PARENTS.has(node.type)) return;
    const next: MdNode[] = [];
    for (const child of node.children) {
        if (child.type === 'text' && typeof child.value === 'string') next.push(...splitNumbers(child.value));
        else {
            highlightIn(child);
            next.push(child);
        }
    }
    node.children = next;
}

export function remarkNumbers() {
    return (tree: MdNode) => highlightIn(tree);
}

/** Puts a caret node right after the last piece of text. */
export function remarkCaret() {
    return (tree: MdNode) => {
        let parent: MdNode | null = null;
        let node: MdNode = tree;
        while (node.children && node.children.length) {
            parent = node;
            node = node.children[node.children.length - 1];
        }
        const caret: MdNode = { type: 'advisorCaret', data: { hName: 'span', hProperties: { className: ['md-caret'], ariaHidden: 'true' } }, children: [] };
        if (parent && (node.type === 'text' || node.type === 'advisorNumber' || node.type === 'inlineCode')) {
            parent.children!.push(caret);
        } else if (node === tree) {
            tree.children = [{ type: 'paragraph', children: [caret] }];
        }
    };
}


/** While streaming, close a dangling "**" so half-written bold text doesn't flash raw asterisks. */
export function balanceStreamingMarkdown(text: string): string {
    const withoutCode = text.replace(/```[\s\S]*?(```|$)/g, '').replace(/`[^`\n]*`/g, '');
    const count = (withoutCode.match(/\*\*/g) ?? []).length;
    if (count % 2 === 1) {
        const tail = text.slice(text.lastIndexOf('**') + 2);
        if (tail.trim()) return `${text}**`;
    }
    return text;
}

