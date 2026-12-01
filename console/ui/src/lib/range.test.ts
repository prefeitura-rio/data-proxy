import { describe, expect, it } from 'vitest';
import { grantLabel, parseGrant, policyKey } from './policy';

const form = (values: Record<string, string>) => {
	const data = new FormData();
	for (const [name, value] of Object.entries(values)) data.set(name, value);
	return data;
};

describe('range grants', () => {
	it('preserves decimal strings and boundary flags', () => {
		expect(
			parseGrant(
				form({
					mode: 'range',
					unit_type: 'account',
					range_type: 'number',
					lower: '9007199254740993',
					upper: '9007199254740994',
					bounds: '[)'
				})
			)
		).toEqual({
			ok: true,
			rows: [
				{
					unit_type: 'account',
					range: { type: 'number', lower: '9007199254740993', upper: '9007199254740994', bounds: '[)' }
				}
			]
		});
	});
	it('rejects an unbounded range', () => {
		expect(parseGrant(form({ mode: 'range', unit_type: 'account', range_type: 'number' })).ok).toBe(false);
	});
	it('keeps exact bulk grants unchanged', () => {
		expect(parseGrant(form({ unit_type: 'unit', unit_id: 'one,two' }))).toEqual({
			ok: true,
			rows: [
				{ unit_type: 'unit', unit_id: 'one' },
				{ unit_type: 'unit', unit_id: 'two' }
			]
		});
	});
	it('distinguishes two ranges in the same subject and scope', () => {
		const first = {
			scope: '',
			subject: 'ana',
			unit_type: 'account',
			unit_id: null,
			range: { type: 'number' as const, lower: '1', upper: '10', bounds: '[]' as const }
		};
		const second = { ...first, range: { ...first.range, upper: '100' } };
		expect(policyKey(first)).not.toBe(policyKey(second));
		expect(grantLabel(second)).toContain('[1, 100]');
	});
});
