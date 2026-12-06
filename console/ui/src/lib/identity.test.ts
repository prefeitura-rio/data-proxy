import { describe, expect, it } from 'vitest';
import { decodeIdentity } from './identity';

const token = (claims: object) => `header.${Buffer.from(JSON.stringify(claims)).toString('base64url')}.signature`;

describe('decodeIdentity', () => {
	it.each([
		[
			'the user name and the role',
			{ preferred_username: 'web_admin', role: 'dp_admin', sub: 'abc' },
			'web_admin',
			'dp_admin'
		],
		['the subject when there is no user name', { role: 'dp_console', sub: 'abc' }, 'abc', 'dp_console'],
		['an empty role when the token has none', { preferred_username: 'web_console' }, 'web_console', '']
	])('reads %s', (_, claims, name, role) => {
		expect(decodeIdentity(token({ ...claims, project: 'alpha' }))).toEqual({
			name,
			role,
			project: 'alpha',
			schemas: []
		});
	});

	it('reads the project * of an operator', () => {
		expect(decodeIdentity(token({ sub: 'ana', role: 'dp_operator', project: '*' }))).toEqual({
			name: 'ana',
			role: 'dp_operator',
			project: '*',
			schemas: []
		});
	});

	it.each([
		['a token without a payload', 'header'],
		['a payload that is not JSON', 'a.bm90IGpzb24.c'],
		['a payload without a name or a subject', token({ role: 'dp_admin', project: 'alpha' })],
		['a missing project', token({ sub: 'ana', role: 'dp_admin' })],
		['a project array', token({ sub: 'ana', project: ['alpha'] })],
		['a project with a wildcard and a name', token({ sub: 'ana', project: 'alpha*' })]
	])('returns null for %s', (_, value) => {
		expect(decodeIdentity(value)).toBeNull();
	});
});
