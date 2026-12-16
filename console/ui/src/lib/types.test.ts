import { describe, expect, it } from 'vitest';
import * as v from 'valibot';
import { TableRow } from './types.js';

const table = {
	name: 'p.d.orders',
	schema: 'default__sales',
	strategy: 'full',
	n: null,
	backends: [{ backend: 'duckdb', source: 'ducklake', coverage: 'synced' }],
	cache_ttl: null,
	partitioning: null,
	sort: null,
	updated_at: '2026-01-01T00:00:00Z',
	updated_by: 'operator'
};

describe('table read backends', () => {
	it('reads backend configuration without the removed fallback flag', () => {
		expect(v.parse(TableRow, table).backends).toEqual(table.backends);
	});

	it('rejects a malformed backend list', () => {
		expect(() => v.parse(TableRow, { ...table, backends: 'ducklake' })).toThrow();
	});
});
