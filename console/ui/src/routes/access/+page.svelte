<script lang="ts">
	import { enhance } from '$app/forms';
	import GrantValue from '#lib/components/GrantValue.svelte';
	import { grantLabel, policyKey } from '#lib/policy.js';
	import { resolve } from '$app/paths';
	import { page } from '$app/state';
	import { Plus } from '@lucide/svelte';
	import { SvelteSet } from 'svelte/reactivity';
	import DeleteButton from '#lib/components/DeleteButton.svelte';
	import EditButton from '#lib/components/EditButton.svelte';
	import Field from '#lib/components/Field.svelte';
	import FilterForm from '#lib/components/FilterForm.svelte';
	import FormAlert from '#lib/components/FormAlert.svelte';
	import FormDialog from '#lib/components/FormDialog.svelte';
	import LogSection from './LogSection.svelte';
	import PageHeader from '#lib/components/PageHeader.svelte';
	import Pager from '#lib/components/Pager.svelte';
	import Section from '#lib/components/Section.svelte';
	import SubmitButton from '#lib/components/SubmitButton.svelte';
	import Table from '#lib/components/Table.svelte';
	import { Submission } from '#lib/enhance.svelte.js';
	import type { PolicyRow } from '#lib/types.js';
	import type { PageProps } from './$types';

	let { data, form }: PageProps = $props();

	let editing = $state<PolicyRow | null>(null);
	let removing = $state<PolicyRow | null>(null);
	const gone = new SvelteSet<string>();

	const policyRowKey = policyKey;
	const scopeLabel = (scope: string) => (scope === '' ? '*' : scope);
	const rows = $derived(data.policy.filter((row) => !gone.has(policyRowKey(row))));
	const add = new Submission();
	const update = new Submission({
		inline: true,
		onupdated: () => {
			editing = null;
		}
	});
	const remove = new Submission({
		inline: true,
		begin: () => {
			const key = removing ? policyRowKey(removing) : '';

			gone.add(key);

			return () => gone.delete(key);
		},
		onsuccess: () => {
			removing = null;
		}
	});
</script>

<PageHeader title="Access">
	<form method="GET" action={resolve('/access')}>
		<label class="flex items-center gap-2 text-sm">
			<span class="text-base-content/70">Scope</span>
			<select class="select select-sm" name="scope" onchange={(event) => event.currentTarget.form?.requestSubmit()}>
				{#each data.scopes as name (name)}<option selected={name === data.scope}>{name}</option>{/each}
			</select>
		</label>
		<noscript><button class="btn btn-sm" type="submit">Show</button></noscript>
	</form>
</PageHeader>

<FormAlert {form} />

{#if data.scope}
	<Section title="Access policy">
		<p class="text-sm text-base-content/70">
			A grant covers its scope and what is below it. Every managed scope stays inside the token project. Updates queue a
			proxy reload that invalidates cached answers.
		</p>
		<FilterForm
			action={resolve('/access')}
			label="Search the policy"
			params={page.url.searchParams}
			own={['q']}
			pages={['page']}
			submit="Search"
		>
			<Field label="Subject or value contains" name="q" defaultValue={page.url.searchParams.get('q') ?? ''} />
		</FilterForm>
		<Table
			head={['Scope', 'Subject', 'Attribute', 'Value', '']}
			caption="Access policy"
			count={rows.length}
			empty="No policy matches this search."
		>
			{#each rows as row (policyRowKey(row))}
				<tr>
					<td>{scopeLabel(row.scope)}</td>
					<td>{row.subject}</td>
					<td>{row.attribute ?? ''}</td>
					<td>{grantLabel(row)}</td>
					<td class="whitespace-nowrap">
						{#if data.can.edit}<EditButton aria-label="Edit {row.subject}" onclick={() => (editing = row)} />{/if}
						{#if data.can.delete}<DeleteButton
								aria-label="Delete {row.subject}"
								onclick={() => (removing = row)}
							/>{/if}
					</td>
				</tr>
			{/each}
		</Table>
		<Pager
			page={data.policyPage}
			shown={rows.length}
			total={data.policyTotal}
			action={resolve('/access')}
			params={page.url.searchParams}
			pageKeys={['page']}
		/>
		{#if data.can.create}
			<form
				method="POST"
				action={`?/add&scope=${encodeURIComponent(data.scope)}`}
				use:enhance={add.submit}
				class="toolbar"
			>
				<label class="flex flex-col gap-1 text-sm">
					<span>Scope</span>
					<select class="select select-sm" name="scope">
						{#each data.scopes as name (name)}<option selected={name === data.scope}>{name}</option>{/each}
					</select>
				</label>
				<Field label="Subject" name="subject" placeholder="subject" required />
				<Field label="Attribute" name="attribute" placeholder="attribute" required />
				<GrantValue multiple />
				<SubmitButton class="btn-primary btn-sm" pending={add.pending}><Plus size={14} /> Add</SubmitButton>
				<p id="unit-id-help" class="basis-full text-xs text-base-content/60">
					One id, or several separated by a comma or a new line. For every row use attribute * and value *.
				</p>
			</form>
		{/if}
	</Section>

	<LogSection log={data.log} total={data.logTotal} page={data.logPage} params={page.url.searchParams} />
{:else}
	<p class="text-base-content/70">No scope to show.</p>
{/if}

<FormDialog
	open={editing !== null}
	title="Edit access policy of {editing?.subject ?? ''}"
	action={`?/edit&scope=${encodeURIComponent(data.scope ?? '')}`}
	submission={update}
	onclose={() => (editing = null)}
>
	{#if editing}
		<input type="hidden" name="old_scope" value={editing.scope} />
		<input type="hidden" name="old_subject" value={editing.subject} />
		<input type="hidden" name="old_attribute" value={editing.attribute ?? ''} />
		<input type="hidden" name="old_value" value={editing.value ?? ''} />
		<input type="hidden" name="old_interval" value={JSON.stringify(editing.interval)} />
		<Field label="Subject" name="subject" value={editing.subject} required />
		<Field label="Attribute" name="attribute" value={editing.attribute ?? ''} required />
		<GrantValue value={editing.value} interval={editing.interval} />
	{/if}
</FormDialog>

<FormDialog
	open={removing !== null}
	title="Delete access policy of {removing?.subject ?? ''}"
	action={`?/remove&scope=${encodeURIComponent(data.scope ?? '')}`}
	submission={remove}
	onclose={() => (removing = null)}
	confirm="Delete"
	danger
>
	{#if removing}
		<p>
			{removing.subject} loses access to {removing.attribute}:{grantLabel(removing)} in {scopeLabel(removing.scope)}.
			The change takes effect immediately.
		</p>
		<input type="hidden" name="old_scope" value={removing.scope} />
		<input type="hidden" name="old_subject" value={removing.subject} />
		<input type="hidden" name="old_attribute" value={removing.attribute ?? ''} />
		<input type="hidden" name="old_value" value={removing.value ?? ''} />
		<input type="hidden" name="old_interval" value={JSON.stringify(removing.interval)} />
	{/if}
</FormDialog>
