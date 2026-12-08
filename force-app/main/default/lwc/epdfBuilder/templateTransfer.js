/**
 * Template export/import file format. Field names are the Builder's own (name, rootObject, ...),
 * not Salesforce API names, so a file works in any org and across package namespaces.
 * Images are embedded so they survive a move to another org.
 */
export const FORMAT = 'empowered-pdf-templates';
export const FORMAT_VERSION = 1;

export const TRANSFER_FIELDS = [
    'name', 'rootObject', 'active', 'description', 'body', 'pageCss', 'fileNamePattern',
    'loopConfig', 'recipientField', 'emailSubject', 'emailBody', 'orgWideEmailAddress'
];

const IMAGE_RE = /\/sfc\/servlet\.shepherd\/version\/download\/(068[A-Za-z0-9]{12}(?:[A-Za-z0-9]{3})?)/g;
const IMAGE_URL = '/sfc/servlet.shepherd/version/download/';

/** ContentVersion Ids of the images a template's HTML and CSS point to. */
export function imageIdsIn(tpl) {
    const ids = new Set();
    TRANSFER_FIELDS.forEach((f) => {
        const v = tpl[f];
        if (typeof v === 'string') {
            for (const m of v.matchAll(IMAGE_RE)) {
                ids.add(m[1]);
            }
        }
    });
    return [...ids];
}

/** Copies only the transferable fields, dropping the record Id. */
export function toTransfer(tpl, images) {
    const out = {};
    TRANSFER_FIELDS.forEach((f) => {
        const v = tpl[f];
        out[f] = v === undefined || v === null ? (f === 'active' ? true : '') : v;
    });
    out.images = images || [];
    return out;
}

export function buildFile(templates) {
    return JSON.stringify(
        { format: FORMAT, version: FORMAT_VERSION, exportedAt: new Date().toISOString(), templates },
        null,
        2
    );
}

/** Parses an export file. Throws an Error with a readable message when it isn't one. */
export function parseFile(text) {
    let data;
    try {
        data = JSON.parse(text);
    } catch (e) {
        throw new Error("This file isn't an Empowered PDF export (it isn't valid JSON).");
    }
    if (!data || data.format !== FORMAT || !Array.isArray(data.templates)) {
        throw new Error("This file isn't an Empowered PDF template export.");
    }
    if (data.version > FORMAT_VERSION) {
        throw new Error('This file was made by a newer version of Empowered PDF. Update the package, then import again.');
    }
    const templates = data.templates.filter((t) => t && typeof t.name === 'string' && t.name.trim());
    if (!templates.length) {
        throw new Error('The file has no templates in it.');
    }
    return templates.map((t) => {
        const out = toTransfer(t, Array.isArray(t.images) ? t.images : []);
        out.active = t.active !== false;
        return out;
    });
}

/** Points image URLs at the newly uploaded copies. idMap: old ContentVersion Id → new Id. */
export function replaceImageIds(tpl, idMap) {
    const out = { ...tpl };
    TRANSFER_FIELDS.forEach((f) => {
        if (typeof out[f] === 'string') {
            out[f] = out[f].replace(IMAGE_RE, (whole, id) => (idMap[id] ? IMAGE_URL + idMap[id] : whole));
        }
    });
    return out;
}

/** A safe file name: "Year-End Receipt.epdf.json". */
export function fileNameFor(base) {
    const clean = (base || 'template').replace(/[\\/:*?"<>|]+/g, ' ').replace(/\s+/g, ' ').trim();
    return `${clean || 'template'}.epdf.json`;
}
