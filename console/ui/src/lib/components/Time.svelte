<script lang="ts">
	import { fullTime, shortTime } from '#lib/time.js';

	let { value }: { value: string | null } = $props();

	function localize(node: HTMLTimeElement) {
		if (value !== null) {
			node.textContent = shortTime(value, Date.now());
			node.title = fullTime(value);
		}
	}
</script>

{#if value !== null}<time datetime={value} {@attach localize}>
		{value}
	</time>{/if}
