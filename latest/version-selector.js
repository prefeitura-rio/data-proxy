#!/usr/bin/env node

/**
 * Add an accessible documentation version selector to the mdBook toolbar.
 * Read versions.json and open the selected version's home page.
 */
(async () => {
    try {
        const book = new URL('../', document.currentScript.src);
        const site = new URL('../', book);
        const current = book.pathname.split('/').at(-2);

        const response = await fetch(new URL('versions.json', site), { cache: 'no-store' });
        if (!response.ok) return;
        const versions = await response.json();

        const selector = document.createElement('select');
        selector.setAttribute('aria-label', 'Documentation version');

        for (const version of versions) {
            selector.add(new Option(version === 'latest' ? 'latest (main)' : version, version));
        }

        selector.value = current;
        selector.addEventListener('change', () => {
            window.location.assign(new URL(`${selector.value}/`, site));
        });

        document.querySelector('.menu-bar .left-buttons')?.append(selector);
    } catch { }
})();
