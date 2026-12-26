// The web server of the notebook site, started with `node notebooks/serve.ts`. It serves the static export with a Content
// Security Policy and writes one cell for each table in `/?tables=a&tables=b`. It tells the page the console origin in config.js.
import { createReadStream, type Stats, statSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { createServer, type IncomingMessage, type ServerResponse } from 'node:http';
import { extname, join, normalize } from 'node:path';
import { fileURLToPath } from 'node:url';

const TYPES: Record<string, string> = {
	'.html': 'text/html',
	'.js': 'text/javascript',
	'.mjs': 'text/javascript',
	'.wasm': 'application/wasm',
	'.json': 'application/json',
	'.css': 'text/css',
	'.parquet': 'application/octet-stream',
	'.svg': 'image/svg+xml',
	'.png': 'image/png',
	'.ico': 'image/x-icon',
	'.woff': 'font/woff',
	'.woff2': 'font/woff2',
	'.webmanifest': 'application/manifest+json',
	'.txt': 'text/plain',
	'.map': 'application/json',
	'.zip': 'application/zip'
};

function statOrNull(path: string): Stats | null {
	try {
		return statSync(path);
	} catch {
		return null;
	}
}

function decodedOrNull(text: string): string | null {
	try {
		return decodeURIComponent(text);
	} catch {
		return null;
	}
}

type Span = { start: number; end: number };

/** One range of the `bytes` unit: `first-last`, `first-` or `-length`. */
const RANGE = /^(?:(\d+)-(\d*)|-(\d+))$/;

/**
 * Read the byte positions that a Range header requests from a file of `size` bytes.
 * Return undefined for an absent header, another unit or several valid ranges.
 * Return null for malformed or unsatisfiable ranges. `bytes=-N` requests the last N bytes.
 */
function spanOf(header: string | undefined, size: number): Span | null | undefined {
	if (!header?.startsWith('bytes=')) {
		return undefined;
	}

	const [match, ...others] = header
		.slice('bytes='.length)
		.split(',')
		.map((range) => range.trim())
		.filter((range) => range !== '')
		.map((range) => RANGE.exec(range));

	if (match === undefined || match === null || others.includes(null)) {
		return null;
	}

	if (others.length > 0) {
		return undefined;
	}

	const [, first, last = '', suffix] = match;

	if (first === undefined) {
		const length = Number(suffix);
		return length === 0 || size === 0 ? null : { start: Math.max(size - length, 0), end: size - 1 };
	}

	const start = Number(first);
	const end = last === '' ? size - 1 : Math.min(Number(last), size - 1);

	return start <= end ? { start, end } : null;
}

/**
 * Serve a file with byte ranges for DuckDB-WASM. Return 416 for unsatisfiable ranges and 400 for invalid URLs.
 * Handle invalid input without exceptions that stop the server.
 */
function serveFile(
	root: string,
	request: IncomingMessage,
	response: ServerResponse,
	headers: Record<string, string> = {}
): void {
	const url = URL.parse(request.url ?? '/', 'http://localhost');
	const name = url === null ? null : decodedOrNull(url.pathname);

	if (name === null) {
		response.writeHead(400, headers).end();
		return;
	}

	const path = normalize(join(root, name)).replace(/\/$/, '/index.html');
	const stat = path.startsWith(normalize(root)) ? statOrNull(path) : null;

	if (!stat?.isFile()) {
		response.writeHead(404, headers).end();
		return;
	}

	const span = spanOf(request.headers.range, stat.size);
	const type = TYPES[extname(path)] ?? 'application/octet-stream';
	const common = { 'Content-Type': type, 'Accept-Ranges': 'bytes', ...headers };

	if (span === null) {
		response.writeHead(416, { ...common, 'Content-Range': `bytes */${stat.size}` }).end();
		return;
	}

	if (span) {
		response.writeHead(206, {
			...common,
			'Content-Range': `bytes ${span.start}-${span.end}/${stat.size}`,
			'Content-Length': span.end - span.start + 1
		});
	} else {
		response.writeHead(200, { ...common, 'Content-Length': stat.size });
	}

	if (request.method === 'HEAD') {
		response.end();
		return;
	}

	createReadStream(path, span)
		.on('error', () => response.destroy())
		.pipe(response);
}

type Origins = { consoleOrigin: string; storageOrigin: string };

/**
 * The Content Security Policy of the notebook origin. It allows only the files of the site and the storage host.
 * The chart builds the same string for the web server.
 */
function csp({ consoleOrigin, storageOrigin }: Origins): string {
	return [
		"default-src 'self'",
		"script-src 'self' 'unsafe-eval' 'unsafe-inline' 'wasm-unsafe-eval' blob:",
		"worker-src 'self' blob:",
		`connect-src 'self' blob: data: ${storageOrigin}`,
		"style-src 'self' 'unsafe-inline'",
		"img-src 'self' data: blob:",
		"font-src 'self' data:",
		`frame-ancestors ${consoleOrigin}`
	].join('; ');
}

/** The text that the template cell of the notebook has where a table name goes. */
const PLACEHOLDER = '{dataset}';

/** A table name: letters, digits, underscore and hyphen. A name like this can't close a string or add code. */
const NAME = /^[\p{L}\p{N}_-]+$/u;

const CODE = /(<marimo-code hidden="">)([^<]*)(<\/marimo-code>)/;

/** marimo writes a blank pair of lines between two top-level blocks. */
const SEPARATOR = '\n\n\n';

const parseTableNames = (url: URL): string[] =>
	[...new Set(url.searchParams.getAll('tables'))].filter((name) => NAME.test(name));

/**
 * Write one cell for each table in the code of the exported notebook. The notebook has one template cell that holds
 * the placeholder. The cell comes back once for each valid table name, and a notebook with no table has none.
 */
function withTables(html: string, tables: string[]): string {
	const match = CODE.exec(html);

	if (match === null) {
		return html;
	}

	const blocks = decodeURIComponent(match[2] ?? '').split(SEPARATOR);
	const index = blocks.findIndex((block) => block.includes(PLACEHOLDER));
	const template = blocks[index];

	if (template === undefined) {
		return html;
	}

	const cells = tables.filter((name) => NAME.test(name)).map((name) => template.replaceAll(PLACEHOLDER, () => name));
	const code = blocks.toSpliced(index, 1, ...cells).join(SEPARATOR);

	return html.replace(
		CODE,
		(_all, open: string, _old: string, close: string) => `${open}${encodeURIComponent(code)}${close}`
	);
}

/** Serve the notebook site. The page of the notebook gets the cells of the tables in the address, and every other file is served as it is. */
async function servePage(
	root: string,
	request: IncomingMessage,
	response: ServerResponse,
	headers: Record<string, string> = {}
): Promise<void> {
	const url = URL.parse(request.url ?? '/', 'http://localhost');

	if (url === null) {
		response.writeHead(400, headers).end();
		return;
	}

	if (url.pathname !== '/' && url.pathname !== '/index.html') {
		serveFile(root, request, response, headers);
		return;
	}

	const html = await readFile(join(root, 'index.html'), 'utf8').catch(() => null);

	if (html === null) {
		response.writeHead(404, headers).end();
		return;
	}

	const body = withTables(html, parseTableNames(url));

	response.writeHead(200, { 'Content-Type': 'text/html', 'Content-Length': Buffer.byteLength(body), ...headers });
	response.end(request.method === 'HEAD' ? undefined : body);
}

const { CSP, CONSOLE_ORIGIN, STORAGE_ORIGIN, PORT = '8080' } = process.env;

if (!CONSOLE_ORIGIN || !(CSP || STORAGE_ORIGIN)) {
	throw new Error('CONSOLE_ORIGIN, and CSP or STORAGE_ORIGIN, are required');
}

const policy = CSP ?? csp({ consoleOrigin: CONSOLE_ORIGIN, storageOrigin: STORAGE_ORIGIN ?? '' });

const root = fileURLToPath(new URL('./site', import.meta.url));
const headers = {
	'Content-Security-Policy': policy,
	'X-Content-Type-Options': 'nosniff',
	'Referrer-Policy': 'no-referrer'
};

createServer((request, response) => {
	if (request.url === '/config.js') {
		response.writeHead(200, { ...headers, 'Content-Type': 'text/javascript' });
		response.end(`globalThis.CONSOLE_ORIGIN = ${JSON.stringify(CONSOLE_ORIGIN)};`);
		return;
	}

	void servePage(root, request, response, headers);
}).listen(Number(PORT));

process.on('SIGTERM', () => process.exit(0));
