import type { RequestEvent } from '@sveltejs/kit';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { handle } from './hooks.server';
import { freshSession } from '#lib/server/auth.js';

vi.mock('#lib/server/auth.js', () => ({ freshSession: vi.fn() }));
vi.mock('#lib/server/settings.js', () => ({
	settings: () => ({ origin: 'https://console.example.test', issuer: 'https://idp.example.test/realms/dev' }),
	querySettings: () => null
}));

const eventAt = (path: string) => {
	const url = new URL(`https://console.example.test${path}`);
	return { url, request: new Request(url), cookies: {}, locals: {} } as RequestEvent;
};

describe('handle', () => {
	beforeEach(() => {
		vi.mocked(freshSession).mockReset().mockResolvedValue(null);
	});

	it.each(['/console/healthz', '/console/auth/login', '/console/auth/callback', '/console/auth/logout'])(
		'allows %s without a session',
		async (path) => {
			const response = new Response('public');
			const resolve = vi.fn().mockResolvedValue(response);
			expect(await handle({ event: eventAt(path), resolve })).toBe(response);
			expect(freshSession).not.toHaveBeenCalled();
			expect(resolve).toHaveBeenCalledOnce();
		}
	);

	it.each([
		'/console/sync',
		'/console/sync?schema=sales&limit=20',
		'/console/healthz/private',
		'/console/authenticated'
	])('redirects %s to login without a session', async (path) => {
		const resolve = vi.fn();
		await expect(handle({ event: eventAt(path), resolve })).rejects.toMatchObject({
			status: 303,
			location: `/console/auth/login?next=${encodeURIComponent(path)}`
		});
		expect(resolve).not.toHaveBeenCalled();
	});

	it('passes an authenticated session to the route', async () => {
		const session = { accessToken: 'access', refreshToken: 'refresh', expiresAt: 1_000_000 };
		vi.mocked(freshSession).mockResolvedValue(session);
		const event = eventAt('/console/sync');
		const response = new Response('private');
		const resolve = vi.fn().mockResolvedValue(response);
		expect(await handle({ event, resolve })).toBe(response);
		expect(event.locals.session).toBe(session);
		expect(resolve).toHaveBeenCalledWith(event);
	});
});
