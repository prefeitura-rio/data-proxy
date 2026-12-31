import * as v from 'valibot';
import { error, fail } from '@sveltejs/kit';
import { list, optional, text, whole } from '#lib/forms.js';
import { containsFilter, parsePage, rangeQuery } from '#lib/list.js';
import { projectProblem, schemaConnectionProblem, schemaPattern, schemaPayload, schemaProblem } from '#lib/projects.js';
import { parseRules } from '#lib/rules.js';
import { can } from '#lib/permissions.js';
import { decodeIdentity } from '#lib/identity.js';
import { writeMessage } from '#lib/messages.js';
import { api, need } from '#lib/server/api.js';
import { API, CONFIG, type Result } from '#lib/server/postgrest.js';
import {
	ConnectionRow,
	HistoryRow,
	Health,
	ImportChange,
	ProjectRow,
	RulesRow,
	SchemaRow,
	Synced,
	TableName,
	TableRow
} from '#lib/types.js';
import type { Actions, PageServerLoad } from './$types';

const TABLES_PAGE = 25;
const HISTORY_PAGE = 25;
const OBJECTS = ['projects', 'schemas', 'tables', 'rls'];

export const load: PageServerLoad = async ({ locals, parent, url, depends }) => {
	depends('app:config');
	const { permissions, project, identity } = await parent();

	if (!can(permissions, 'read_config')) {
		error(403, "You aren't allowed to do this.");
	}

	const client = api(locals.session);
	const tablesPage = parsePage(url.searchParams, TABLES_PAGE, 'tables_page');
	const historyPage = parsePage(url.searchParams, HISTORY_PAGE, 'history_page');
	const like = project === null ? '' : `like.${schemaPattern(project)}`;
	const [connections, projects, schemas, tableNames, rls, health] = await Promise.all([
		client.get('/connections?select=name,type&order=name', v.array(ConnectionRow), CONFIG),
		client.get(
			`/projects?order=name${project === null ? '' : `&name=eq.${encodeURIComponent(project)}`}`,
			v.array(ProjectRow),
			CONFIG
		),
		client.get(
			`/schemas?order=name${project === null ? '' : `&project=eq.${encodeURIComponent(project)}`}`,
			v.array(SchemaRow),
			CONFIG
		),
		client.get(`/tables?select=name,schema&order=schema,name${like && `&schema=${like}`}`, v.array(TableName), CONFIG),
		client.rpc('rules', v.array(RulesRow), undefined, CONFIG),
		client.get(`/health?order=name${like && `&name=${like}`}`, v.array(Health), API)
	]);
	const schemaRows = need(schemas);
	const schemaFilter = schemaRows.some((row) => row.name === url.searchParams.get('table_schema'))
		? `&schema=eq.${encodeURIComponent(url.searchParams.get('table_schema') ?? '')}`
		: '';
	const historySchema = url.searchParams.get('history_schema') ?? '';
	const historyObject = url.searchParams.get('history_object') ?? '';
	const historyFilter =
		(schemaRows.some((row) => row.name === historySchema)
			? `&schema_name=eq.${encodeURIComponent(historySchema)}`
			: '') + (OBJECTS.includes(historyObject) ? `&object=eq.${historyObject}` : '');
	const [historyAnswer, shownAnswer] = await Promise.all([
		client.page(
			`/audit?order=changed_at.desc,id.desc&${rangeQuery(historyPage)}${project === null ? '' : `&or=(schema_name.${like},and(object.eq.projects,key.eq.${encodeURIComponent(project)}))`}${historyFilter}`,
			v.array(HistoryRow),
			CONFIG
		),
		client.page(
			`/tables?order=schema,name&${rangeQuery(tablesPage)}${like && `&schema=${like}`}${schemaFilter}${containsFilter(['name'], url.searchParams.get('table_q') ?? '')}`,
			v.array(TableRow),
			CONFIG
		)
	]);
	const history = need(historyAnswer);
	const shown = need(shownAnswer);
	const synced =
		shown.rows.length === 0
			? []
			: need(
					await client.get(
						`/synced?name=in.(${shown.rows.map((row) => encodeURIComponent(`"${row.name}"`)).join(',')})&order=schema,name`,
						v.array(Synced),
						API
					)
				);

	return {
		boundProject: project,
		operator: identity?.project === '*',
		connections: need(connections),
		projects: need(projects),
		schemas: schemaRows,
		tables: shown.rows,
		tablesTotal: shown.total,
		tablesPage,
		history: history.rows,
		historyTotal: history.total,
		historyPage,
		tableNames: need(tableNames),
		rls: need(rls).filter((row) => need(tableNames).some((table) => table.name === row.table)),
		health: need(health),
		synced,
		can: {
			create: can(permissions, 'create_config'),
			edit: can(permissions, 'edit_config'),
			delete: can(permissions, 'delete_config'),
			import: can(permissions, 'import_config')
		}
	};
};

const done = (result: Result<unknown>) =>
	result.ok ? { toast: 'Saved.' } : fail(result.status, { message: writeMessage(result) });

/** Read the document of an import from the uploaded file, or from the text that the preview kept. */
async function documentText(form: FormData): Promise<string | null> {
	const file = form.get('document');

	if (file instanceof File && file.size > 0) {
		return file.text();
	}

	const kept = form.get('document_text');

	return typeof kept === 'string' && kept !== '' ? kept : null;
}

/** The token reaches a project when it is bound to it, or when it holds the project `*` of an operator. */
function reaches(accessToken: string, project: string): boolean {
	const bound = decodeIdentity(accessToken)?.project;

	return bound === '*' || bound === project;
}

function parseJson(text: string): unknown {
	try {
		return JSON.parse(text);
	} catch {
		return undefined;
	}
}

export const actions: Actions = {
	createProject: async ({ locals, request }) => {
		const name = text(await request.formData(), 'name');
		if (!reaches(locals.session.accessToken, name)) {
			return fail(403, { message: 'The project must match the token.' });
		}
		const problem = projectProblem(name);

		return problem
			? fail(400, { message: problem })
			: done(await api(locals.session).post('/projects', { name }, CONFIG));
	},
	deleteProject: async ({ locals, request }) => {
		const raw = text(await request.formData(), 'name');
		if (!reaches(locals.session.accessToken, raw)) {
			return fail(403, { message: 'The project must match the token.' });
		}
		const name = encodeURIComponent(raw);

		return done(await api(locals.session).delete(`/projects?name=eq.${name}`, CONFIG));
	},
	createSchema: async ({ locals, request }) => {
		const form = await request.formData();
		const connectionProblem = schemaConnectionProblem(form);
		if (connectionProblem) {
			return fail(400, { message: connectionProblem });
		}
		const payload = schemaPayload(form);
		if (!reaches(locals.session.accessToken, payload.project)) {
			return fail(403, { message: 'The project must match the token.' });
		}
		const problem = schemaProblem(payload.project, payload.short_name);

		return problem
			? fail(400, { message: problem })
			: done(await api(locals.session).post('/schemas', payload, CONFIG));
	},
	updateSchema: async ({ locals, request }) => {
		const form = await request.formData();
		const problem = schemaConnectionProblem(form);
		if (problem) {
			return fail(400, { message: problem });
		}
		const name = encodeURIComponent(text(form, 'name'));

		return done(
			await api(locals.session).patch(
				`/schemas?name=eq.${name}`,
				{
					connection: text(form, 'connection'),
					claim: optional(form, 'claim'),
					encrypted: form.get('encrypted') === 'on'
				},
				CONFIG
			)
		);
	},
	deleteSchema: async ({ locals, request }) => {
		const form = await request.formData();
		const name = text(form, 'name');

		if (text(form, 'confirm') !== name) {
			return fail(400, {
				message: 'Type the name of the schema to delete it.'
			});
		}

		return done(await api(locals.session).delete(`/schemas?name=eq.${encodeURIComponent(name)}`, CONFIG));
	},
	createTable: async ({ locals, request }) => {
		const form = await request.formData();
		const strategy = text(form, 'strategy') || 'full';

		return done(
			await api(locals.session).post(
				'/tables',
				{
					name: text(form, 'name'),
					schema: text(form, 'schema'),
					strategy
				},
				CONFIG
			)
		);
	},
	updateTable: async ({ locals, request }) => {
		const form = await request.formData();
		const name = encodeURIComponent(text(form, 'name'));

		return done(
			await api(locals.session).patch(
				`/tables?name=eq.${name}`,
				{
					strategy: text(form, 'strategy') || 'full',
					n: whole(form, 'n'),
					cache_ttl: whole(form, 'cache_ttl'),
					sort: list(form, 'sort')
				},
				CONFIG
			)
		);
	},
	deleteTable: async ({ locals, request }) => {
		const name = encodeURIComponent(text(await request.formData(), 'name'));

		return done(await api(locals.session).delete(`/tables?name=eq.${name}`, CONFIG));
	},
	saveRules: async ({ locals, request }) => {
		const form = await request.formData();
		const rules = parseRules(form);

		if (!rules.ok) {
			return fail(400, { message: rules.message });
		}

		return done(
			await api(locals.session).rpc(
				'rules',
				v.unknown(),
				{
					table: text(form, 'table_name'),
					groups: rules.rows
				},
				CONFIG
			)
		);
	},
	preview: async ({ locals, request }) => {
		const text = await documentText(await request.formData());

		if (text === null) {
			return fail(400, { message: 'Choose a configuration file.' });
		}

		const document = parseJson(text);

		if (document === undefined) {
			return fail(400, { message: 'The file is not valid JSON.' });
		}

		const result = await api(locals.session).rpc(
			'current',
			v.object({ preview: v.boolean(), changes: v.array(ImportChange) }),
			{ document, preview: true },
			CONFIG
		);

		return result.ok
			? { preview: result.data.changes, documentText: text }
			: fail(result.status, { message: writeMessage(result) });
	},
	import: async ({ locals, request }) => {
		const text = await documentText(await request.formData());

		if (text === null) {
			return fail(400, { message: 'Choose a configuration file.' });
		}

		const document = parseJson(text);

		if (document === undefined) {
			return fail(400, { message: 'The file is not valid JSON.' });
		}

		return done(await api(locals.session).rpc('current', v.unknown(), { document }, CONFIG));
	}
};
