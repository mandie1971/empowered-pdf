/**
 * Recovers Word layout that mammoth.js drops, so converted templates look like the .docx.
 *
 * mammoth converts the body text well but ignores paragraph spacing, indents, alignment, tabs,
 * headers, footers and page margins. A .docx is a zip, so this module reads the parts it needs
 * (styles, document settings, header/footer) and post-processes mammoth's HTML:
 *
 *   - paragraph spacing and line height per Word style (docDefaults → basedOn chain → style)
 *   - paragraph indents and alignment (passed through mammoth via a marker run)
 *   - tab characters → spacers sized to reach the tab stop Word would use (paragraph stops, then
 *     the default stops), measured in the PDF font
 *   - the default header (letterhead) and footer, including their images
 *   - page margins as @page CSS
 *
 * Everything is inline styles so the builder preview and the Visualforce PDF render the same.
 * Everything is best effort: if a part can't be read, that part is skipped.
 */

const W_NS = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main';
const R_NS = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
const CLASS_PREFIX = 'dgp-';
const MARK_START = '⁣DG[';
const MARK_END = ']⁣';
// Run font-size markers: mammoth reads each run's size but doesn't output it.
const SIZE_START = '⁣DS[';
const SIZE_END = '⁣DE⁣';
const EMU_PER_PX = 9525;

// Styles mammoth already maps to other elements (headings, lists) keep their default mapping.
const SKIP_STYLE = /^(heading|title|subtitle|list)/i;

// ------------------------------------------------------------------ zip

async function inflateRaw(bytes) {
    // Lightning Locker (orgs without Lightning Web Security) hides DecompressionStream: use the built-in inflater.
    if (typeof DecompressionStream === 'function') {
        try {
            const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream('deflate-raw'));
            return new Uint8Array(await new Response(stream).arrayBuffer());
        } catch (e) {
            // Fall through to the JavaScript inflater.
        }
    }
    return inflateRawJs(bytes);
}

// Raw DEFLATE (RFC 1951) decoder for .docx parts when the browser's DecompressionStream isn't available.
const LEN_BASE = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];
const LEN_EXTRA = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
const DIST_BASE = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073,
    4097, 6145, 8193, 12289, 16385, 24577];
const DIST_EXTRA = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13];
const CL_ORDER = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

/** Canonical Huffman table from code lengths: { counts[len], symbols[] }. */
function huffman(lengths) {
    const counts = new Uint16Array(16);
    lengths.forEach((l) => counts[l]++);
    counts[0] = 0;
    const offs = new Uint16Array(16);
    for (let i = 1; i < 16; i++) {
        offs[i] = offs[i - 1] + counts[i - 1];
    }
    const symbols = new Uint16Array(lengths.length);
    lengths.forEach((l, s) => {
        if (l) {
            symbols[offs[l]++] = s;
        }
    });
    return { counts, symbols };
}

let fixedTables = null;

export function inflateRawJs(input) {
    let out = new Uint8Array(Math.max(1024, input.length * 4));
    let outLen = 0;
    let pos = 0;
    let bitBuf = 0;
    let bitCnt = 0;
    const need = (n) => {
        if (outLen + n > out.length) {
            const bigger = new Uint8Array(Math.max(out.length * 2, outLen + n));
            bigger.set(out.subarray(0, outLen));
            out = bigger;
        }
    };
    const bits = (n) => {
        while (bitCnt < n) {
            if (pos >= input.length) {
                throw new Error('Unexpected end of compressed data');
            }
            bitBuf |= input[pos++] << bitCnt;
            bitCnt += 8;
        }
        const v = bitBuf & ((1 << n) - 1);
        bitBuf >>>= n;
        bitCnt -= n;
        return v;
    };
    const decode = (h) => {
        let code = 0;
        let first = 0;
        let index = 0;
        for (let len = 1; len < 16; len++) {
            code |= bits(1);
            const count = h.counts[len];
            if (code - first < count) {
                return h.symbols[index + code - first];
            }
            index += count;
            first = (first + count) << 1;
            code <<= 1;
        }
        throw new Error('Bad compressed data');
    };
    let last = 0;
    while (!last) {
        last = bits(1);
        const type = bits(2);
        if (type === 0) {
            bitBuf = 0;
            bitCnt = 0;
            const len = input[pos] | (input[pos + 1] << 8);
            pos += 4;
            need(len);
            out.set(input.subarray(pos, pos + len), outLen);
            outLen += len;
            pos += len;
            continue;
        }
        let lit;
        let dist;
        if (type === 1) {
            if (!fixedTables) {
                const l = new Array(288);
                l.fill(8, 0, 144).fill(9, 144, 256).fill(7, 256, 280).fill(8, 280, 288);
                fixedTables = { lit: huffman(l), dist: huffman(new Array(30).fill(5)) };
            }
            lit = fixedTables.lit;
            dist = fixedTables.dist;
        } else if (type === 2) {
            const nLit = bits(5) + 257;
            const nDist = bits(5) + 1;
            const nCode = bits(4) + 4;
            const cl = new Array(19).fill(0);
            for (let i = 0; i < nCode; i++) {
                cl[CL_ORDER[i]] = bits(3);
            }
            const clTable = huffman(cl);
            const lengths = [];
            while (lengths.length < nLit + nDist) {
                const sym = decode(clTable);
                if (sym < 16) {
                    lengths.push(sym);
                } else if (sym === 16) {
                    const prev = lengths[lengths.length - 1];
                    for (let r = bits(2) + 3; r > 0; r--) {
                        lengths.push(prev);
                    }
                } else {
                    for (let r = sym === 17 ? bits(3) + 3 : bits(7) + 11; r > 0; r--) {
                        lengths.push(0);
                    }
                }
            }
            lit = huffman(lengths.slice(0, nLit));
            dist = huffman(lengths.slice(nLit));
        } else {
            throw new Error('Bad compressed data');
        }
        for (;;) {
            const sym = decode(lit);
            if (sym < 256) {
                need(1);
                out[outLen++] = sym;
            } else if (sym === 256) {
                break;
            } else {
                const li = sym - 257;
                const len = LEN_BASE[li] + bits(LEN_EXTRA[li]);
                const di = decode(dist);
                const d = DIST_BASE[di] + bits(DIST_EXTRA[di]);
                need(len);
                for (let k = 0; k < len; k++, outLen++) {
                    out[outLen] = out[outLen - d];
                }
            }
        }
    }
    return out.slice(0, outLen);
}

/** UTF-8 decoder that works where TextDecoder isn't available. */
function utf8Decoder() {
    try {
        const d = new TextDecoder('utf-8');
        return { decode: (b) => d.decode(b) };
    } catch (e) {
        return {
            decode: (b) => {
                let s = '';
                for (let i = 0; i < b.length; i += 8192) {
                    s += String.fromCharCode.apply(null, b.subarray(i, i + 8192));
                }
                return decodeURIComponent(escape(s));
            }
        };
    }
}

/** Indexes a zip's central directory. Returns { read(name) → Promise<Uint8Array|null> }. */
function openZip(arrayBuffer) {
    const view = new DataView(arrayBuffer);
    const bytes = new Uint8Array(arrayBuffer);
    const decoder = utf8Decoder();
    const entries = {};
    let eocd = -1;
    for (let i = bytes.length - 22; i >= Math.max(0, bytes.length - 65557); i--) {
        if (view.getUint32(i, true) === 0x06054b50) {
            eocd = i;
            break;
        }
    }
    if (eocd >= 0) {
        const count = view.getUint16(eocd + 10, true);
        let p = view.getUint32(eocd + 16, true);
        for (let n = 0; n < count && view.getUint32(p, true) === 0x02014b50; n++) {
            const nameLen = view.getUint16(p + 28, true);
            const extraLen = view.getUint16(p + 30, true);
            const commentLen = view.getUint16(p + 32, true);
            entries[decoder.decode(bytes.subarray(p + 46, p + 46 + nameLen))] = {
                method: view.getUint16(p + 10, true),
                compSize: view.getUint32(p + 20, true),
                localOffset: view.getUint32(p + 42, true)
            };
            p += 46 + nameLen + extraLen + commentLen;
        }
    }
    return {
        async read(name) {
            const e = entries[name];
            if (!e) {
                return null;
            }
            const lNameLen = view.getUint16(e.localOffset + 26, true);
            const lExtraLen = view.getUint16(e.localOffset + 28, true);
            const start = e.localOffset + 30 + lNameLen + lExtraLen;
            const data = bytes.subarray(start, start + e.compSize);
            if (e.method === 0) {
                return data;
            }
            return e.method === 8 ? inflateRaw(data) : null;
        },
        async readText(name) {
            const data = await this.read(name);
            return data ? decoder.decode(data) : null;
        }
    };
}

// ------------------------------------------------------------------ xml helpers

function parseXml(xml) {
    return xml ? new DOMParser().parseFromString(xml, 'application/xml') : null;
}

function wAttr(el, name) {
    if (!el) {
        return null;
    }
    const v = el.getAttributeNS(W_NS, name);
    return v === '' || v === null ? el.getAttribute('w:' + name) : v;
}

function child(el, localName) {
    if (!el) {
        return null;
    }
    for (const c of el.children) {
        if (c.localName === localName) {
            return c;
        }
    }
    return null;
}

function descendants(el, localName) {
    return el ? Array.from(el.getElementsByTagNameNS('*', localName)) : [];
}

function num(v) {
    return v === null || v === undefined || v === '' ? null : Number(v);
}

function round(n) {
    return Math.round(n * 100) / 100;
}

function escapeHtml(s) {
    return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}

/** Relationship Id → target path (relative to word/) from a .rels file. */
function parseRels(xml) {
    const out = {};
    const doc = parseXml(xml);
    if (!doc) {
        return out;
    }
    for (const r of descendants(doc, 'Relationship')) {
        out[r.getAttribute('Id')] = { target: r.getAttribute('Target'), type: r.getAttribute('Type') || '' };
    }
    return out;
}

function partPath(target) {
    const t = target.replace(/^\.\//, '');
    return t.startsWith('/') ? t.slice(1) : 'word/' + t;
}

// ------------------------------------------------------------------ styles

function readSpacing(pPr) {
    const sp = child(pPr, 'spacing');
    const out = {};
    if (!sp) {
        return out;
    }
    const before = num(wAttr(sp, 'before'));
    const after = num(wAttr(sp, 'after'));
    const line = num(wAttr(sp, 'line'));
    const rule = wAttr(sp, 'lineRule');
    if (before !== null) {
        out.before = before / 20;
    }
    if (after !== null) {
        out.after = after / 20;
    }
    if (line !== null && (!rule || rule === 'auto')) {
        out.line = line / 240;
    }
    return out;
}

/** A paragraph's own tab stops: [{ pos (pt from the left margin), type }]. 'clear' removes an inherited stop. */
function readTabs(pPr) {
    const out = [];
    for (const t of child(pPr, 'tabs') ? child(pPr, 'tabs').children : []) {
        if (t.localName === 'tab') {
            const pos = num(wAttr(t, 'pos'));
            if (pos !== null) {
                out.push({ pos: pos / 20, type: wAttr(t, 'val') || 'left' });
            }
        }
    }
    return out;
}

/**
 * Font settings a run properties element sets (only the ones present): face (a name, or a theme
 * reference like '@major'), size in pt, bold, italic.
 */
function readRunFont(rPr) {
    const out = {};
    if (!rPr) {
        return out;
    }
    const fonts = child(rPr, 'rFonts');
    if (fonts) {
        const theme = wAttr(fonts, 'asciiTheme') || wAttr(fonts, 'hAnsiTheme');
        const face = wAttr(fonts, 'ascii') || wAttr(fonts, 'hAnsi');
        if (theme) {
            out.face = /^major/i.test(theme) ? '@major' : '@minor';
        } else if (face) {
            out.face = face;
        }
    }
    const sz = num(wAttr(child(rPr, 'sz'), 'val'));
    if (sz) {
        out.size = sz / 2;
    }
    const flag = (name) => {
        const el = child(rPr, name);
        return el ? !/^(0|false|off)$/i.test(wAttr(el, 'val') || '') : undefined;
    };
    if (flag('b') !== undefined) {
        out.bold = flag('b');
    }
    if (flag('i') !== undefined) {
        out.italic = flag('i');
    }
    return out;
}

/** Applies a list of stops (including 'clear') on top of inherited stops. */
function mergeTabs(inherited, own) {
    const byPos = new Map((inherited || []).map((t) => [t.pos, t]));
    for (const t of own || []) {
        if (t.type === 'clear') {
            byPos.delete(t.pos);
        } else {
            byPos.set(t.pos, t);
        }
    }
    return Array.from(byPos.values()).sort((a, b) => a.pos - b.pos);
}

function parseStyles(xml) {
    const doc = parseXml(xml);
    const root = doc.documentElement;
    const defaults = child(child(child(root, 'docDefaults'), 'pPrDefault'), 'pPr');
    const base = { before: 0, after: 0, line: 1, ...readSpacing(defaults) };
    const styles = {};
    let defaultStyleId = null;
    for (const s of root.children) {
        if (s.localName !== 'style' || wAttr(s, 'type') !== 'paragraph') {
            continue;
        }
        const id = wAttr(s, 'styleId');
        styles[id] = {
            id,
            name: wAttr(child(s, 'name'), 'val') || id,
            basedOn: wAttr(child(s, 'basedOn'), 'val'),
            own: readSpacing(child(s, 'pPr')),
            ownTabs: readTabs(child(s, 'pPr')),
            ownRun: readRunFont(child(s, 'rPr'))
        };
        if (wAttr(s, 'default') === '1') {
            defaultStyleId = id;
        }
    }
    const resolved = {};
    const resolvedTabs = {};
    const resolve = (id, depth = 0) => {
        if (!id || !styles[id] || depth > 20) {
            return { ...base };
        }
        if (!resolved[id]) {
            resolved[id] = { ...resolve(styles[id].basedOn, depth + 1), ...styles[id].own };
        }
        return resolved[id];
    };
    const resolveTabs = (id, depth = 0) => {
        if (!id || !styles[id] || depth > 20) {
            return [];
        }
        if (!resolvedTabs[id]) {
            resolvedTabs[id] = mergeTabs(resolveTabs(styles[id].basedOn, depth + 1), styles[id].ownTabs);
        }
        return resolvedTabs[id];
    };
    // Run font (face, size, bold, italic) per paragraph style, on top of the document defaults.
    const runBase = { size: 10, bold: false, italic: false, face: null, ...readRunFont(child(child(child(root, 'docDefaults'), 'rPrDefault'), 'rPr')) };
    const resolvedRun = {};
    const resolveRun = (id, depth = 0) => {
        if (!id || !styles[id] || depth > 20) {
            return { ...runBase };
        }
        if (!resolvedRun[id]) {
            resolvedRun[id] = { ...resolveRun(styles[id].basedOn, depth + 1), ...styles[id].ownRun };
        }
        return resolvedRun[id];
    };
    Object.keys(styles).forEach((id) => {
        resolve(id);
        resolveTabs(id);
        resolveRun(id);
    });
    return {
        styles,
        resolved,
        resolvedTabs,
        resolvedRun,
        runBase,
        defaultStyleId,
        normal: defaultStyleId ? resolved[defaultStyleId] : base
    };
}

function safeClass(id) {
    return CLASS_PREFIX + id.replace(/[^A-Za-z0-9_-]/g, '_');
}

// ------------------------------------------------------------------ paragraph layout

/** Combines style spacing with a paragraph's own indent/alignment into one inline style. */
function paragraphStyle(spacing, layout) {
    const parts = [];
    const left = layout && layout.left ? layout.left : 0;
    const right = layout && layout.right ? layout.right : 0;
    if (spacing) {
        parts.push(`margin:${round(spacing.before)}pt ${round(right)}pt ${round(spacing.after)}pt ${round(left)}pt`);
        parts.push(`line-height:${round(spacing.line * 1.15)}`);
    } else if (left || right) {
        parts.push(`margin-left:${round(left)}pt`, `margin-right:${round(right)}pt`);
    }
    if (layout && layout.textIndent) {
        parts.push(`text-indent:${round(layout.textIndent)}pt`);
    }
    if (layout && layout.align) {
        parts.push(`text-align:${layout.align}`);
    }
    // Word's text size (the PDF's base is 11pt). Blank lines take the size of their paragraph mark.
    if (layout && layout.size) {
        parts.push(`font-size:${layout.size}pt`);
    }
    return parts.join(';');
}

const ALIGN = { center: 'center', right: 'right', end: 'right', both: 'justify', justify: 'justify', distribute: 'justify' };

const TAB_TYPES = { left: 'l', start: 'l', center: 'c', right: 'r', end: 'r', decimal: 'd' };
const TAB_CODES = { l: 'left', c: 'center', r: 'right', d: 'decimal' };

function encodeStops(tabs) {
    return (tabs || [])
        .filter((t) => TAB_TYPES[t.type])
        .map((t) => TAB_TYPES[t.type] + round(t.pos))
        .join(';');
}

function decodeStops(s) {
    return (s || '')
        .split(';')
        .filter(Boolean)
        .map((t) => ({ type: TAB_CODES[t[0]] || 'left', pos: Number(t.slice(1)) }));
}

/**
 * docx: what the converter read from the matching Word paragraph: { tabs: its stops, targets: the stop
 * Word uses for each tab, in order, size: its text size in pt }.
 */
function encodeLayout(indent, alignment, docx) {
    const twip = (v) => (num(v) || 0) / 20;
    const left = twip(indent && indent.start);
    const right = twip(indent && indent.end);
    const textIndent = twip(indent && indent.firstLine) - twip(indent && indent.hanging);
    const align = ALIGN[alignment] || '';
    // Bar and list-number stops don't move text, so only these four types are kept.
    const stops = encodeStops(docx && docx.tabs);
    const targets = encodeStops(docx && docx.targets);
    const size = docx && docx.size && docx.size !== BODY_FONT_PT ? docx.size : '';
    // Spacing set on the paragraph itself (Word: beats the paragraph's style).
    const own = (docx && docx.spacing) || {};
    const sp = (k) => (own[k] === undefined ? '' : round(own[k]));
    const spacing = `${sp('before')},${sp('after')},${sp('line')}`;
    if (!left && !right && !textIndent && !align && !stops && !targets && !size && spacing === ',,') {
        return null;
    }
    return `${left},${right},${textIndent},${align},${stops},${targets},${size},${spacing}`;
}

function decodeLayout(s) {
    const [left, right, textIndent, align, stops, targets, size, before, after, line] = s.split(',');
    const spacing = {};
    [['before', before], ['after', after], ['line', line]].forEach(([k, v]) => {
        if (v !== undefined && v !== '') {
            spacing[k] = Number(v);
        }
    });
    return {
        spacing,
        left: Number(left),
        right: Number(right),
        textIndent: Number(textIndent),
        align,
        tabs: decodeStops(stops),
        targets: decodeStops(targets),
        size: size ? Number(size) : null
    };
}

// ------------------------------------------------------------------ tabs

const PDF_FONT = 'Helvetica, Arial, sans-serif';
const BODY_FONT_PT = 11;
let measureContext;

/** Width in pt of text in the PDF font (Helvetica; Arial has the same widths). */
function canvasMeasure(text, font) {
    if (measureContext === undefined) {
        try {
            measureContext = document.createElement('canvas').getContext('2d');
        } catch (e) {
            measureContext = null;
        }
    }
    if (!measureContext) {
        // No canvas: average Helvetica character width.
        return text.length * font.size * (font.bold ? 0.56 : 0.52);
    }
    measureContext.font = `${font.italic ? 'italic ' : ''}${font.bold ? 'bold ' : ''}${font.size}pt ${font.family || PDF_FONT}`;
    return measureContext.measureText(text).width * 0.75;
}

// Approximate width of common Word fonts relative to Helvetica/Arial, for when the browser doesn't have them.
const FONT_WIDTH = {
    calibri: 0.89,
    'calibri light': 0.87,
    cambria: 0.95,
    aptos: 0.95,
    'times new roman': 0.9,
    times: 0.9,
    georgia: 1.02,
    garamond: 0.86,
    'book antiqua': 0.95,
    'century gothic': 1.08,
    verdana: 1.12,
    tahoma: 0.97,
    'segoe ui': 0.97,
    'trebuchet ms': 0.97
};
const fontAvailable = {};

function hasFont(face) {
    if (fontAvailable[face] === undefined) {
        const probe = 'mmmmmmmmmmlliWW.,0';
        const fallback = canvasMeasure(probe, { size: 20, family: 'monospace' });
        fontAvailable[face] = !!measureContext && canvasMeasure(probe, { size: 20, family: `"${face}", monospace` }) !== fallback;
    }
    return fontAvailable[face];
}

/** Width in pt of text as Word lays it out: the Word font if the browser has it, else Helvetica scaled. */
function wordMeasure(text, font) {
    const face = (font.face || '').trim();
    if (!face || /^(arial|helvetica)$/i.test(face)) {
        return canvasMeasure(text, font);
    }
    if (hasFont(face)) {
        return canvasMeasure(text, { ...font, family: `"${face}", ${PDF_FONT}` });
    }
    return canvasMeasure(text, font) * (FONT_WIDTH[face.toLowerCase()] || 1);
}

let measureText = canvasMeasure;
let measureWordText = wordMeasure;

/** Replaces the text measurers (tests): pdf(text, font) and word(text, font). Pass nothing to restore. */
export function setTextMeasurer(pdf, word) {
    measureText = pdf || canvasMeasure;
    measureWordText = word || pdf || wordMeasure;
}

const ENTITIES = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: ' ', '#160': ' ' };

function decodeEntities(s) {
    return s.replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (m, e) => {
        if (ENTITIES[e.toLowerCase()] !== undefined) {
            return ENTITIES[e.toLowerCase()];
        }
        if (e[0] === '#') {
            const code = e[1] === 'x' || e[1] === 'X' ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10);
            return code === 160 ? ' ' : String.fromCodePoint(code);
        }
        return m;
    });
}

const VOID_TAGS = /^(br|img|hr|input|wbr)$/i;

/** The font in effect inside an opening tag, given the font outside it. */
function fontInside(tag, outer) {
    const name = (tag.match(/^<\s*([a-z0-9]+)/i) || [])[1].toLowerCase();
    const f = { ...outer };
    if (name === 'strong' || name === 'b') {
        f.bold = true;
    } else if (name === 'em' || name === 'i') {
        f.italic = true;
    } else if (name === 'sup' || name === 'sub') {
        f.size = outer.size * 0.75;
    }
    const style = (tag.match(/style="([^"]*)"/i) || [])[1] || '';
    if (/font-weight:\s*(bold|[6-9]00)/i.test(style)) {
        f.bold = true;
    }
    if (/font-style:\s*italic/i.test(style)) {
        f.italic = true;
    }
    const size = style.match(/font-size:\s*([\d.]+)pt/i);
    if (size) {
        f.size = Number(size[1]);
    }
    return f;
}

/** Next tab stop after x (pt), the way Word picks it. Returns { pos, type }. */
function nextStop(x, layout, defaultStop) {
    const eps = 0.01;
    const candidates = layout.tabs.filter((t) => t.pos > x + eps);
    // A hanging indent acts as a tab stop for the text before it.
    if (layout.textIndent < 0 && layout.left > x + eps) {
        candidates.push({ pos: layout.left, type: 'left' });
    }
    if (candidates.length) {
        return candidates.reduce((a, b) => (b.pos < a.pos ? b : a));
    }
    // Default stops repeat from the left margin, after any custom stops.
    const last = layout.tabs.length ? layout.tabs[layout.tabs.length - 1].pos : -Infinity;
    const from = Math.max(x, last);
    return { pos: (Math.floor((from + eps) / defaultStop) + 1) * defaultStop, type: 'left' };
}

/**
 * Sizes each tab in one paragraph's HTML so the text after it starts at the tab stop Word uses.
 * layout.targets holds the stop Word reached for each tab (worked out in Word's font and size, see
 * wordTabTargets); each spacer is then sized in the PDF font so the text lands on that stop. Without a
 * target, the next stop is picked here: the paragraph's own stops, then the document's default stops.
 * Positions are from the left margin. Text before a tab is measured as written, so a merge tag before
 * a tab is measured as the tag, not the merged value.
 */
export function layoutTabs(content, layout, defaultStop, baseSize = BODY_FONT_PT) {
    if (!content || content.indexOf('\t') === -1) {
        return content;
    }
    const lay = { left: 0, textIndent: 0, tabs: [], targets: [], ...(layout || {}) };
    const stop = defaultStop > 0 ? defaultStop : 36;

    // Flatten into tags, text pieces (with their font), tabs and line breaks.
    const items = [];
    const fonts = [{ size: baseSize, bold: false, italic: false }];
    for (const part of content.split(/(<[^>]*>)/)) {
        if (!part) {
            continue;
        }
        if (part[0] === '<') {
            const isClose = part[1] === '/';
            const name = (part.match(/^<\/?\s*([a-z0-9]+)/i) || [])[1] || '';
            if (/^br$/i.test(name)) {
                items.push({ kind: 'br', raw: part });
            } else if (/^img$/i.test(name)) {
                const w = (part.match(/width:\s*([\d.]+)px/i) || [])[1];
                items.push({ kind: 'tag', raw: part, width: w ? Number(w) * 0.75 : 0 });
            } else if (isClose) {
                if (fonts.length > 1) {
                    fonts.pop();
                }
                items.push({ kind: 'tag', raw: part, width: 0 });
            } else {
                if (!VOID_TAGS.test(name) && !/\/>$/.test(part)) {
                    fonts.push(fontInside(part, fonts[fonts.length - 1]));
                }
                items.push({ kind: 'tag', raw: part, width: 0 });
            }
            continue;
        }
        const font = fonts[fonts.length - 1];
        part.split('\t').forEach((text, i) => {
            if (i > 0) {
                items.push({ kind: 'tab' });
            }
            if (text) {
                items.push({ kind: 'text', raw: text, width: measureText(decodeEntities(text).replace(/­/g, ''), font) });
            }
        });
    }

    // Width of what follows a tab, up to the next tab or line break (for center/right/decimal stops).
    const followingWidth = (from, decimal) => {
        let w = 0;
        for (let k = from + 1; k < items.length; k++) {
            const it = items[k];
            if (it.kind === 'tab' || it.kind === 'br') {
                break;
            }
            if (decimal && it.kind === 'text') {
                const text = decodeEntities(it.raw);
                const dot = text.indexOf('.');
                if (dot !== -1) {
                    return w + (it.width * dot) / Math.max(1, text.length);
                }
            }
            w += it.width;
        }
        return w;
    };

    const lineStart = lay.left;
    let x = lay.left + lay.textIndent;
    let atLineStart = true;
    let tabIndex = 0;
    const out = [];
    items.forEach((it, k) => {
        if (it.kind === 'br') {
            x = lineStart;
            atLineStart = true;
            out.push(it.raw);
        } else if (it.kind === 'tab') {
            // Use the stop Word reached with its own font. If the PDF text is already past it, the tab
            // shrinks to nothing, so later tabs on the line still land on Word's stops.
            const target = lay.targets && lay.targets[tabIndex];
            tabIndex++;
            const s = target || nextStop(x, lay, stop);
            let width = s.pos - x;
            if (s.type === 'right' || s.type === 'decimal') {
                width -= followingWidth(k, s.type === 'decimal');
            } else if (s.type === 'center') {
                width -= followingWidth(k, false) / 2;
            }
            width = Math.max(0, width);
            out.push(`<span style="display:inline-block;width:${round(width)}pt"></span>`);
            x += width;
            atLineStart = false;
        } else if (it.kind === 'text') {
            // HTML drops spaces at the start of a line; Word keeps them.
            out.push(atLineStart ? it.raw.replace(/^ +/, (sp) => '&nbsp;'.repeat(sp.length)) : it.raw);
            x += it.width;
            atLineStart = false;
        } else {
            out.push(it.raw);
            x += it.width;
            if (it.width) {
                atLineStart = false;
            }
        }
    });
    return out.join('');
}

// ------------------------------------------------------------------ images

/** Size (px) and Word crop (fractions) for the drawing that contains an image. */
function drawingInfo(container) {
    const extent = descendants(container, 'extent')[0];
    const w = extent ? Math.round(Number(extent.getAttribute('cx')) / EMU_PER_PX) : null;
    const h = extent ? Math.round(Number(extent.getAttribute('cy')) / EMU_PER_PX) : null;
    const rect = descendants(container, 'srcRect')[0];
    const frac = (name) => {
        const v = rect ? Number(rect.getAttribute(name) || 0) : 0;
        return Math.max(0, v) / 100000;
    };
    const crop = { l: frac('l'), t: frac('t'), r: frac('r'), b: frac('b') };
    const hasCrop = crop.l + crop.t + crop.r + crop.b > 0 && crop.l + crop.r < 1 && crop.t + crop.b < 1;
    return { w, h, crop: hasCrop ? crop : null };
}

/** Applies Word's crop to the image pixels (Word only stores the crop as an instruction). */
async function cropImage(bytes, type, crop) {
    const bmp = await createImageBitmap(new Blob([bytes], { type }));
    const sx = Math.round(bmp.width * crop.l);
    const sy = Math.round(bmp.height * crop.t);
    const sw = Math.max(1, Math.round(bmp.width * (1 - crop.l - crop.r)));
    const sh = Math.max(1, Math.round(bmp.height * (1 - crop.t - crop.b)));
    const canvas = document.createElement('canvas');
    canvas.width = sw;
    canvas.height = sh;
    canvas.getContext('2d').drawImage(bmp, sx, sy, sw, sh, 0, 0, sw, sh);
    const blob = await new Promise((resolve) => canvas.toBlob(resolve, 'image/png'));
    if (!blob) {
        throw new Error('crop failed');
    }
    return new Uint8Array(await blob.arrayBuffer());
}

/**
 * Crops an image to match Word and returns { bytes, type, style } where style sizes it as in Word.
 * If cropping isn't possible, the original is used at Word's width with its natural aspect ratio,
 * so it may show extra space but is never stretched.
 */
export async function prepareImage(bytes, type, info) {
    if (!info) {
        return { bytes, type, style: '' };
    }
    const sized = info.w && info.h ? `width:${info.w}px;height:${info.h}px` : '';
    if (!info.crop) {
        return { bytes, type, style: sized };
    }
    try {
        return { bytes: await cropImage(bytes, type, info.crop), type: 'image/png', style: sized };
    } catch (e) {
        return { bytes, type, style: info.w ? `width:${info.w}px;height:auto` : '' };
    }
}

function imgTag(src, style) {
    return style ? `<img src="${src}" style="${style}" alt=""/>` : `<img src="${src}" alt=""/>`;
}

// ------------------------------------------------------------------ header / footer

/** Minimal converter for header/footer parts: paragraphs, runs (bold/italic/size), tabs, breaks, images. */
async function convertPart(zip, partName, uploadImage, warn) {
    const xml = await zip.readText(partName);
    const doc = parseXml(xml);
    if (!doc) {
        return { html: '', height: 0 };
    }
    const relsName = partName.replace(/^word\//, 'word/_rels/') + '.rels';
    const rels = parseRels(await zip.readText(relsName));
    const html = [];
    const heights = [];
    for (const p of descendants(doc, 'p')) {
        let lineIn = (11 * 1.15) / 72;
        let imageIn = 0;
        const pPr = child(p, 'pPr');
        const ind = child(pPr, 'ind');
        const layout = encodeLayout(
            ind && {
                start: wAttr(ind, 'start') || wAttr(ind, 'left'),
                end: wAttr(ind, 'end') || wAttr(ind, 'right'),
                firstLine: wAttr(ind, 'firstLine'),
                hanging: wAttr(ind, 'hanging')
            },
            wAttr(child(pPr, 'jc'), 'val')
        );
        const inner = [];
        for (const r of descendants(p, 'r')) {
            const rPr = child(r, 'rPr');
            const css = [];
            if (child(rPr, 'b') && wAttr(child(rPr, 'b'), 'val') !== '0') {
                css.push('font-weight:bold');
            }
            if (child(rPr, 'i') && wAttr(child(rPr, 'i'), 'val') !== '0') {
                css.push('font-style:italic');
            }
            const sz = num(wAttr(child(rPr, 'sz'), 'val'));
            if (sz) {
                css.push(`font-size:${sz / 2}pt`);
                lineIn = Math.max(lineIn, ((sz / 2) * 1.15) / 72);
            }
            let text = '';
            for (const c of r.children) {
                if (c.localName === 't') {
                    text += escapeHtml(c.textContent.replace(/\u00AD/g, ''));
                } else if (c.localName === 'tab') {
                    text += '\t';
                } else if (c.localName === 'br') {
                    text += '<br/>';
                }
            }
            if (text) {
                inner.push(css.length ? `<span style="${css.join(';')}">${text}</span>` : text);
            }
            for (const blip of descendants(r, 'blip')) {
                const rid = blip.getAttributeNS(R_NS, 'embed') || blip.getAttribute('r:embed');
                const rel = rels[rid];
                if (!rel) {
                    continue;
                }
                try {
                    const path = partPath(rel.target);
                    const data = await zip.read(path);
                    const ext = path.split('.').pop().toLowerCase();
                    const type = ext === 'jpg' || ext === 'jpeg' ? 'image/jpeg' : 'image/' + ext;
                    if (data) {
                        const info = drawingInfo(r);
                        if (info.h) {
                            imageIn = Math.max(imageIn, info.h / 96);
                        }
                        const img = await prepareImage(data, type, info);
                        const src = await uploadImage(img.bytes, img.type);
                        if (src) {
                            inner.push(imgTag(src, img.style));
                        }
                    }
                } catch (e) {
                    warn(`Could not copy an image from the Word header or footer: ${e.message || e}`);
                }
            }
        }
        const body = inner.join('');
        const style = paragraphStyle({ before: 0, after: 0, line: 1 }, layout ? decodeLayout(layout) : null);
        html.push(`<p style="${style}">${body.replace(/^\s*$/, '&nbsp;')}</p>`);
        // Rough line count for text: ~95 characters per line at 11pt across a 6.5in column.
        const textLen = body.replace(/<[^>]*>/g, '').length;
        const lines = Math.max(1, Math.ceil(textLen / 95));
        heights.push(Math.max(imageIn, lineIn * lines));
    }
    // Drop trailing blank paragraphs Word leaves at the end of headers and footers.
    while (html.length && /<p[^>]*>&nbsp;<\/p>$/.test(html[html.length - 1])) {
        html.pop();
        heights.pop();
    }
    return { html: html.join(''), height: heights.reduce((a, b) => a + b, 0) };
}

// ------------------------------------------------------------------ page layout

export const PAGE_CSS_MARKER = '/* Page layout from Word */';

/**
 * Word puts the header 'header' inches from the top and starts the body below the larger of the top
 * margin and the header's bottom (same for the footer). The PDF does the same with running elements
 * in the page margin boxes.
 */
function buildPageCss(mar, headerHeight, footerHeight, hasHeader, pgSz) {
    const inch = (v, dflt) => {
        const n = num(wAttr(mar, v));
        return (n === null ? dflt : n) / 1440;
    };
    // Word's page size, so the text column is as wide as in Word (Letter is the PDF default).
    const pageW = num(wAttr(pgSz, 'w'));
    const pageH = num(wAttr(pgSz, 'h'));
    const isLetter = pageW && pageH && Math.abs(pageW - 12240) < 20 && Math.abs(pageH - 15840) < 20;
    const size = pageW && pageH && !isLetter ? ` size: ${round(pageW / 1440)}in ${round(pageH / 1440)}in;` : '';
    const headerDist = inch('header', 720);
    const footerDist = inch('footer', 720);
    const top = Math.max(inch('top', 1440), headerHeight ? headerDist + headerHeight : 0);
    const bottom = Math.max(inch('bottom', 1440), footerHeight ? footerDist + footerHeight : 0);
    const lines = [PAGE_CSS_MARKER];
    if (hasHeader) {
        lines.push('.epdf-header { position: running(epdfHeader); margin: 0; }');
    }
    lines.push(`@page {${size} margin: ${round(top)}in ${round(inch('right', 1440))}in ${round(bottom)}in ${round(inch('left', 1440))}in;`);
    if (hasHeader) {
        lines.push(`  @top-center { content: element(epdfHeader); vertical-align: top; padding-top: ${round(headerDist)}in; }`);
    }
    lines.push(`  @bottom-center { content: element(epdfFooter); vertical-align: bottom; padding-bottom: ${round(footerDist)}in; }`);
    lines.push('}');
    return lines.join('\n');
}

// ------------------------------------------------------------------ table geometry

const DEFAULT_CELL_MARGIN = { top: 0, bottom: 0, left: 108, right: 108 }; // Word's defaults, in twips

function directChildren(el, localName) {
    return el ? Array.from(el.children).filter((c) => c.localName === localName) : [];
}

function readMargins(el, fallback) {
    if (!el) {
        return fallback;
    }
    const side = (names, dflt) => {
        for (const n of names) {
            const v = num(wAttr(child(el, n), 'w'));
            if (v !== null && !Number.isNaN(v)) {
                return v;
            }
        }
        return dflt;
    };
    return {
        top: side(['top'], fallback.top),
        bottom: side(['bottom'], fallback.bottom),
        left: side(['left', 'start'], fallback.left),
        right: side(['right', 'end'], fallback.right)
    };
}

/** Paragraph spacing a table style gives the paragraphs inside it (Word: table style beats document defaults). */
function tableStyleSpacing(stylesXml, styleId) {
    const out = {};
    const seen = new Set();
    let id = styleId;
    while (id && stylesXml && !seen.has(id)) {
        seen.add(id);
        const style = descendants(stylesXml, 'style').find((st) => wAttr(st, 'styleId') === id);
        if (!style) {
            break;
        }
        const sp = readSpacing(child(style, 'pPr'));
        Object.keys(sp).forEach((k) => {
            if (out[k] === undefined) {
                out[k] = sp[k];
            }
        });
        id = wAttr(child(style, 'basedOn'), 'val');
    }
    return out;
}

/** Spacing for each paragraph in a cell: its own spacing, else the table style's (unless Normal sets it). */
function cellParagraphs(tc, tableSpacing, normalSpacing) {
    const paras = directChildren(tc, 'p');
    const plain = paras.every((p) => {
        const pPr = child(p, 'pPr');
        return !child(pPr, 'pStyle') && !child(pPr, 'numPr');
    });
    if (!plain || !Object.keys(tableSpacing).length) {
        return null;
    }
    return paras.map((p) => {
        const own = readSpacing(child(p, 'pPr'));
        const fix = {};
        ['before', 'after', 'line'].forEach((k) => {
            if (own[k] !== undefined) {
                fix[k] = own[k];   // the paragraph's own spacing always wins
            } else if (normalSpacing[k] === undefined && tableSpacing[k] !== undefined) {
                fix[k] = tableSpacing[k];
            }
        });
        return fix;
    });
}

/** Column widths, row heights and cell margins of one w:tbl (twips). Cells mammoth drops (vMerge continuations) are skipped. */
function tableGeometry(tbl, stylesXml) {
    const tblPr = child(tbl, 'tblPr');
    const tableSpacing = tableStyleSpacing(stylesXml, wAttr(child(tblPr, 'tblStyle'), 'val'));
    // The default paragraph style (Normal) beats table styles, so its own spacing stays.
    const normal = descendants(stylesXml, 'style').find((st) => wAttr(st, 'type') === 'paragraph' && wAttr(st, 'default') === '1');
    const normalSpacing = normal ? tableStyleSpacing(stylesXml, wAttr(normal, 'styleId')) : {};
    const grid = directChildren(child(tbl, 'tblGrid'), 'gridCol').map((g) => num(wAttr(g, 'w')) || 0);
    const cellMar = readMargins(child(tblPr, 'tblCellMar'), DEFAULT_CELL_MARGIN);
    const rows = directChildren(tbl, 'tr').map((tr) => {
        const trPr = child(tr, 'trPr');
        const h = child(trPr, 'trHeight');
        const before = num(wAttr(child(trPr, 'gridBefore'), 'val')) || 0;
        const cells = directChildren(tr, 'tc')
            .map((tc) => {
                const tcPr = child(tc, 'tcPr');
                const vMerge = child(tcPr, 'vMerge');
                return {
                    paras: cellParagraphs(tc, tableSpacing, normalSpacing),
                    span: num(wAttr(child(tcPr, 'gridSpan'), 'val')) || 1,
                    mar: readMargins(child(tcPr, 'tcMar'), cellMar),
                    dropped: !!vMerge && wAttr(vMerge, 'val') !== 'restart'
                };
            });
        return { height: h ? num(wAttr(h, 'val')) : null, before, cells };
    });
    return { grid, indent: num(wAttr(child(tblPr, 'tblInd'), 'w')), rows };
}

const pt = (twips) => round(twips / 20);

/** Puts table-style spacing into a converted paragraph's margin and line-height (same units as paragraphStyle). */
function applySpacingFix(attrs, fix) {
    const m = attrs.match(/\sstyle="([^"]*)"/i);
    let style = m ? m[1] : '';
    const margin = style.match(/margin:([\d.]+)pt ([\d.]+)pt ([\d.]+)pt ([\d.]+)pt/);
    const parts = margin ? margin.slice(1).map(Number) : [0, 0, 0, 0];
    if (fix.before !== undefined) parts[0] = fix.before;
    if (fix.after !== undefined) parts[2] = fix.after;
    const marginCss = `margin:${parts.map((v) => round(v) + 'pt').join(' ')}`;
    style = margin ? style.replace(margin[0], marginCss) : `${marginCss};${style}`;
    if (fix.line !== undefined) {
        const lh = `line-height:${round(fix.line * 1.15)}`;
        style = /line-height:[\d.]+/.test(style) ? style.replace(/line-height:[\d.]+/, lh) : `${style};${lh}`;
    }
    return m ? attrs.replace(m[0], ` style="${style}"`) : `${attrs} style="${style}"`;
}

function addStyle(attrs, style) {
    if (/\sstyle="/i.test(attrs)) {
        return attrs.replace(/\sstyle="([^"]*)"/i, (m, s) => ` style="${style}${s}"`);
    }
    return `${attrs} style="${style}"`;
}

/**
 * Gives mammoth's tables Word's column widths, row heights and cell margins, so label sheets and
 * form-like layouts keep their exact positions. Tables are matched to w:tbl elements in document order.
 */
export function applyTableLayout(html, docXml, stylesXml) {
    const body = docXml ? descendants(docXml, 'body')[0] : null;
    const tables = descendants(body, 'tbl').map((t) => tableGeometry(t, stylesXml));
    const htmlCount = ((html || '').match(/<table\b/gi) || []).length;
    if (!tables.length || tables.length !== htmlCount) {
        return html;
    }
    let tableIndex = -1;
    const stack = [];
    return html.replace(/<(\/?)(table|tr|td|th|p)\b([^>]*)>/gi, (m, close, tagName, attrs) => {
        const tag = tagName.toLowerCase();
        if (tag === 'p') {
            const top = stack[stack.length - 1];
            const cell = !close && top && top.cellInfo;
            if (!cell || !cell.paras) {
                return m;
            }
            const fix = cell.paras[top.para++];
            return fix ? `<p${applySpacingFix(attrs, fix)}>` : m;
        }
        if (close) {
            if (tag === 'table') {
                stack.pop();
            }
            return m;
        }
        if (tag === 'table') {
            tableIndex++;
            const geo = tables[tableIndex];
            stack.push({ geo, row: -1, cell: -1, col: 0, cellInfo: null, para: 0 });
            if (!geo.grid.length) {
                return m;
            }
            const width = geo.grid.reduce((a, b) => a + b, 0);
            let style = `table-layout:fixed;width:${pt(width)}pt;`;
            if (geo.indent) {
                style += `margin-left:${pt(geo.indent)}pt;`;
            }
            const cols = geo.grid.map((w) => `<col style="width:${pt(w)}pt">`).join('');
            return `<table${addStyle(attrs, style)}><colgroup>${cols}</colgroup>`;
        }
        const top = stack[stack.length - 1];
        if (!top || !top.geo.grid.length) {
            return m;
        }
        if (tag === 'tr') {
            top.row++;
            top.cell = -1;
            const r = top.geo.rows[top.row];
            top.col = r ? r.before : 0;
            return m;
        }
        // td / th
        const r = top.geo.rows[top.row];
        if (!r) {
            return m;
        }
        let c;
        do {
            top.cell++;
            c = r.cells[top.cell];
            if (c && c.dropped) {
                top.col += c.span;
            }
        } while (c && c.dropped);
        top.cellInfo = c || null;
        top.para = 0;
        if (!c) {
            return m;
        }
        const width = top.geo.grid.slice(top.col, top.col + c.span).reduce((a, b) => a + b, 0);
        top.col += c.span;
        const contentWidth = Math.max(0, width - c.mar.left - c.mar.right);
        let style = `width:${pt(contentWidth)}pt;padding:${pt(c.mar.top)}pt ${pt(c.mar.right)}pt ${pt(c.mar.bottom)}pt ${pt(c.mar.left)}pt;`;
        if (r.height) {
            style += `height:${pt(Math.max(0, r.height - c.mar.top - c.mar.bottom))}pt;`;
        }
        return `<${tagName}${addStyle(attrs, style)}>`;
    });
}

// ------------------------------------------------------------------ paragraph matching

/** Text of a Word paragraph as mammoth sees it: runs' text, tabs and breaks (not tab stop definitions). */
function docxParagraphText(p) {
    let text = '';
    for (const r of descendants(p, 'r')) {
        for (const c of r.children) {
            if (c.localName === 't') {
                text += c.textContent;
            } else if (c.localName === 'tab') {
                text += '\t';
            }
        }
    }
    return text;
}

/**
 * The tab stop Word uses for each tab in a paragraph, worked out with the paragraph's own fonts and
 * sizes (the PDF uses different ones, so its text can be wider or narrower than Word's).
 */
function wordTabTargets(p, tabs, styleRun, themeFonts, defaultStop) {
    const pPr = child(p, 'pPr');
    const ind = child(pPr, 'ind');
    const twip = (v) => (num(v) || 0) / 20;
    const lay = {
        left: twip(wAttr(ind, 'start') || wAttr(ind, 'left')),
        textIndent: twip(wAttr(ind, 'firstLine')) - twip(wAttr(ind, 'hanging')),
        tabs
    };
    const pieces = [];
    for (const r of descendants(p, 'r')) {
        const f = { ...styleRun, ...readRunFont(child(r, 'rPr')) };
        const face = f.face === '@major' ? themeFonts.major : f.face === '@minor' ? themeFonts.minor : f.face;
        const font = { size: f.size || 10, bold: !!f.bold, italic: !!f.italic, face };
        for (const c of r.children) {
            if (c.localName === 't') {
                pieces.push({ kind: 'text', width: measureWordText(c.textContent.replace(/­/g, ''), font) });
            } else if (c.localName === 'tab') {
                pieces.push({ kind: 'tab' });
            } else if (c.localName === 'br' || c.localName === 'cr') {
                pieces.push({ kind: 'br' });
            }
        }
    }
    const following = (from) => {
        let w = 0;
        for (let k = from + 1; k < pieces.length && pieces[k].kind === 'text'; k++) {
            w += pieces[k].width;
        }
        return w;
    };
    const targets = [];
    let x = lay.left + lay.textIndent;
    pieces.forEach((piece, k) => {
        if (piece.kind === 'br') {
            x = lay.left;
        } else if (piece.kind === 'text') {
            x += piece.width;
        } else {
            const s = nextStop(x, lay, defaultStop);
            targets.push(s);
            const w = following(k);
            // Right/decimal text ends at the stop and centered text is centered on it (decimal ≈ right here).
            x = s.type === 'right' || s.type === 'decimal' ? Math.max(x, s.pos - w) : s.type === 'center' ? Math.max(x, s.pos - w / 2) : s.pos;
        }
    });
    return targets;
}

/**
 * A paragraph's text size in pt as Word shows it: the size most of its text uses, or for a blank
 * line, the size of the paragraph mark (which sets that line's height in Word).
 */
function paragraphSize(p, styleRun) {
    const base = (styleRun && styleRun.size) || 10;
    const chars = {};
    for (const r of descendants(p, 'r')) {
        const size = readRunFont(child(r, 'rPr')).size || base;
        const len = descendants(r, 't').reduce((n, t) => n + t.textContent.length, 0);
        if (len) {
            chars[size] = (chars[size] || 0) + len;
        }
    }
    const sizes = Object.keys(chars);
    if (sizes.length) {
        return Number(sizes.reduce((a, b) => (chars[b] > chars[a] ? b : a)));
    }
    return readRunFont(child(child(p, 'pPr'), 'rPr')).size || base;
}

function mammothParagraphText(node) {
    if (!node) {
        return '';
    }
    if (node.type === 'text') {
        return node.value || '';
    }
    if (node.type === 'tab') {
        return '\t';
    }
    return (node.children || []).map(mammothParagraphText).join('');
}

function normalizeText(s) {
    return (s || '').replace(/[\s­]+/g, '');
}

// ------------------------------------------------------------------ public API

/** Fix-it steps for a .docx part that couldn't be read. Lightning Locker is the usual cause. */
function readFixHint() {
    let locker = false;
    try {
        locker = String(window).indexOf('SecureWindow') !== -1;
    } catch (e) {
        locker = false;
    }
    const lws = locker
        ? ' This org uses Lightning Locker: an admin can turn on "Use Lightning Web Security for Lightning web components and Aura components" in Setup → Session Settings, then upload the file again.'
        : '';
    return `${lws} ${locker ? 'Or open' : 'Open'} the file in Word, use Save As → Word Document (.docx), and upload it again. If it still happens, contact support.`;
}

/**
 * Reads a .docx and returns what the builder needs around mammoth:
 *   styleMap           mammoth style map lines (Word style → marker class)
 *   transformParagraph function for mammoth.transforms.paragraph (adds indent/alignment markers)
 *   bodyImage(index)   size/crop info for the index-th image in the body, in document order
 *   finish(html, uploadImage) → Promise<{ html, pageCss, warnings }>
 * uploadImage(bytes: Uint8Array, contentType) must resolve to an image URL.
 */
export async function analyzeDocx(arrayBuffer) {
    let zip = null;
    let styles = null;
    let readError = null;
    try {
        zip = openZip(arrayBuffer);
        styles = parseStyles(await zip.readText('word/styles.xml'));
    } catch (e) {
        styles = null;
        readError = e;
    }

    const styleMap = [];
    const classStyles = {};
    if (styles) {
        Object.values(styles.styles).forEach((s) => {
            if (SKIP_STYLE.test(s.name)) {
                return;
            }
            const cls = safeClass(s.id);
            classStyles[cls] = styles.resolved[s.id];
            styleMap.push(`p[style-name='${s.name.replace(/'/g, "\\'")}'] => p.${cls}:fresh`);
        });
    }
    const normal = styles ? styles.normal : null;

    // Body images in document order, so the builder can crop/size what mammoth hands it.
    let bodyImages = [];
    try {
        const docXml = zip ? parseXml(await zip.readText('word/document.xml')) : null;
        bodyImages = descendants(docXml, 'drawing')
            .filter((d) => descendants(d, 'blip').length)
            .map((d) => drawingInfo(d));
    } catch (e) {
        bodyImages = [];
    }
    const bodyImage = (index) => bodyImages[index] || null;

    // Word's default tab interval, and each body paragraph's text and tab stops (mammoth doesn't read stops).
    let defaultTabStop = 36;
    let bodyParagraphs = [];
    try {
        const settings = zip ? parseXml(await zip.readText('word/settings.xml')) : null;
        const dts = num(wAttr(descendants(settings, 'defaultTabStop')[0], 'val'));
        if (dts) {
            defaultTabStop = dts / 20;
        }
    } catch (e) {
        defaultTabStop = 36;
    }
    const themeFonts = { major: null, minor: null };
    try {
        const theme = zip ? parseXml(await zip.readText('word/theme/theme1.xml')) : null;
        const face = (kind) => {
            const latin = descendants(descendants(theme, kind)[0], 'latin')[0];
            return latin ? latin.getAttribute('typeface') : null;
        };
        themeFonts.major = face('majorFont');
        themeFonts.minor = face('minorFont');
    } catch (e) {
        // No theme: theme-font runs are measured in Helvetica.
    }
    try {
        const docXml = zip ? parseXml(await zip.readText('word/document.xml')) : null;
        const body = descendants(docXml, 'body')[0];
        bodyParagraphs = descendants(body, 'p').map((p) => {
            const pPr = child(p, 'pPr');
            const styleId = wAttr(child(pPr, 'pStyle'), 'val') || (styles && styles.defaultStyleId);
            const inherited = styles && styleId ? styles.resolvedTabs[styleId] || [] : [];
            const tabs = mergeTabs(inherited, readTabs(pPr));
            const text = docxParagraphText(p);
            const styleRun = styles ? (styleId && styles.resolvedRun[styleId]) || styles.runBase : { size: 10 };
            let targets = [];
            if (text.indexOf('\t') !== -1) {
                try {
                    targets = wordTabTargets(p, tabs, styleRun, themeFonts, defaultTabStop);
                } catch (e) {
                    targets = [];
                }
            }
            return { text, tabs, targets, size: paragraphSize(p, styleRun), spacing: readSpacing(pPr) };
        });
    } catch (e) {
        bodyParagraphs = [];
    }
    // mammoth visits paragraphs in document order; match on text so skipped paragraphs can't shift stops.
    let paragraphCursor = 0;
    const tabsFor = (p) => {
        const text = normalizeText(mammothParagraphText(p));
        for (let j = paragraphCursor; j < bodyParagraphs.length && j < paragraphCursor + 50; j++) {
            if (normalizeText(bodyParagraphs[j].text) === text) {
                paragraphCursor = j + 1;
                return bodyParagraphs[j];
            }
        }
        return null;
    };

    const transformParagraph = (original) => {
        const docx = tabsFor(original);
        // Runs sized differently from their paragraph keep their own size.
        const paraSize = (docx && docx.size) || BODY_FONT_PT;
        const sizeRuns = (node) => {
            if (!node || !node.children) {
                return node;
            }
            const children = node.children.map(sizeRuns);
            if (node.type === 'run' && node.fontSize && node.fontSize !== paraSize) {
                return {
                    ...node,
                    children: [
                        { type: 'text', value: SIZE_START + node.fontSize + MARK_END },
                        ...children,
                        { type: 'text', value: SIZE_END }
                    ]
                };
            }
            return { ...node, children };
        };
        const p = sizeRuns(original);
        const code = encodeLayout(p.indent, p.alignment, docx);
        if (!code) {
            return p;
        }
        const marker = {
            type: 'run',
            children: [{ type: 'text', value: MARK_START + code + MARK_END }],
            styleId: null,
            styleName: null,
            isBold: false,
            isUnderline: false,
            isItalic: false,
            isStrikethrough: false,
            isAllCaps: false,
            isSmallCaps: false,
            verticalAlignment: 'baseline',
            font: null,
            fontSize: null,
            highlight: null
        };
        return { ...p, children: [marker, ...p.children] };
    };

    const finish = async (html, uploadImage) => {
        const warnings = [];
        const warn = (m) => warnings.push(m);
        if (readError) {
            warn(`Word's layout (spacing, tab stops, margins) couldn't be read, so only the text was kept.${readFixHint()}`);
        }
        const markStart = MARK_START.replace(/[[\]]/g, '\\$&');
        const markEnd = MARK_END.replace(/[[\]]/g, '\\$&');
        const tagRe = new RegExp(`<(p|li|h[1-6])((?:\\s[^>]*)?)>(${markStart}([^\\]]*)${markEnd})?`, 'g');

        const layouts = [];
        let out = (html || '')
            .split(SIZE_END)
            .join('</span>')
            .replace(new RegExp(`${SIZE_START.replace(/[[\]]/g, '\\$&')}([\\d.]+)${markEnd}`, 'g'), '<span style="font-size:$1pt">');
        out = out.replace(tagRe, (m, tag, attrs, mark, code) => {
            const cls = (attrs.match(/class="([^"]+)"/) || [])[1];
            const layout = code ? decodeLayout(code) : null;
            let spacing = null;
            let ref = '';
            if (tag === 'p') {
                spacing = cls && classStyles[cls] ? classStyles[cls] : cls ? null : normal;
                if (layout && Object.keys(layout.spacing).length) {
                    spacing = { before: 0, after: 0, line: 1, ...(normal || {}), ...(spacing || {}), ...layout.spacing };
                }
                // Left-aligned paragraphs get Word tab stops below; the reference is removed there.
                if (!layout || !layout.align) {
                    ref = ` data-epdf-p="${layouts.length}"`;
                    layouts.push(layout);
                }
            }
            const style = paragraphStyle(spacing, layout);
            const keep = cls && !classStyles[cls] ? ` class="${cls}"` : '';
            return style ? `<${tag}${ref}${keep} style="${style}">` : `<${tag}${ref}${keep}>`;
        });
        out = out.split(MARK_START).join('').split(MARK_END).join('');
        out = out.replace(/<p data-epdf-p="(\d+)"([^>]*)>([\s\S]*?)<\/p>/g, (m, i, attrs, content) => {
            try {
                const layout = layouts[Number(i)];
                return `<p${attrs}>${layoutTabs(content, layout, defaultTabStop, (layout && layout.size) || BODY_FONT_PT)}</p>`;
            } catch (e) {
                return `<p${attrs}>${content}</p>`;
            }
        });

        let header = '';
        let footer = '';
        let pageCss = '';
        if (zip) {
            try {
                const docXml = parseXml(await zip.readText('word/document.xml'));
                try {
                    out = applyTableLayout(out, docXml, parseXml(await zip.readText('word/styles.xml')));
                } catch (e) {
                    warn('Table column widths and row heights could not be read, so tables use automatic sizes.');
                }
                const rels = parseRels(await zip.readText('word/_rels/document.xml.rels'));
                const sects = descendants(docXml, 'sectPr');
                const sect = sects[sects.length - 1];
                const refFor = (kind) => {
                    const refs = descendants(sect, kind + 'Reference');
                    const ref = refs.find((r) => wAttr(r, 'type') === 'default') || refs[0];
                    const rid = ref && (ref.getAttributeNS(R_NS, 'id') || ref.getAttribute('r:id'));
                    return rid && rels[rid] ? partPath(rels[rid].target) : null;
                };
                const headerPart = refFor('header');
                const footerPart = refFor('footer');
                let headerHeight = 0;
                let footerHeight = 0;
                if (headerPart) {
                    const part = await convertPart(zip, headerPart, uploadImage, warn);
                    header = part.html;
                    headerHeight = part.height;
                }
                if (footerPart) {
                    const part = await convertPart(zip, footerPart, uploadImage, warn);
                    footer = part.html;
                    footerHeight = part.height;
                }
                pageCss = buildPageCss(child(sect, 'pgMar'), header ? headerHeight : 0, footer ? footerHeight : 0, !!header, child(sect, 'pgSz'));
            } catch (e) {
                warn(`The Word header, footer, or page margins couldn't be read, so they were skipped.${readFixHint()} You can also add the header under Custom CSS and HTML.`);
            }
        }

        // The footer goes first: the PDF engine shows a running footer from the page where it appears
        // onward. Previews move it to the bottom with CSS.
        if (footer) {
            out = `<div class="epdf-footer">${footer}</div>` + out;
        }
        if (header) {
            out = `<div class="epdf-header">${header}</div>` + out;
        }
        return { html: out, pageCss, warnings };
    };

    return { styleMap, transformParagraph, bodyImage, finish };
}

/**
 * Tabs that finish() didn't place (lists, headings, centered text, header/footer) become a fixed 0.5in
 * spacer, and runs of spaces keep their width
 * (HTML would collapse them). Only text between tags is touched. Applied after blank-line handling.
 */
export function expandTabs(html) {
    return (html || '')
        .split(/(<[^>]*>)/)
        .map((part) =>
            part.startsWith('<')
                ? part
                : part
                      .replace(/\u00AD|&shy;/g, '')
                      .replace(/\t/g, '<span style="display:inline-block;width:0.5in"></span>')
                      .replace(/ {2,}/g, (spaces) => '&nbsp;'.repeat(spaces.length - 1) + ' ')
        )
        .join('');
}
