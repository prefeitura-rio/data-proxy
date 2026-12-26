import * as v from 'valibot';
import { resolve } from '$app/paths';
import { error, redirect } from '@sveltejs/kit';
import { decodeIdentity } from '#lib/identity.js';
import { tabsFor } from '#lib/permissions.js';
import { chooseProject } from '#lib/projects.js';
import { api } from '#lib/server/api.js';
import { CONFIG } from '#lib/server/postgrest.js';
import { ProjectRow } from '#lib/types.js';
import { clearSession } from '#lib/server/auth.js';
import type { LayoutServerLoad } from './$types';

/** The projects that the token reaches: its own, or every project that the database lets an operator read. */
async function projectsOf(locals: App.Locals, identity: ReturnType<typeof decodeIdentity>): Promise<string[]> {
	if (identity === null) {
		return [];
	}

	if (identity.project !== '*') {
		return [identity.project];
	}

	const result = await api(locals.session).get(
		'/projects?select=name&order=name',
		v.array(v.pick(ProjectRow, ['name'])),
		CONFIG
	);

	return result.ok ? result.data.map((row) => row.name) : [];
}

/** A token without a role gets 401 from PostgREST, and signing in again gives the same token, so this page ends the loop. */
export const load: LayoutServerLoad = async ({ locals, cookies, url }) => {
	const identity = decodeIdentity(locals.session.accessToken);

	if (identity?.role === '') {
		if (url.pathname !== resolve('/no-access')) {
			redirect(303, resolve('/no-access'));
		}

		return { permissions: [], tabs: [], identity, projects: [], project: null };
	}

	const result = await api(locals.session).get('/rpc/permissions', v.array(v.string()), CONFIG);

	if (!result.ok && result.status === 401) {
		clearSession(cookies);
		redirect(303, `${resolve('/auth/login')}?next=${encodeURIComponent(url.pathname)}`);
	}

	if (!result.ok) {
		error(result.status >= 400 && result.status < 600 ? result.status : 502, result.message);
	}

	const names = await projectsOf(locals, identity);

	return {
		permissions: result.data,
		tabs: tabsFor(result.data),
		identity,
		projects: names,
		project: chooseProject(url.searchParams.get('project'), names)
	};
};
