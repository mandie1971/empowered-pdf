import { setSafeHtml } from 'c/epdfSafeHtml';

describe('c-epdf-safe-html', () => {
    let box;
    beforeEach(() => {
        box = document.createElement('div');
        document.body.appendChild(box);
    });
    afterEach(() => {
        box.remove();
    });

    it('keeps normal document HTML, including a leading <style>', () => {
        setSafeHtml(box, '<style>.x{color:red}</style><div class="epdf-doc"><p><b>Hi</b></p><img src="data:image/png;base64,AA=="></div>');
        expect(box.querySelector('style').textContent).toContain('.x');
        expect(box.querySelector('.epdf-doc b').textContent).toBe('Hi');
        expect(box.querySelector('img').getAttribute('src')).toContain('data:image/png');
    });

    it('removes scripts, frames, forms and event handlers', () => {
        setSafeHtml(box, '<p onclick="x()">a</p><img src=x onerror="alert(1)"><script>alert(1)</script><iframe src="x"></iframe><form><input></form><base href="//evil">');
        expect(box.querySelector('script, iframe, form, base')).toBeNull();
        expect(box.querySelector('p').hasAttribute('onclick')).toBe(false);
        expect(box.querySelector('img').hasAttribute('onerror')).toBe(false);
    });

    it('removes javascript: and non-image data: URLs', () => {
        setSafeHtml(box, '<a href=" jav&#x09;ascript:alert(1)">a</a><a href="data:text/html,x">b</a><a href="https://example.com">c</a>');
        const links = box.querySelectorAll('a');
        expect(links[0].hasAttribute('href')).toBe(false);
        expect(links[1].hasAttribute('href')).toBe(false);
        expect(links[2].getAttribute('href')).toBe('https://example.com');
    });

    it('replaces earlier content and handles empty input', () => {
        setSafeHtml(box, '<p>one</p>');
        setSafeHtml(box, '');
        expect(box.childNodes.length).toBe(0);
    });
});
