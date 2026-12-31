<script lang="ts">
	import { untrack } from 'svelte';
	import Field from './Field.svelte';
	import type { GrantInterval } from '#lib/types.js';

	let {
		interval = null,
		value = '',
		multiple = false
	}: { interval?: GrantInterval | null; value?: string | null; multiple?: boolean } = $props();
	let mode = $state(untrack(() => (interval ? 'interval' : 'exact')));
</script>

<label class="flex flex-col gap-1 text-sm">
	<span>Grant</span>
	<select class="select select-sm" name="mode" bind:value={mode}>
		<option value="exact">Exact values</option>
		<option value="interval">Interval</option>
	</select>
</label>
{#if mode === 'exact'}
	{#if multiple}
		<label class="flex min-w-64 flex-col gap-1 text-sm">
			<span class="text-base-content/70">Value</span>
			<textarea class="textarea textarea-sm" name="value" rows="1" placeholder="north, south" required
				>{value ?? ''}</textarea
			>
		</label>
	{:else}
		<Field label="Value" name="value" value={value ?? ''} required />
	{/if}
{:else}
	<label class="flex flex-col gap-1 text-sm">
		<span>Interval type</span>
		<select class="select select-sm" name="interval_type" value={interval?.type ?? 'number'}>
			<option value="number">Number</option>
			<option value="date">Date</option>
			<option value="timestamp">Timestamp</option>
			<option value="timestamptz">Timestamp with timezone</option>
		</select>
	</label>
	<Field label="Lower bound" name="lower" value={interval?.lower ?? ''} placeholder="Leave empty for no lower bound" />
	<Field label="Upper bound" name="upper" value={interval?.upper ?? ''} placeholder="Leave empty for no upper bound" />
	<label class="flex flex-col gap-1 text-sm">
		<span>Bounds</span>
		<select class="select select-sm" name="bounds" value={interval?.bounds ?? '[]'}>
			<option value="[]">Include both endpoints</option>
			<option value="[)">Include lower, exclude upper</option>
			<option value="(]">Exclude lower, include upper</option>
			<option value="()">Exclude both endpoints</option>
		</select>
	</label>
{/if}
