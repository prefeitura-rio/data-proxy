import { resolve } from '$app/paths';
import * as v from 'valibot';
import { error, fail, redirect } from '@sveltejs/kit';
import { parsePage, rangeQuery } from '#lib/list.js';
import { collectLines } from '#lib/logs.js';
import { controlMessage } from '#lib/messages.js';
import { can } from '#lib/permissions.js';
import { api, need } from '#lib/server/api.js';
import { SYNCS } from '#lib/server/postgrest.js';
import { LogLine, Run, Step, Task } from '#lib/types.js';
import type { Actions, PageServerLoad } from './$types';

const PAGE = 50;
const LINES = 500;
const MAX_LINES = 5000;

export const load: PageServerLoad = async ({ locals, parent, params, url, depends }) => {
	depends('app:run');
	const { permissions } = await parent();

	if (!can(permissions, 'read_sync')) {
		error(403, "You aren't allowed to do this.");
	}

	const client = api(locals.session);
	const id = encodeURIComponent(params.id);
	const tasksPage = parsePage(url.searchParams, PAGE, 'tasks_page');
	const stepsPage = parsePage(url.searchParams, PAGE, 'steps_page');
	const asked = Number(url.searchParams.get('lines') ?? LINES);
	const lines = Number.isInteger(asked) && asked >= LINES ? Math.min(asked, MAX_LINES) : LINES;
	const [runs, tasks, steps, logs] = await Promise.all([
		client.get(`/rpc/run?id=${id}`, v.array(Run), SYNCS),
		client.page(`/tasks?run_id=eq.${id}&order=created_at&${rangeQuery(tasksPage)}`, v.array(Task), SYNCS),
		client.page(`/steps?run_id=eq.${id}&order=started_at,function_id&${rangeQuery(stepsPage)}`, v.array(Step), SYNCS),
		collectLines(
			async (limit, offset) =>
				need(
					await client.page(
						`/logs?run_id=eq.${id}&order=logged_at.asc&limit=${limit}&offset=${offset}`,
						v.array(LogLine),
						SYNCS
					)
				),
			lines
		)
	]);
	const run = need(runs)[0];

	if (!run) {
		error(404, 'No such run');
	}

	const taskRows = need(tasks);
	const stepRows = need(steps);
	const logRows = logs;

	return {
		run,
		permissions,
		tasks: taskRows.rows,
		tasksTotal: taskRows.total,
		tasksPage,
		steps: stepRows.rows,
		stepsTotal: stepRows.total,
		stepsPage,
		logs: logRows.rows,
		logsTotal: logRows.total,
		lines
	};
};

const control =
	(action: 'cancel' | 'resume', done: string): Actions[string] =>
	async ({ locals, params }) => {
		const result = await api(locals.session).rpc('run', v.unknown(), { action, id: params.id }, SYNCS);

		return result.ok
			? { toast: done }
			: fail(result.status, {
					message: controlMessage(result) ?? result.message
				});
	};

export const actions: Actions = {
	cancel: control('cancel', 'Cancel requested. The run stops at its next step.'),
	resume: control('resume', 'Resume requested. The run continues from its last finished step.'),
	retry: async ({ locals, params }) => {
		const result = await api(locals.session).rpc(
			'run',
			v.object({ action: v.string(), id: v.string() }),
			{ action: 'retry', id: params.id },
			SYNCS
		);

		if (!result.ok) {
			return fail(result.status, {
				message: controlMessage(result) ?? result.message
			});
		}

		redirect(303, resolve('/sync/runs/[id]', { id: result.data.id }));
	}
};
