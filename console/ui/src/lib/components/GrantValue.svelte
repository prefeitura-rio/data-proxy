<script lang="ts">
	import { untrack } from 'svelte';
	import Field from './Field.svelte';
	import type { GrantRange } from '#lib/types.js';

	let {
		range = null,
		unit = '',
		multiple = false
	}: { range?: GrantRange | null; unit?: string | null; multiple?: boolean } = $props();
	let mode = $state(untrack(() => (range ? 'range' : 'exact')));
</script>

<label class="flex flex-col gap-1 text-sm">
	<span>Grant</span>
	<select class="select select-sm" name="mode" bind:value={mode}>
		<option value="exact">Exact values</option>
		<option value="range">Range</option>
	</select>
</label>
{#if mode === 'exact'}
	{#if multiple}
		<label class="flex min-w-64 flex-col gap-1 text-sm">
			<span class="text-base-content/70">Unit id</span>
			<textarea class="textarea textarea-sm" name="unit_id" rows="1" placeholder="north, south" required
				>{unit ?? ''}</textarea
			>
		</label>
	{:else}
		<Field label="Unit id" name="unit_id" value={unit ?? ''} required />
	{/if}
{:else}
	<label class="flex flex-col gap-1 text-sm">
		<span>Range type</span>
		<select class="select select-sm" name="range_type" value={range?.type ?? 'number'}>
			<option value="number">Number</option>
			<option value="date">Date</option>
			<option value="timestamp">Timestamp</option>
			<option value="timestamptz">Timestamp with timezone</option>
		</select>
	</label>
	<Field label="Lower bound" name="lower" value={range?.lower ?? ''} placeholder="Leave empty for no lower bound" />
	<Field label="Upper bound" name="upper" value={range?.upper ?? ''} placeholder="Leave empty for no upper bound" />
	<label class="flex flex-col gap-1 text-sm">
		<span>Bounds</span>
		<select class="select select-sm" name="bounds" value={range?.bounds ?? '[]'}>
			<option value="[]">Include both endpoints</option>
			<option value="[)">Include lower, exclude upper</option>
			<option value="(]">Exclude lower, include upper</option>
			<option value="()">Exclude both endpoints</option>
		</select>
	</label>
{/if}
