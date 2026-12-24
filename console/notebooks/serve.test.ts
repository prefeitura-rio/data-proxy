import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { createServer, type Server } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, describe, it } from 'node:test';
import { csp } from './csp.ts';
import { parseTableNames, servePage, withTables } from './src/page.ts';

type Case = {
	id: string;
	path?: string;
	method?: string;
	range?: string;
	status: number;
	body: string;
	contentRange?: string;
};

const CASES: Case[] = [
	{ id: 'no range', status: 200, body: '0123456789' },
	{ id: 'a closed range', range: 'bytes=2-5', status: 206, body: '2345', contentRange: 'bytes 2-5/10' },
	{ id: 'an open range', range: 'bytes=7-', status: 206, body: '789', contentRange: 'bytes 7-9/10' },
	{ id: 'one byte', range: 'bytes=0-0', status: 206, body: '0', contentRange: 'bytes 0-0/10' },
	{ id: 'a range past the end', range: 'bytes=5-100', status: 206, body: '56789', contentRange: 'bytes 5-9/10' },
	{ id: 'a suffix range', range: 'bytes=-3', status: 206, body: '789', contentRange: 'bytes 7-9/10' },
	{
		id: 'a suffix longer than the file',
		range: 'bytes=-20',
		status: 206,
		body: '0123456789',
		contentRange: 'bytes 0-9/10'
	},
	{ id: 'a start after the end', range: 'bytes=6-2', status: 416, body: '', contentRange: 'bytes */10' },
	{ id: 'a start at the size', range: 'bytes=10-', status: 416, body: '', contentRange: 'bytes */10' },
	{ id: 'a start past the size', range: 'bytes=10-20', status: 416, body: '', contentRange: 'bytes */10' },
	{
		id: 'a start too big for a number',
		range: `bytes=${'9'.repeat(400)}-`,
		status: 416,
		body: '',
		contentRange: 'bytes */10'
	},
	{ id: 'an empty suffix', range: 'bytes=-0', status: 416, body: '', contentRange: 'bytes */10' },
	{ id: 'no position', range: 'bytes=-', status: 416, body: '', contentRange: 'bytes */10' },
	{ id: 'an empty list of ranges', range: 'bytes=', status: 416, body: '', contentRange: 'bytes */10' },
	{ id: 'a negative start', range: 'bytes=-1-10', status: 416, body: '', contentRange: 'bytes */10' },
	{ id: 'three positions', range: 'bytes=1-2-3', status: 416, body: '', contentRange: 'bytes */10' },
	{ id: 'a position that is not a number', range: 'bytes=a-5', status: 416, body: '', contentRange: 'bytes */10' },
	{
		id: 'several ranges with a malformed one',
		range: 'bytes=0-1,x',
		status: 416,
		body: '',
		contentRange: 'bytes */10'
	},
	{
		id: 'an invalid range by HEAD',
		method: 'HEAD',
		range: 'bytes=6-2',
		status: 416,
		body: '',
		contentRange: 'bytes */10'
	},
	{ id: 'several ranges, ignored', range: 'bytes=0-1,4-5', status: 200, body: '0123456789' },
	{ id: 'another unit, ignored', range: 'items=0-1', status: 200, body: '0123456789' },
	{ id: 'an empty file', path: '/empty.txt', status: 200, body: '' },
	{
		id: 'a range of an empty file',
		path: '/empty.txt',
		range: 'bytes=0-',
		status: 416,
		body: '',
		contentRange: 'bytes */0'
	},
	{ id: 'a missing file', path: '/missing.txt', status: 404, body: '' },
	{ id: 'a folder', path: '/folder', status: 404, body: '' },
	{ id: 'a path that does not decode', path: '/%E0%A4%A', status: 400, body: '' },
	{ id: 'an address that does not parse', path: '//', status: 400, body: '' }
];

void describe('csp', () => {
	for (const storageOrigin of ['https://storage.example.test', '']) {
		void it(`restricts connections and frames with storage origin ${storageOrigin || 'absent'}`, () => {
			const directives = new Map(
				csp({ consoleOrigin: 'https://console.example.test', storageOrigin })
					.split(';')
					.map((directive) => {
						const [name, ...sources] = directive.trim().split(/\s+/);
						return [name, sources] as const;
					})
			);

			assert.deepEqual(directives.get('default-src'), ["'self'"]);
			assert.deepEqual(directives.get('connect-src'), [
				"'self'",
				'blob:',
				'data:',
				...(storageOrigin ? [storageOrigin] : [])
			]);
			assert.deepEqual(directives.get('frame-ancestors'), ['https://console.example.test']);
		});
	}
});

void describe('table cells', () => {
	void it('deduplicates names and rejects empty or unsafe query values', () => {
		const url = new URL('https://notebook.example.test');
		for (const name of ['orders', 'orders', '', 'a"b', '</marimo-code>', 'vendas_2026', 'ação-1']) {
			url.searchParams.append('tables', name);
		}
		assert.deepEqual(parseTableNames(url), ['orders', 'vendas_2026', 'ação-1']);
	});

	const code = ['setup()', 'load("{dataset}")', 'finish()'];
	const html = `<html><marimo-code hidden="">${encodeURIComponent(code.join('\n\n\n'))}</marimo-code></html>`;

	for (const { name, tables, cells } of [
		{
			name: 'one cell per valid name',
			tables: ['orders', 'a"b', '</marimo-code>', 'people'],
			cells: ['load("orders")', 'load("people")']
		},
		{ name: 'no template cell without names', tables: [], cells: [] }
	]) {
		void it(`renders ${name}`, () => {
			const expected = ['setup()', ...cells, 'finish()'].join('\n\n\n');
			assert.equal(
				withTables(html, tables),
				`<html><marimo-code hidden="">${encodeURIComponent(expected)}</marimo-code></html>`
			);
		});
	}
});

void describe('servePage', () => {
	const root = mkdtempSync(join(tmpdir(), 'notebooks-'));
	// server.ts calls servePage, and a throw stops its process. Here the throw closes the connection, so the case fails
	// at once.
	const server: Server = createServer((request, response) => {
		servePage(root, request, response).catch((error: unknown) => {
			console.error(error);
			response.destroy();
		});
	});
	let origin = '';

	before(async () => {
		writeFileSync(join(root, 'file.txt'), '0123456789');
		writeFileSync(join(root, 'empty.txt'), '');
		writeFileSync(join(root, 'unreadable.txt'), 'private', { mode: 0 });
		mkdirSync(join(root, 'folder'));
		await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
		const address = server.address();

		if (address === null || typeof address === 'string') {
			throw new Error('the test server has no port');
		}

		origin = `http://127.0.0.1:${address.port}`;
	});

	after(() => {
		server.closeAllConnections();
		server.close();
		rmSync(root, { recursive: true });
	});

	void it(
		'keeps serving after a file read fails',
		{
			timeout: 5000,
			skip: process.getuid?.() === 0 || process.platform === 'win32'
		},
		async () => {
			await assert.rejects(fetch(`${origin}/unreadable.txt`));
			const response = await fetch(`${origin}/file.txt`);
			assert.equal(response.status, 200);
			assert.equal(await response.text(), '0123456789');
		}
	);

	for (const { id, path = '/file.txt', method = 'GET', range, status, body, contentRange } of CASES) {
		void it(`answers ${id}`, { timeout: 5000 }, async () => {
			const response = await fetch(`${origin}${path}`, {
				method,
				headers: range === undefined ? {} : { Range: range }
			});

			assert.deepEqual(
				{ status: response.status, body: await response.text(), contentRange: response.headers.get('content-range') },
				{ status, body, contentRange: contentRange ?? null }
			);
		});
	}
});
