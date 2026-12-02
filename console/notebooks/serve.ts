import { createReadStream, type Stats, statSync } from 'node:fs';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { extname, join, normalize } from 'node:path';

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
 * Read the bytes that a Range header asks for in a file of `size` bytes. The result is undefined when the server ignores
 * the header: no header, another unit or several valid ranges. It's null when the header is malformed, such as
 * `bytes=-1-10`, or when the file can't satisfy the range, such as a start after the end or past the file. `bytes=-N`
 * asks for the last N bytes.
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
 * Serve one file of a folder, with Range requests, because DuckDB-WASM reads Parquet files by range. A range that the
 * file can't satisfy gets 416, and an address that doesn't parse or decode gets 400, because a throw stops the server.
 */
export function serveFile(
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

	// The file can go away after the stat. The read then fails, and only this response ends.
	createReadStream(path, span)
		.on('error', () => response.destroy())
		.pipe(response);
}
