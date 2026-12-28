<script lang="ts">
	import { enhance } from '$app/forms';
	import { Plus } from '@lucide/svelte';
	import { SvelteSet } from 'svelte/reactivity';
	import Check from '#lib/components/Check.svelte';
	import DeleteButton from '#lib/components/DeleteButton.svelte';
	import EditButton from '#lib/components/EditButton.svelte';
	import Field from '#lib/components/Field.svelte';
	import FormDialog from '#lib/components/FormDialog.svelte';
	import Section from '#lib/components/Section.svelte';
	import SubmitButton from '#lib/components/SubmitButton.svelte';
	import Table from '#lib/components/Table.svelte';
	import { Submission } from '#lib/enhance.svelte.js';
	import type { Can } from '#lib/permissions.js';
	import { DEFAULT_PROJECT, groupByProject, physicalName } from '#lib/projects.js';
	import type { ConnectionRow, Health, ProjectRow, SchemaRow } from '#lib/types.js';

	let {
		connections,
		projects,
		schemas,
		health,
		can,
		boundProject
	}: {
		connections: ConnectionRow[];
		projects: ProjectRow[];
		schemas: SchemaRow[];
		health: Health[];
		can: Can;
		boundProject: string | null;
	} = $props();

	let editing = $state<SchemaRow | null>(null);
	let removing = $state<SchemaRow | null>(null);
	let typed = $state('');
	const gone = new SvelteSet<string>();

	const rows = $derived(schemas.filter((schema) => !gone.has(schema.name)));
	const groups = $derived(groupByProject(projects, rows));
	const project = $derived(boundProject ?? DEFAULT_PROJECT);
	let shortName = $state('');
	const name = $derived(physicalName(project, shortName.trim()));
	const create = new Submission();
	const update = new Submission({
		inline: true,
		onsuccess: () => {
			editing = null;
		}
	});
	const remove = new Submission({
		inline: true,
		begin: () => {
			const name = removing?.name ?? '';

			gone.add(name);

			return () => gone.delete(name);
		},
		onsuccess: () => {
			removing = null;
		}
	});

	const schemaStatus = (name: string) => {
		const row = health.find((item) => item.name === name);

		return row?.schema_exists ? `ready, ${row.view_count} views` : 'provisioning';
	};
</script>

<Section title="Schemas">
	<Table
		head={['Name', 'Project', 'Connection', 'Claim', 'Encrypted', 'Health', '']}
		caption="Schemas"
		count={rows.length}
		empty="No schema yet."
	>
		{#each groups as group (group.project)}
			{#each group.schemas as schema (schema.name)}
				<tr>
					<td>{schema.name}</td>
					<td>{schema.project}</td>
					<td>{schema.connection}</td>
					<td>{schema.claim ?? ''}</td>
					<td>
						{#if schema.encrypted}<span class="badge badge-soft badge-sm badge-warning">yes</span>{:else}no{/if}
					</td>
					<td>
						<span
							class={[
								'badge badge-soft badge-sm',
								schemaStatus(schema.name) === 'provisioning' ? 'badge-warning' : 'badge-success'
							]}
						>
							{#if schemaStatus(schema.name) === 'provisioning'}<span
									class="loading loading-xs loading-spinner"
									aria-hidden="true"
								></span>{/if}
							{schemaStatus(schema.name)}
						</span>
					</td>
					<td class="whitespace-nowrap">
						{#if can.edit}<EditButton onclick={() => (editing = schema)} />{/if}
						{#if can.delete}
							<DeleteButton
								onclick={() => {
									typed = '';
									removing = schema;
								}}
							/>
						{/if}
					</td>
				</tr>
			{/each}
		{/each}
	</Table>

	{#if can.create}
		<form method="POST" action="?/createSchema" use:enhance={create.submit} class="toolbar">
			<Field label="Project" name="project" value={project} readonly required />
			<Field
				label="Short name"
				name="short_name"
				placeholder="short name"
				required
				oninput={(event: Event & { currentTarget: HTMLInputElement }) => (shortName = event.currentTarget.value)}
			/>
			<label class="flex flex-col gap-1 text-sm">
				<span>Connection</span>
				<select class="select select-sm" name="connection" required value="">
					<option value="" disabled>Choose a connection</option>
					{#each connections as connection (connection.name)}
						<option value={connection.name}>{connection.name} ({connection.type})</option>
					{/each}
				</select>
			</label>
			<Field label="Claim" name="claim" placeholder="claim" />
			<Check label="encrypted" name="encrypted" />
			<SubmitButton class="btn-primary btn-sm" pending={create.pending}><Plus size={14} /> Add schema</SubmitButton>
		</form>
		<p class="text-sm text-base-content/70">
			Name in the database and in the API: <code>{shortName.trim() === '' ? '…' : name}</code>
		</p>
	{/if}
</Section>

<FormDialog
	open={editing !== null}
	title="Edit schema {editing?.name ?? ''}"
	action="?/updateSchema"
	submission={update}
	onclose={() => (editing = null)}
>
	{#if editing}
		<input type="hidden" name="name" value={editing.name} />
		<label class="flex flex-col gap-1 text-sm">
			<span>Connection</span>
			<select class="select w-full" name="connection" required value={editing.connection}>
				<option value="" disabled>Choose a connection</option>
				{#each connections as connection (connection.name)}
					<option value={connection.name}>{connection.name} ({connection.type})</option>
				{/each}
			</select>
		</label>
		<Field label="Claim" name="claim" placeholder="claim" value={editing.claim ?? ''} />
		<Check label="encrypted" name="encrypted" checked={editing.encrypted} />
	{/if}
</FormDialog>

<FormDialog
	open={removing !== null}
	title="Delete schema {removing?.name ?? ''}"
	action="?/deleteSchema"
	submission={remove}
	onclose={() => (removing = null)}
	confirm="Delete"
	danger
	disabled={typed !== removing?.name}
>
	{#if removing}
		<p>
			This deletes the data files of the schema in S3, its schema in the catalog, and its schema in the database. Nobody
			can undo it. Type the name of the schema to confirm.
		</p>
		<input type="hidden" name="name" value={removing.name} />
		<input class="input w-full" name="confirm" bind:value={typed} autocomplete="off" aria-label="Name of the schema" />
	{/if}
</FormDialog>
