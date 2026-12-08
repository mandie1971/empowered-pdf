/**
 * epdfSafeHtml
 * Shows document HTML in a preview box without using innerHTML.
 * The HTML is parsed into a separate, inert document (nothing in it runs),
 * anything that could run script is removed, and the clean nodes are appended.
 */

// Elements that can run script, load other pages, or change how links resolve.
const BLOCKED_TAGS = ['script', 'iframe', 'frame', 'frameset', 'object', 'embed', 'base', 'meta', 'link', 'form'];

// Attributes that hold a URL. A javascript:, vbscript: or (non-image) data: URL in any of these is removed.
const URL_ATTRS = ['href', 'src', 'action', 'formaction', 'xlink:href', 'background', 'poster', 'cite'];

function isUnsafeUrl(name, value) {
    // Browsers ignore whitespace and control characters inside the scheme, so remove them before checking.
    // eslint-disable-next-line no-control-regex
    const v = String(value || '').replace(/[\u0000- \u007f]/g, '').toLowerCase();
    if (v.startsWith('javascript:') || v.startsWith('vbscript:')) {
        return true;
    }
    // Inline images (data:image/...) are fine in src; any other data: URL is not.
    return v.startsWith('data:') && !(name === 'src' && v.startsWith('data:image/'));
}

function cleanElement(el) {
    for (const attr of Array.from(el.attributes)) {
        const name = attr.name.toLowerCase();
        if (name.startsWith('on') || name === 'srcdoc' || (URL_ATTRS.includes(name) && isUnsafeUrl(name, attr.value))) {
            el.removeAttribute(attr.name);
        }
    }
}

/** Returns sanitized top-level nodes for the given HTML. Exported for tests. */
export function sanitize(html) {
    const doc = new DOMParser().parseFromString(String(html || ''), 'text/html');
    doc.querySelectorAll(BLOCKED_TAGS.join(',')).forEach((el) => el.remove());
    doc.querySelectorAll('*').forEach(cleanElement);
    // A leading <style> lands in <head> when parsed, so keep head styles too.
    return [...Array.from(doc.head.querySelectorAll('style')), ...Array.from(doc.body.childNodes)];
}

/** Replaces the contents of container (an lwc:dom="manual" element) with sanitized HTML. */
export function setSafeHtml(container, html) {
    if (!container) {
        return;
    }
    while (container.firstChild) {
        container.removeChild(container.firstChild);
    }
    for (const node of sanitize(html)) {
        container.appendChild(node);
    }
}
