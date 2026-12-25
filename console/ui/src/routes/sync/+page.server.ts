import * as v from 'valibot';
import { error, fail } from '@sveltejs/kit';
import { text } from '#lib/forms.js';
import { can } from '#lib/permissions.js';
import { inProject, schemaPattern } from '#lib/projects.js';
import { api, need } from '#lib/server/api.js';
import { SYNCS } from '#lib/server/postgrest.js';
import { containsFilter, parsePage, rangeQuery } from '#lib/list.js';
import { startRunMessage, writeMessage } from '#lib/messages.js';
import { runFilters } from '#lib/runs.js';
import { ErrorRow, Overview, Queue, Run, Schedule } from '#lib/types.js';
import type { Actions, PageServerLoad } from './$types';

const PAGE = 25;
const ERRORS_PAGE = 10;

export const load: PageServerLoad = async ({ locals, parent, url, depends }) => {
	depends('app:sync');
	const { permissions, project } = await parent();

	if (!can(permissions, 'read_sync')) {
		error(403, "You aren't allowed to do this.");
	}

	const client = api(locals.session);
	const page = parsePage(url.searchParams, PAGE);
	const errorsPage = parsePage(url.searchParams, ERRORS_PAGE, 'errors_page');
	const inside = project === null ? '' : `&name=like.${schemaPattern(project)}`;
	const overview = await client.get(`/overview?order=name${inside}`, v.array(Overview), SYNCS);
	const names = need(overview).map((card) => card.name);
	const [runs, queues, schedules, errors] = await Promise.all([
		client.page(
			`/rpc/run?order=created_at.desc&${rangeQuery(page)}${runFilters(url.searchParams, project === null ? null : names)}`,
			v.array(Run),
			SYNCS
		),
		client.get('/queues?order=name', v.array(Queue), SYNCS),
		client.get(
			`/rpc/schedule?order=name${project === null ? '' : `&schema=like.${schemaPattern(project)}`}`,
			v.array(Schedule),
			SYNCS
		),
		client.page(
			`/errors?${rangeQuery(errorsPage)}${containsFilter(['reason'], url.searchParams.get('reason') ?? '')}${project === null ? '' : `&fields->>schema=like.${schemaPattern(project)}`}`,
			v.array(ErrorRow),
			SYNCS
		)
	]);
	const runRows = need(runs);
	const errorRows = need(errors);

	return {
		overview: need(overview),
		runs: runRows.rows,
		runsTotal: runRows.total,
		page,
		errorsPage,
		queues: need(queues),
		schedules: need(schedules),
		errors: errorRows.rows,
		errorsTotal: errorRows.total,
		project,
		canStart: can(permissions, 'start_sync'),
		canControl: can(permissions, 'control_sync')
	};
};

const schedule =
	(action: 'pause' | 'resume', done: string): Actions[string] =>
	async ({ locals, request }) => {
		const result = await api(locals.session).rpc(
			'schedule',
			v.unknown(),
			{ action, name: text(await request.formData(), 'name') },
			SYNCS
		);

		return result.ok ? { toast: done } : fail(result.status, { scheduleMessage: result.message });
	};

export const actions: Actions = {
	pause: schedule('pause', 'Pause requested.'),
	resume: schedule('resume', 'Resume requested.'),
	set: async ({ locals, request }) => {
		const form = await request.formData();
		const result = await api(locals.session).rpc(
			'schedule',
			v.unknown(),
			{
				action: 'set',
				name: text(form, 'name'),
				cron: text(form, 'cron').trim()
			},
			SYNCS
		);

		return result.ok ? { toast: 'Change requested.' } : fail(result.status, { message: writeMessage(result) });
	},
	start: async ({ locals, request }) => {
		const form = await request.formData();
		const project = text(form, 'project');
		const schemas = form
			.getAll('schemas')
			.filter((value): value is string => typeof value === 'string' && inProject(value, project));
		const tables = text(form, 'tables')
			.split('\n')
			.map((line) => line.trim())
			.filter(Boolean);

		const result = await api(locals.session).rpc(
			'run',
			v.object({ action: v.string(), id: v.string() }),
			{ action: 'start', schemas, tables },
			SYNCS
		);

		return result.ok
			? { toast: `Run ${result.data.id} started.`, run: result.data.id }
			: fail(result.status, {
					message: startRunMessage(result) ?? result.message
				});
	}
};
