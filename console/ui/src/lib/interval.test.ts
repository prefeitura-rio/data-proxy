import { describe, expect, it } from 'vitest';
import { grantLabel, parseGrant, policyKey } from './policy';

const form = (values: Record<string, string>) => {
	const data = new FormData();
	for (const [name, value] of Object.entries(values)) data.set(name, value);
	return data;
};

describe('interval grants', () => {
	it('preserves decimal strings and boundary flags', () => {
		expect(
			parseGrant(
				form({
					mode: 'interval',
					attribute: 'account',
					interval_type: 'number',
					lower: '9007199254740993',
					upper: '9007199254740994',
					bounds: '[)'
				})
			)
		).toEqual({
			ok: true,
			rows: [
				{
					attribute: 'account',
					interval: { type: 'number', lower: '9007199254740993', upper: '9007199254740994', bounds: '[)' }
				}
			]
		});
	});
	it('rejects an unbounded interval', () => {
		expect(parseGrant(form({ mode: 'interval', attribute: 'account', interval_type: 'number' })).ok).toBe(false);
	});
	it('keeps exact bulk grants unchanged', () => {
		expect(parseGrant(form({ attribute: 'unit', value: 'one,two' }))).toEqual({
			ok: true,
			rows: [
				{ attribute: 'unit', value: 'one' },
				{ attribute: 'unit', value: 'two' }
			]
		});
	});
	it('distinguishes two ranges in the same subject and scope', () => {
		const first = {
			scope: '',
			subject: 'ana',
			attribute: 'account',
			value: null,
			interval: { type: 'number' as const, lower: '1', upper: '10', bounds: '[]' as const }
		};
		const second = { ...first, interval: { ...first.interval, upper: '100' } };
		expect(policyKey(first)).not.toBe(policyKey(second));
		expect(grantLabel(second)).toContain('[1, 100]');
	});
});
