import { text } from './forms';
import * as v from 'valibot';
import { GrantInterval, type PolicyRow } from './types';

export const MAX_VALUES = 100;

type ExactGrant = { attribute: string; value: string };
export type Parsed = { ok: true; rows: ExactGrant[] } | { ok: false; message: string };

const WILDCARD = '*';

/**
 * Read the values of a grant: one id, a list of ids, or the single pair `*` and `*`. Never a mix.
 * A list takes a comma, with or without a space after it, or a new line, between two ids.
 */
export function parseValues(attribute: string, valueText: string): Parsed {
	const type = attribute.trim();
	const ids = [
		...new Set(
			valueText
				.split(/[,\r\n]/)
				.map((id) => id.trim())
				.filter(Boolean)
		)
	];

	if (type === '' || ids.length === 0) {
		return { ok: false, message: 'Enter an attribute and at least one value.' };
	}

	if (ids.length > MAX_VALUES) {
		return { ok: false, message: `At most ${MAX_VALUES} values at once.` };
	}

	const wildcard = ids.includes(WILDCARD);

	if (wildcard && ids.length > 1) {
		return { ok: false, message: 'Use * alone, not with other values.' };
	}

	if (wildcard && type !== WILDCARD) {
		return { ok: false, message: 'The value * needs the attribute *.' };
	}

	if (!wildcard && type === WILDCARD) {
		return { ok: false, message: 'The attribute * needs the value *.' };
	}

	return { ok: true, rows: ids.map((value) => ({ attribute: type, value })) };
}

/** The scopes that cover a path of the catalog: the empty scope and each prefix of the path. */
export const expandScopes = (path: string) => {
	const labels = path.split('.');

	return ['', ...labels.map((_, index) => labels.slice(0, index + 1).join('.'))];
};

/** The path of a table in the rows of the catalog of its schema, or the path of the schema if the table has none. */
export const explainPath = (entries: { table_name: string | null; path: string | null }[], table: string | null) => {
	const name = table?.split('.').pop();
	const own = name ? entries.find((entry) => entry.table_name === name)?.path : null;

	return own ?? entries.find((entry) => entry.table_name === null)?.path ?? null;
};

/** Parse exact bulk values or one typed interval without converting precise values to JavaScript numbers. */
export function parseGrant(
	form: FormData
):
	| { ok: true; rows: { attribute: string; value?: string; interval?: GrantInterval }[] }
	| { ok: false; message: string } {
	const attribute = text(form, 'attribute').trim();
	const mode = text(form, 'mode') || 'exact';
	if (mode === 'exact') return parseValues(attribute, text(form, 'value'));
	if (mode !== 'interval' || attribute === '' || attribute === '*')
		return { ok: false, message: 'An interval needs a non-wildcard attribute.' };
	const lower = text(form, 'lower').trim();
	const upper = text(form, 'upper').trim();
	const value = v.safeParse(GrantInterval, {
		type: form.get('interval_type'),
		bounds: text(form, 'bounds') || '[]',
		...(lower === '' ? {} : { lower }),
		...(upper === '' ? {} : { upper })
	});
	if (!value.success || (lower === '' && upper === ''))
		return { ok: false, message: 'Choose an interval type and at least one endpoint.' };
	return { ok: true, rows: [{ attribute, interval: value.output }] };
}

/** Describe the permission value without rounding its bounds. */
export function grantLabel(grant: { value: string | null; interval?: GrantInterval | null }): string {
	const interval = grant.interval;
	return interval
		? `${interval.bounds[0]}${interval.lower ?? '−∞'}, ${interval.upper ?? '∞'}${interval.bounds[1]} (${interval.type})`
		: (grant.value ?? '');
}

/** A structural key distinguishes exact grants, ranges and punctuation in subject names. */
export const policyKey = (row: PolicyRow) =>
	JSON.stringify([row.scope, row.subject, row.attribute, row.value, row.interval ?? null]);
