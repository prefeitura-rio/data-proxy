import { describe, expect, it } from 'vitest';
import { explainPath, MAX_VALUES, parseValues, expandScopes } from './policy';

const rows = (attribute: string, ...ids: string[]) => ({
	ok: true,
	rows: ids.map((value) => ({ attribute: attribute, value }))
});
const refused = (message: string) => ({ ok: false, message });

describe('parseValues', () => {
	it.each([
		['one id', 'region', 'north', rows('region', 'north')],
		['a list with no space', 'region', 'north,south', rows('region', 'north', 'south')],
		['a list with a space', 'region', 'north, south', rows('region', 'north', 'south')],
		['a list with spaces on both sides', 'region', ' north ,  south ', rows('region', 'north', 'south')],
		['a list with a mix of both formats', 'region', 'north,south, east', rows('region', 'north', 'south', 'east')],
		['a list on new lines', 'region', 'north\nsouth', rows('region', 'north', 'south')],
		['a list on Windows new lines', 'region', 'north\r\nsouth', rows('region', 'north', 'south')],
		['a list with commas and new lines', 'region', 'north, south\neast', rows('region', 'north', 'south', 'east')],
		['empty items', 'region', 'north,, south,', rows('region', 'north', 'south')],
		['a repeated id', 'region', 'north, south, north', rows('region', 'north', 'south')],
		['an id with a space inside', 'region', 'Sao Paulo, north', rows('region', 'Sao Paulo', 'north')],
		['the wildcard grant', '*', '*', rows('*', '*')],
		['the wildcard with spaces', '*', ' * ', rows('*', '*')]
	])('accepts %s', (_name, attribute, text, expected) => {
		expect(parseValues(attribute, text)).toEqual(expected);
	});

	it.each([
		['an empty type', '', 'north', refused('Enter an attribute and at least one value.')],
		['an empty id', 'region', '', refused('Enter an attribute and at least one value.')],
		['only separators', 'region', ' , \n ,', refused('Enter an attribute and at least one value.')],
		['the wildcard with other values', 'region', 'north, *', refused('Use * alone, not with other values.')],
		['the wildcard first in a list', '*', '*, north', refused('Use * alone, not with other values.')],
		['the wildcard id with a real type', 'region', '*', refused('The value * needs the attribute *.')],
		['the wildcard type with a real id', '*', 'north', refused('The attribute * needs the value *.')]
	])('refuses %s', (_name, attribute, text, expected) => {
		expect(parseValues(attribute, text)).toEqual(expected);
	});

	it('accepts exactly the limit and refuses one more', () => {
		const ids = (count: number) => Array.from({ length: count }, (_, index) => `a${index}`).join(', ');

		expect(parseValues('region', ids(MAX_VALUES))).toMatchObject({ ok: true });
		expect(parseValues('region', ids(MAX_VALUES + 1))).toEqual(refused(`At most ${MAX_VALUES} values at once.`));
	});

	it('counts the ids after it drops the repeated ones', () => {
		const repeated = Array.from({ length: MAX_VALUES + 5 }, () => 'north').join(',');

		expect(parseValues('region', repeated)).toEqual(rows('region', 'north'));
	});
});

describe('expandScopes', () => {
	it.each([
		['a table path', 'default.test.big_table', ['', 'default', 'default.test', 'default.test.big_table']],
		['a schema path', 'default.test', ['', 'default', 'default.test']],
		['a project path', 'default', ['', 'default']]
	])('%s', (_name, path, expected) => {
		expect(expandScopes(path)).toEqual(expected);
	});
});

describe('explainPath', () => {
	const entries = [
		{ table_name: null, path: 'default.test' },
		{ table_name: 'big_table', path: 'default.test.big_table' },
		{ table_name: 'odd.name', path: null }
	];

	it.each([
		['a table of the catalog', 'p.d.big_table', 'default.test.big_table'],
		['a table that ltree cannot store', 'p.d.odd.name', 'default.test'],
		['a table that the catalog lacks', 'p.d.missing', 'default.test'],
		['no table', null, 'default.test'],
		['an empty table', '', 'default.test']
	])('%s', (_name, table, expected) => {
		expect(explainPath(entries, table)).toBe(expected);
	});

	it('gives null for a schema that the catalog lacks', () => {
		expect(explainPath([], 'p.d.big_table')).toBeNull();
	});
});
