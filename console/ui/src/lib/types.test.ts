import { describe, expect, it } from 'vitest';
import * as v from 'valibot';
import { SchemaRow, TableRow } from './types.js';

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

const schema = {
	name: 'default__sales',
	project: 'default',
	short_name: 'sales',
	connection: 'test',
	claim: null,
	encrypted: false,
	updated_at: '2026-01-01T00:00:00Z',
	updated_by: 'operator'
};

describe('schema connection', () => {
	it('reads the named connection', () => {
		expect(v.parse(SchemaRow, schema)).toEqual(schema);
	});

	it.each([
		['a missing connection', { ...schema, connection: undefined }],
		['an obsolete source', { ...schema, source: 'bigquery' }],
		['obsolete settings', { ...schema, settings: {} }]
	])('rejects %s', (_name, input) => {
		expect(() => v.parse(SchemaRow, input)).toThrow();
	});
});

describe('table read backends', () => {
	it('reads backend configuration without the removed fallback flag', () => {
		expect(v.parse(TableRow, table).backends).toEqual(table.backends);
	});

	it('rejects a malformed backend list', () => {
		expect(() => v.parse(TableRow, { ...table, backends: 'ducklake' })).toThrow();
	});
});
