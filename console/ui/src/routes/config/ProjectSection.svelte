<script lang="ts">
	import { enhance } from '$app/forms';
	import { goto } from '$app/navigation';
	import { resolve } from '$app/paths';
	import { Plus } from '@lucide/svelte';
	import { SvelteSet } from 'svelte/reactivity';
	import DeleteButton from '#lib/components/DeleteButton.svelte';
	import Field from '#lib/components/Field.svelte';
	import FormDialog from '#lib/components/FormDialog.svelte';
	import Section from '#lib/components/Section.svelte';
	import SubmitButton from '#lib/components/SubmitButton.svelte';
	import Table from '#lib/components/Table.svelte';
	import { Submission } from '#lib/enhance.svelte.js';
	import type { Can } from '#lib/permissions.js';
	import { DEFAULT_PROJECT, withProject } from '#lib/projects.js';
	import type { ProjectRow, SchemaRow } from '#lib/types.js';

	let {
		projects,
		schemas,
		can,
		boundProject,
		operator
	}: {
		projects: ProjectRow[];
		schemas: SchemaRow[];
		can: Can;
		boundProject: string | null;
		operator: boolean;
	} = $props();

	let removing = $state<ProjectRow | null>(null);
	const gone = new SvelteSet<string>();

	const rows = $derived(projects.filter((project) => !gone.has(project.name)));
	const countProjectSchemas = (name: string) => schemas.filter((schema) => schema.project === name).length;
	let added = $state('');
	const create = new Submission({
		onupdated: () => {
			if (operator && added !== '') {
				void goto(resolve(`/config${withProject(added)}`));
			}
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
</script>

<Section title="Projects">
	<Table head={['Name', 'Schemas', '']} caption="Projects" count={rows.length} empty="No project yet.">
		{#each rows as project (project.name)}
			<tr>
				<td>{project.name}</td>
				<td>{countProjectSchemas(project.name)}</td>
				<td class="whitespace-nowrap">
					{#if can.delete && project.name !== DEFAULT_PROJECT && countProjectSchemas(project.name) === 0}
						<DeleteButton onclick={() => (removing = project)} />
					{/if}
				</td>
			</tr>
		{/each}
	</Table>

	{#if can.create && boundProject !== null && (operator || !rows.some((row) => row.name === boundProject))}
		<form method="POST" action="?/createProject" use:enhance={create.submit} class="toolbar">
			<Field
				label="Name"
				name="name"
				value={operator ? '' : boundProject}
				readonly={!operator}
				required
				oninput={(event: Event & { currentTarget: HTMLInputElement }) => (added = event.currentTarget.value.trim())}
			/>
			<SubmitButton class="btn-primary btn-sm" pending={create.pending}><Plus size={14} /> Add project</SubmitButton>
		</form>
	{/if}
</Section>

<FormDialog
	open={removing !== null}
	title="Delete project {removing?.name ?? ''}"
	action="?/deleteProject"
	submission={remove}
	onclose={() => (removing = null)}
	confirm="Delete"
	danger
>
	{#if removing}
		<p>The project has no schema. This deletes only the project.</p>
		<input type="hidden" name="name" value={removing.name} />
	{/if}
</FormDialog>
