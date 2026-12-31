import { randomUUID } from 'node:crypto';
import { readFile, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { expect, type BrowserContext, type Page } from '@playwright/test';
import * as v from 'valibot';
import { Grant } from '../../src/lib/types';
import { BASE, Given, hydrated, saved, Then, When, type World } from '../fixtures';
import { PASSWORD, sessionFile } from '../session';

/** Read the first bytes of a link. The link is signed for its own host, so the request keeps that host. */
async function statusOf(link: string | URL): Promise<number> {
	const response = await fetch(link, { headers: { range: 'bytes=0-3' } });

	return response.status;
}

/** The first data link of the grant that the last request returned. */
function firstLink(world: World): string {
	const link = world.grant?.tables[0]?.files[0]?.data;

	expect(link, 'The scenario has no grant').toBeDefined();

	return link ?? '';
}

/** Sign in through the page of the identity provider. */
async function signInThroughPage(page: Page, user: string): Promise<void> {
	await page.fill('#username', user);
	await page.fill('#password', PASSWORD);
	await page.click('#kc-login');
	await page.waitForURL(/console\.localhost/);
}

const Session = v.object({
	cookies: v.array(
		v.object({
			name: v.string(),
			value: v.string(),
			domain: v.string(),
			path: v.string(),
			expires: v.number(),
			httpOnly: v.boolean(),
			secure: v.boolean(),
			sameSite: v.picklist(['Strict', 'Lax', 'None'])
		})
	)
});

/** The cookies that the setup project saved for a user, or nothing when it saved none. */
async function savedCookies(user: string) {
	try {
		return v.parse(Session, JSON.parse(await readFile(sessionFile(user), 'utf8'))).cookies;
	} catch {
		return undefined;
	}
}

/** Put the console cookies of a user in the context: the saved ones, or the ones that a sign-in through the page gives. */
async function signedIn(page: Page, context: BrowserContext, tags: string[], user: string): Promise<void> {
	const saved = tags.includes('@fresh-login') ? undefined : await savedCookies(user);

	if (saved) {
		await context.addCookies(saved);
		return;
	}

	await page.goto(BASE);
	await signInThroughPage(page, user);
}

Given('I sign in as {string}', async ({ page, context, $tags }, user: string) => {
	await signedIn(page, context, $tags, user);

	if (page.url() === 'about:blank') {
		await page.goto(BASE);
	}

	if (await page.locator('#username').isVisible()) {
		await signInThroughPage(page, user);
	}

	await hydrated(page);
});

Given('I am signed in as {string}', async ({ page, context, $tags }, user: string) => {
	await signedIn(page, context, $tags, user);
});

const mainNav = (page: Page, tab: string) =>
	page.getByRole('navigation', { name: 'Main' }).getByRole('link', { name: tab });

When('I open the {string} tab', async ({ page }, tab: string) => {
	await mainNav(page, tab).click();
	await expect(mainNav(page, tab)).toHaveAttribute('aria-current', 'page');
});

/** An admin reaches every schema, so the Access tab opens the first one. Open the schema of the seed. */
When('I open the Access tab of the schema {string}', async ({ page }, schema: string) => {
	await page.goto(`${BASE}/access?scope=${schema.replace('__', '.')}`);
	await expect(mainNav(page, 'Access')).toHaveAttribute('aria-current', 'page');
});

/** The empty path of the database is the scope `*`, so the address names it with a star. */
When('I open the Access tab of the scope {string}', async ({ page }, scope: string) => {
	await page.goto(`${BASE}/access?scope=${encodeURIComponent(scope)}`);
	await expect(mainNav(page, 'Access')).toHaveAttribute('aria-current', 'page');
});

const scopeOption = (page: Page, scope: string) =>
	page.locator('form[method="GET"] select[name="scope"]').getByRole('option', { name: scope, exact: true });

Then('the scope list has {string}', async ({ page }, scope: string) => {
	await expect(scopeOption(page, scope)).toHaveCount(1);
});

Then('the scope list has no {string}', async ({ page }, scope: string) => {
	await expect(scopeOption(page, scope)).toHaveCount(0);
});

Then('I see the {string} tab', async ({ page }, tab: string) => {
	await expect(mainNav(page, tab)).toBeVisible();
});

Then('I do not see the {string} tab', async ({ page }, tab: string) => {
	await expect(mainNav(page, tab)).toHaveCount(0);
});

Then('I see the {string} button', async ({ page }, name: string) => {
	await expect(page.getByRole('button', { name }).first()).toBeVisible();
});

Then('I do not see the {string} button', async ({ page }, name: string) => {
	await expect(page.getByRole('button', { name })).toHaveCount(0);
});

/** Call the console from the page, so that the request carries the cookie and the origin of the browser. */
async function post(
	page: Page,
	path: string,
	init: { body: string; type: string }
): Promise<{ status: number; text: string }> {
	return page.evaluate(
		async ({ path, init }) => {
			const response = await fetch(path, { method: 'POST', headers: { 'Content-Type': init.type }, body: init.body });

			return { status: response.status, text: await response.text() };
		},
		{ path, init }
	);
}

When('I post a run request directly', async ({ page, world }) => {
	const response = await post(page, `${BASE}/sync?/start`, {
		body: 'schemas=default__test&tables=',
		type: 'application/x-www-form-urlencoded'
	});
	world.lastStatus = response.status;
});

When('I start a run for the schema {string}', async ({ page }, schema: string) => {
	await page.getByRole('checkbox', { name: schema }).check();
	await page.getByRole('button', { name: 'Start run' }).click();
});

Then('I see that a run started', async ({ page, world }) => {
	const status = page.getByRole('status');

	await expect(status).toContainText(/Run \S+ started\./);
	world.runId = /Run (\S+) started\./.exec((await status.textContent()) ?? '')?.[1] ?? '';
	expect(world.runId).not.toBe('');
});

Then('the run list shows the status {string} for that run', async ({ page, world }, status: string) => {
	const row = page.getByRole('row').filter({ has: page.getByRole('link', { name: world.runId.slice(0, 8) }) });

	await expect(row).toContainText(status, { timeout: 30_000 });
});

When('I open the run that started', async ({ page, world }) => {
	await page.getByRole('link', { name: world.runId.slice(0, 8) }).click();
	await page.waitForURL(new RegExp(`${BASE}/sync/runs/${world.runId}(\\?project=[a-z0-9]+)?$`));
});

const SEEDED_RUN = '00000000-0000-4000-8000-0000000000f1';

When('I open the seeded run', async ({ page }) => {
	await page.goto(`${BASE}/sync/runs/${SEEDED_RUN}`);
	await hydrated(page);
});

const log = (page: Page) => page.locator('pre');

Then('the log shows {int} lines', async ({ page }, count: number) => {
	await expect
		.poll(async () => (await log(page).innerText()).split('\n').filter((line) => line.trim() !== '').length)
		.toBe(count);
});

Then('the log says {string}', async ({ page }, text: string) => {
	await expect(page.getByText(text)).toBeVisible();
});

When('I load more log lines', async ({ page }) => {
	await page.getByRole('button', { name: 'Load more lines' }).click();
});

Then('the log has no button to load more', async ({ page }) => {
	await expect(page.getByRole('button', { name: 'Load more lines' })).toHaveCount(0);
});

Then('I see the error {string}', async ({ page }, message: string) => {
	await expect(page.getByText(message)).toBeVisible();
});

When('I sign out', async ({ page }) => {
	await page.getByRole('button', { name: 'Sign out' }).click();
	await page.locator('#kc-logout').click();
});

Then('I am on the no-access page', async ({ page }) => {
	await expect(page.getByRole('heading', { name: 'No access' })).toBeVisible();
});

Then('I see the page of that run', async ({ page, world }) => {
	await expect(page.getByRole('heading', { name: `Run ${world.runId}` })).toBeVisible();
});

function listOf(page: Page, column: string) {
	const table = page.locator('table').filter({ has: page.getByRole('columnheader', { name: column, exact: true }) });

	return {
		rows: table.locator('tbody tr'),
		pager: table.locator('xpath=ancestor::div[contains(@class, "overflow-x-auto")][1]/following-sibling::nav[1]')
	};
}

Then('the list with the column {string} has {int} rows', async ({ page }, column: string, count: number) => {
	await expect(listOf(page, column).rows).toHaveCount(count);
});

Then('the list with the column {string} says {string}', async ({ page }, column: string, range: string) => {
	await expect(listOf(page, column).pager.getByTestId('range')).toContainText(range);
});

Then(
	'every row of the list with the column {string} shows {string}',
	async ({ page }, column: string, text: string) => {
		const { rows } = listOf(page, column);

		await expect(rows.first()).toBeVisible();
		await expect(rows.filter({ hasNotText: text })).toHaveCount(0);
	}
);

When(
	'I go to the {string} rows of the list with the column {string}',
	async ({ page }, which: string, column: string) => {
		await listOf(page, column).pager.getByRole('button', { name: which }).click();
	}
);

When(
	'I set {string} to {string} in the form {string} and submit it',
	async ({ page }, label: string, value: string, name: string) => {
		await hydrated(page);
		const form = page.getByRole('form', { name });
		const control = form.getByLabel(label);
		const field = await control.getAttribute('name');

		if (!field) {
			throw new Error('The filter control has no name.');
		}

		if ((await control.evaluate((element) => element.tagName)) === 'SELECT') {
			await control.selectOption(value);
		} else {
			await control.fill(value);
		}

		await Promise.all([
			page.waitForURL((url) => (url.searchParams.get(field) ?? '') === value),
			form.getByRole('button', { name: /Filter|Search/ }).click()
		]);
	}
);

const controls = (page: Page) => page.getByRole('form', { name: 'Control the run' });

const runIdOf = (address: string) => /\/sync\/runs\/([^/?#]+)/.exec(address)?.[1] ?? '';

When('I open the first run of the list', async ({ page, world }) => {
	await listOf(page, 'Started by').rows.first().getByRole('link').click();
	await page.waitForURL((url) => runIdOf(url.pathname) !== '');
	world.runId = runIdOf(page.url());
});

When('I cancel the run', async ({ page }) => {
	await controls(page).getByRole('button', { name: 'Cancel' }).click();
});

When('I resume the run', async ({ page }) => {
	await controls(page).getByRole('button', { name: 'Resume' }).click();
});

When('I run the run again', async ({ page, world }) => {
	const before = world.runId;

	await controls(page).getByRole('button', { name: 'Run again' }).click();
	await page.waitForURL((url) => runIdOf(url.pathname) !== '' && runIdOf(url.pathname) !== before);
	world.runId = runIdOf(page.url());
});

Then('the run shows the status {string}', async ({ page }, status: string) => {
	await expect(page.locator('p', { hasText: 'Status:' })).toContainText(status, { timeout: 30_000 });
});

When('I post a cancel request for this run directly', async ({ page, world }) => {
	const response = await post(page, `${BASE}/sync/runs/${world.runId}?/cancel`, {
		body: '',
		type: 'application/x-www-form-urlencoded'
	});

	world.lastStatus = response.status;
});

When('I pause the schedule {string}', async ({ page }, name: string) => {
	await page
		.getByRole('form', { name: `Control the schedule ${name}` })
		.getByRole('button', { name: 'Pause' })
		.click();
});

When('I resume the schedule {string}', async ({ page }, name: string) => {
	await page
		.getByRole('form', { name: `Control the schedule ${name}` })
		.getByRole('button', { name: 'Resume' })
		.click();
});

const scheduleRow = (page: Page, name: string) =>
	page.getByRole('row').filter({ has: page.getByRole('form', { name: `Control the schedule ${name}` }) });

When('I change the cron of the schedule {string} to {string}', async ({ page }, name: string, cron: string) => {
	await scheduleRow(page, name).getByRole('button', { name: 'Edit' }).click();

	const dialog = page.getByRole('dialog');

	await dialog.getByLabel('Cron').fill(cron);
	await dialog.getByRole('button', { name: 'Save' }).click();
	await expect(dialog).toBeHidden();
});

Then('the schedule {string} shows the cron {string}', async ({ page }, name: string, cron: string) => {
	await expect(scheduleRow(page, name)).toContainText(cron, { timeout: 30_000 });
});

Then('I do not see the schedule {string}', async ({ page }, name: string) => {
	await expect(page.getByRole('form', { name: `Control the schedule ${name}` })).toHaveCount(0);
});

Then('the schedule {string} shows the status {string}', async ({ page }, name: string, status: string) => {
	await expect(scheduleRow(page, name)).toContainText(status, { timeout: 30_000 });
});

When('I post a pause request for the schedule {string} directly', async ({ page, world }, name: string) => {
	const response = await post(page, `${BASE}/sync?/pause`, {
		body: `name=${name}`,
		type: 'application/x-www-form-urlencoded'
	});

	world.lastStatus = response.status;
});

Then('the header shows {string}', async ({ page }, identity: string) => {
	await expect(page.getByTestId('identity')).toHaveText(identity);
});

Then('I see the {string} table', async ({ page }, heading: string) => {
	await expect(page.getByRole('heading', { name: heading })).toBeVisible();
});

Then('the run waits in the queue, started by {string}', async ({ page }, user: string) => {
	const summary = page.locator('p', { hasText: 'Status:' });

	await expect(summary).toContainText('ENQUEUED');
	await expect(summary).toContainText(`Started by ${user}`);
});

Then('the answer is {int}', ({ world }, status: number) => {
	expect(world.lastStatus).toBe(status);
});

Then('the health check answers without a session', async ({ browser, baseURL }) => {
	const page = await (await browser.newContext({ baseURL })).newPage();
	await page.goto(`${BASE}/healthz`);

	expect(new URL(page.url()).pathname).toBe(`${BASE}/healthz`);
	await expect(page.locator('body')).toHaveText('ok');
});

Then('I see no row of the schema {name}', async ({ page }, schema: string) => {
	const named = page.getByRole('cell', { name: schema, exact: true });

	await expect(listOf(page, 'Encrypted').rows.filter({ has: named })).toHaveCount(0);
});

When('the session cookie is damaged and the identity provider has no session', async ({ context }) => {
	const cookies = await context.cookies();
	await context.clearCookies({ name: /^session\./ });
	await context.clearCookies({
		domain: new URL(process.env.KEYCLOAK_URL ?? '').hostname
	});
	await context.addCookies(
		cookies.filter((cookie) => cookie.name.startsWith('session.')).map((cookie) => ({ ...cookie, value: 'damaged' }))
	);
});

When('I reload the page', async ({ page }) => {
	await page.reload();
	await hydrated(page);
});

Then('I am on the sign-in page', async ({ page }) => {
	await expect(page.locator('#username')).toBeVisible();
});

When('I ask to delete the schema {name}', async ({ page }, schema: string) => {
	await page
		.getByRole('row', { name: new RegExp(schema) })
		.getByRole('button', { name: 'Delete' })
		.click();
});

Then('the confirm button stays disabled until I type {name}', async ({ page }, name: string) => {
	const confirm = page.locator('dialog').getByRole('button', { name: 'Delete' });
	await expect(confirm).toBeDisabled();
	await page.locator('dialog input[name=confirm]').fill('wrong');
	await expect(confirm).toBeDisabled();
	await page.locator('dialog input[name=confirm]').fill(name);
	await expect(confirm).toBeEnabled();
});

When('I add the schema {name}', async ({ page, world }, name: string) => {
	world.schemas.push(name);
	await page
		.getByPlaceholder('short name', { exact: true })
		.first()
		.fill(name.replace(/^default__/, ''));
	await page.locator('form[action="?/createSchema"] select[name=connection]').selectOption('test');
	await page.getByRole('button', { name: 'Add schema' }).click();
	await expect(listOf(page, 'Encrypted').rows.getByRole('cell', { name, exact: true })).toBeVisible();
});

/** The physical name of a schema of a project: the project, two underscores, and the short name. */
const physicalName = (project: string, schema: string) => `${project}__${schema}`;

const projectRows = (page: Page) => page.getByRole('table', { name: 'Projects' }).locator('tbody tr');

When('I add the project {string}', async ({ page, world }, project: string) => {
	const name = project;

	world.projects.push(name);
	await expect(page.locator('form[action="?/createProject"] input[name=name]')).toHaveValue(name);
	await page.getByRole('button', { name: 'Add project' }).click();
	await expect(projectRows(page).getByRole('cell', { name, exact: true })).toBeVisible();
});

When('I add the new project {string}', async ({ page, world }, project: string) => {
	world.projects.push(project);
	await page.locator('form[action="?/createProject"] input[name=name]').fill(project);
	await page.getByRole('button', { name: 'Add project' }).click();
	await expect(projectRows(page).getByRole('cell', { name: project, exact: true })).toBeVisible();
});

Then('the header project is {string}', async ({ page }, project: string) => {
	await expect(page.getByTestId('project')).toContainText(project);
	await expect(page).toHaveURL(new RegExp(`[?&]project=${project}$`));
});

When('I add the schema {name} to the project {string}', async ({ page, world }, schema: string, project: string) => {
	world.schemas.push(physicalName(project, schema));
	await expect(page.locator('form[action="?/createSchema"] input[name=project]')).toHaveValue(project);
	await page.getByPlaceholder('short name', { exact: true }).first().fill(schema);
	await page.locator('form[action="?/createSchema"] select[name=connection]').selectOption('test');
	await page.getByRole('button', { name: 'Add schema' }).click();
});

Then('the schema {name} is listed in the project {string}', async ({ page }, schema: string, project: string) => {
	const named = listOf(page, 'Encrypted').rows.filter({
		has: page.getByRole('cell', { name: physicalName(project, schema), exact: true })
	});

	await expect(named).toHaveCount(1);
	await expect(named.getByRole('cell', { name: project, exact: true })).toBeVisible();
});

When(
	'I delete the schema {name} of the project {string} by typing its name',
	async ({ page }, schema: string, project: string) => {
		const name = physicalName(project, schema);

		await row(page, new RegExp(`^${name} `))
			.getByRole('button', { name: 'Delete' })
			.click();
		await page.locator('dialog[open] input[name=confirm]').fill(name);
		await page.locator('dialog[open]').getByRole('button', { name: 'Delete' }).click();
		await expect(
			listOf(page, 'Encrypted').rows.filter({ has: page.getByRole('cell', { name, exact: true }) })
		).toHaveCount(0);
	}
);

When('I delete the project {string}', async ({ page }, project: string) => {
	const name = project;

	await projectRows(page)
		.filter({ has: page.getByRole('cell', { name, exact: true }) })
		.getByRole('button', { name: 'Delete' })
		.click();
	await page.locator('dialog[open]').getByRole('button', { name: 'Delete' }).click();
});

Then('I see no project {string}', async ({ page }, project: string) => {
	await expect(projectRows(page).getByRole('cell', { name: project, exact: true })).toHaveCount(0);
});

When(
	'I request a grant for the schema {string} and the table {string}',
	async ({ page, world }, schema: string, table: string) => {
		const response = await post(page, `${BASE}/query/grant`, {
			body: JSON.stringify({ schema, tables: [table] }),
			type: 'application/json'
		});
		world.lastStatus = response.status;
		world.grant = response.status === 200 ? v.parse(Grant, JSON.parse(response.text)) : null;
	}
);

Then('the first link of the grant is readable', async ({ world }) => {
	expect(await statusOf(firstLink(world))).toBe(206);
});

Then('the same link with another key answers 403', async ({ world }) => {
	const url = new URL(firstLink(world));
	url.pathname = url.pathname.replace(/\/[^/]+$/, '/other-file.parquet');
	expect(await statusOf(url)).toBe(403);
});

Then('the same link with a changed signature answers 403', async ({ world }) => {
	const url = new URL(firstLink(world));
	url.searchParams.set('X-Amz-Signature', '0'.repeat(64));
	expect(await statusOf(url)).toBe(403);
});

Then('the links are signed with an identity of the schema, not with the shared reader', ({ world }) => {
	const credential = new URL(firstLink(world)).searchParams.get('X-Amz-Credential') ?? '';

	expect(credential).not.toBe('');
	expect(credential).not.toMatch(/^data-proxy-reader\//);
});

const row = (page: Page, name: string | RegExp) => page.getByRole('row', { name });

Then('I see the row of the schema {string}', async ({ page }, schema: string) => {
	const named = page.getByRole('cell', { name: schema, exact: true });

	await expect(listOf(page, 'Encrypted').rows.filter({ has: named }).first()).toBeVisible();
});

Then('I see the message {string}', async ({ page }, message: string) => {
	await expect(page.getByRole('status')).toContainText(message);
});

When('I edit the schema {name} with claim {string}', async ({ page }, schema: string, claim: string) => {
	await row(page, new RegExp(`^${schema} `))
		.getByRole('button', { name: 'Edit' })
		.click();
	await page.locator('dialog[open] input[name=claim]').fill(claim);
	await page.locator('dialog[open]').getByRole('button', { name: 'Save' }).click();
	await expect(row(page, new RegExp(`^${schema} `))).toContainText(claim);
});

When('I add the table {name} to the schema {name}', async ({ page }, table: string, schema: string) => {
	await page.getByPlaceholder('project.dataset.table').fill(table);
	await page.locator('form[action="?/createTable"] select[name=schema]').selectOption(schema);
	await page.getByRole('button', { name: 'Add table' }).click();
	await expect(listOf(page, 'Strategy').rows.getByRole('cell', { name: table, exact: true })).toBeVisible();
});

When('I edit the table {name} with cache TTL {string}', async ({ page }, table: string, ttl: string) => {
	await row(page, new RegExp(`^${table.replaceAll('.', '\\.')} `))
		.getByRole('button', { name: 'Edit' })
		.click();
	await page.locator('dialog[open] input[name=cache_ttl]').fill(ttl);
	await saved(page, () => page.locator('dialog[open]').getByRole('button', { name: 'Save' }).click());
});

Then('the table {name} shows cache TTL {string}', async ({ page }, table: string, ttl: string) => {
	await expect(
		row(page, new RegExp(`^${table.replaceAll('.', '\\.')} `)).getByRole('cell', { name: ttl, exact: true })
	).toBeVisible();
});

/** The card of one table in the list of row rules. */
const rulesOf = (page: Page, table: string) =>
	page.locator('li', { has: page.getByRole('heading', { name: table, exact: true }) });

/** Open the editor of the row rules of one table. */
async function openRules(page: Page, table: string) {
	await rulesOf(page, table).getByRole('button', { name: 'Edit' }).click();
	await expect(page.locator('dialog[open]')).toBeVisible();
}

/** Save the editor, and wait for the toast. */
async function saveRules(page: Page) {
	await saved(page, () => page.locator('dialog[open]').getByRole('button', { name: 'Save' }).click());
}

When(
	'I add a row rule for the table {name} on column {string} with attribute {string}',
	async ({ page }, table: string, column: string, unit: string) => {
		await openRules(page, table);
		await page.locator('dialog[open]').getByRole('button', { name: 'Add a condition', exact: true }).click();
		await page.locator('dialog[open] [data-list=any] input[name=column]').last().fill(column);
		await page.locator('dialog[open] [data-list=any] input[name=attribute]').last().fill(unit);
		await saveRules(page);
	}
);

When('I change the attribute of the rule on {name} to {string}', async ({ page }, table: string, unit: string) => {
	await openRules(page, table);
	await page.locator('dialog[open] [data-list=any] input[name=attribute]').first().fill(unit);
	await saveRules(page);
});

Then('I see a row rule on {name} with attribute {string}', async ({ page }, table: string, unit: string) => {
	await expect(rulesOf(page, table)).toContainText(`matches one of their ${unit} values`);
});

When('I delete the row rule of {name}', async ({ page }, table: string) => {
	await openRules(page, table);
	await page
		.locator('dialog[open]')
		.getByRole('button', { name: /^Delete the condition/ })
		.first()
		.click();
	await saveRules(page);
});

Then('I see no row rule on {name}', async ({ page }, table: string) => {
	await expect(rulesOf(page, table)).toContainText('No rule');
});

/** Fill the focused condition: the field that has the focus is the column, and Tab moves to the attribute. */
async function typeCondition(page: Page, column: string, unit: string) {
	await page.keyboard.type(column);
	await page.keyboard.press('Tab');
	await page.keyboard.type(unit);
}

When(
	'I build the row rules of {name} with the keyboard: region_id of region and unit_id of unit, or area of area',
	async ({ page }, table: string) => {
		await openRules(page, table);
		const dialog = page.locator('dialog[open]');

		await dialog.getByRole('button', { name: 'Add a condition', exact: true }).focus();
		await page.keyboard.press('Enter');
		await expect(dialog.locator('[data-list=any] input[name=column]').last()).toBeFocused();
		await typeCondition(page, 'region_id', 'region');

		await dialog.getByRole('button', { name: 'Must also match something new' }).focus();
		await page.keyboard.press('Enter');
		await expect(dialog.locator('[data-card]').first().locator('input[name=column]').nth(1)).toBeFocused();
		await typeCondition(page, 'unit_id', 'unit');

		await dialog.getByRole('button', { name: 'Add a condition', exact: true }).first().focus();
		await page.keyboard.press('Enter');
		await expect(dialog.locator('[data-list=any] input[name=column]').last()).toBeFocused();
		await typeCondition(page, 'area', 'area');
	}
);

When('I explain the subject {string} in the editor', async ({ page }, subject: string) => {
	const panel = page.locator('dialog[open]').getByTestId('rule-explain');

	await panel.getByText('Explain for a subject').click();
	await panel.locator('input[name=explain_subject]').fill(subject);
	await panel.getByRole('button', { name: 'Explain' }).click();
});

Then('the explanation says {string}', async ({ page }, text: string) => {
	await expect(page.getByTestId('rule-explain-rows')).toHaveText(text);
});

Then('the explanation lists {string}', async ({ page }, text: string) => {
	await expect(page.locator('dialog[open]').getByTestId('rule-explain')).toContainText(text);
});

Then('the editor says {string}', async ({ page }, text: string) => {
	await expect(page.getByTestId('rule-sentence')).toHaveText(text);
});

When('I delete the first condition in the editor', async ({ page }) => {
	await page
		.locator('dialog[open]')
		.getByRole('button', { name: /^Delete the condition/ })
		.first()
		.click();
});

/** The Config page polls while a schema is new, because the test stack runs no sync to create it. Wait for one poll. */
When('the page refreshes its data while the editor is open', async ({ page }) => {
	await page.waitForResponse((response) => response.url().includes('__data.json'), { timeout: 15_000 });
});

When('I save the row rules', async ({ page }) => {
	await saveRules(page);
});

When('I open the row rules of {name}', async ({ page }, table: string) => {
	await openRules(page, table);
});

Then(
	'I see {string} with the columns {string} and {string}',
	async ({ page }, heading: string, first: string, second: string) => {
		const card = page.locator('dialog[open] [data-card]').first();

		await expect(card.getByText(heading)).toBeVisible();
		await expect(card.locator('input[name=column]').nth(0)).toHaveValue(first);
		await expect(card.locator('input[name=column]').nth(1)).toHaveValue(second);
	}
);

When('I close the editor', async ({ page }) => {
	await page.locator('dialog[open]').getByRole('button', { name: 'Cancel' }).click();
});

When('I delete the table {name}', async ({ page }, table: string) => {
	await row(page, new RegExp(`^${table.replaceAll('.', '\\.')} `))
		.getByRole('button', { name: 'Delete' })
		.click();
	await page.locator('dialog[open]').getByRole('button', { name: 'Delete' }).click();
});

Then('I see no table {name}', async ({ page }, table: string) => {
	await expect(listOf(page, 'Strategy').rows.getByRole('cell', { name: table, exact: true })).toHaveCount(0);
});

When('I delete the schema {name} by typing its name', async ({ page }, schema: string) => {
	await row(page, new RegExp(`^${schema} `))
		.getByRole('button', { name: 'Delete' })
		.click();
	await page.locator('dialog[open] input[name=confirm]').fill(schema);
	await page.locator('dialog[open]').getByRole('button', { name: 'Delete' }).click();
});

When('I export the configuration', async ({ page, world }) => {
	const download = page.waitForEvent('download');
	await page.getByRole('link', { name: 'Export' }).click();
	const file = await download;
	expect(file.suggestedFilename()).toBe('data-proxy-config.json');
	world.exported = await file.path();
});

Then('the exported file lists the schema {string}', async ({ world }, schema: string) => {
	const Document = v.object({
		projects: v.record(
			v.string(),
			v.object({ schemas: v.record(v.string(), v.looseObject({ connection: v.string() })) })
		)
	});
	const text = await readFile(world.exported, 'utf8');
	const document = v.parse(Document, JSON.parse(text));

	expect(text).toContain(`"${schema}"`);
	for (const project of Object.values(document.projects)) {
		for (const entry of Object.values(project.schemas)) {
			expect(entry.connection).toBe('test');
			expect(entry).not.toHaveProperty('source');
			expect(entry).not.toHaveProperty('settings');
		}
	}
});

When('I preview the import of the exported file', async ({ page, world }) => {
	await page.locator('input[type=file]').setInputFiles(world.exported);
	await expect(page.getByRole('region', { name: 'Import preview' })).toBeVisible();
});

When('I apply the previewed import', async ({ page }) => {
	await page.getByRole('button', { name: 'Apply import' }).click();
});

When('I set the cache TTL of every table in the exported file to {int}', async ({ world }, ttl: number) => {
	const Tables = v.array(v.looseObject({ name: v.string() }));
	const Document = v.looseObject({
		projects: v.record(
			v.string(),
			v.looseObject({ schemas: v.record(v.string(), v.looseObject({ connection: v.string(), tables: Tables })) })
		)
	});
	const document = v.parse(Document, JSON.parse(await readFile(world.exported, 'utf8')));
	const changed = {
		...document,
		projects: Object.fromEntries(
			Object.entries(document.projects).map(([project, body]) => [
				project,
				{
					...body,
					schemas: Object.fromEntries(
						Object.entries(body.schemas).map(([name, schema]) => [
							name,
							{ ...schema, tables: schema.tables.map((table) => ({ ...table, cache_ttl: ttl })) }
						])
					)
				}
			])
		)
	};
	const file = join(tmpdir(), `changed-${randomUUID()}.json`);

	await writeFile(file, JSON.stringify(changed));
	world.exported = file;
});

Then('the preview says {string}', async ({ page }, text: string) => {
	await expect(page.getByTestId('preview-summary')).toContainText(text);
});

Then('the preview lists an {string}', async ({ page }, action: string) => {
	await expect(
		page.getByRole('region', { name: 'Import preview' }).locator('tbody tr').filter({ hasText: action }).first()
	).toBeVisible();
});

Then('no table shows the cache TTL {string}', async ({ page }, ttl: string) => {
	await expect(listOf(page, 'Strategy').rows.getByRole('cell', { name: ttl, exact: true })).toHaveCount(0);
});

Then(
	'the history lists {string} of {string} {name} by {string}',
	async ({ page }, action: string, object: string, key: string, user: string) => {
		const row = page
			.getByRole('row')
			.filter({ hasText: user })
			.filter({ hasText: action })
			.filter({ hasText: object })
			.filter({ hasText: key });

		await expect(row.first()).toBeVisible();
	}
);

Then('the history lists no row of the schema {string}', async ({ page }, schema: string) => {
	await expect(listOf(page, 'Action').rows.first()).toBeVisible();
	await expect(
		page.getByRole('row').filter({ has: page.getByRole('cell', { name: schema, exact: true }) })
	).toHaveCount(0);
});

When('I add the policy {string} for {string} {string}', async ({ page }, subject: string, unit: string, id: string) => {
	const form = page.locator('form[action^="?/add"]');
	await form.locator('input[name=subject]').fill(subject);
	await form.locator('input[name=attribute]').fill(unit);
	await form.locator('[name=value]').fill(id);
	await saved(page, () => form.getByRole('button', { name: 'Add' }).click());
});

When(
	'I add the policy {string} for {string} with the values {string}',
	async ({ page }, subject: string, unit: string, ids: string) => {
		const form = page.locator('form[action^="?/add"]');
		await form.locator('input[name=subject]').fill(subject);
		await form.locator('input[name=attribute]').fill(unit);
		await form.locator('[name=value]').fill(ids);
		await form.getByRole('button', { name: 'Add' }).click();
	}
);

Then('the toast says {string}', async ({ page }, message: string) => {
	await expect(page.getByRole('status')).toContainText(message);
});

Then('the form says {string}', async ({ page }, message: string) => {
	await expect(page.getByRole('alert').filter({ hasText: message })).toBeVisible();
});

Then('I see {int} policy rows for {string}', async ({ page }, count: number, subject: string) => {
	await expect(policy(page, subject)).toHaveCount(count);
});

const policy = (page: Page, subject: string) =>
	listOf(page, 'Value').rows.filter({ has: page.getByRole('cell', { name: subject, exact: true }) });

Then('I see the policy {string} with value {string}', async ({ page }, subject: string, id: string) => {
	await expect(policy(page, subject).getByRole('cell', { name: id, exact: true })).toBeVisible();
});

When('I change the value of the policy {string} to {string}', async ({ page }, subject: string, id: string) => {
	await policy(page, subject).getByRole('button', { name: 'Edit' }).click();
	await page.locator('dialog[open] input[name=value]').fill(id);
	await saved(page, () => page.locator('dialog[open]').getByRole('button', { name: 'Save' }).click());
});

When('I start to remove the policy {string}', async ({ page }, subject: string) => {
	await policy(page, subject).getByRole('button', { name: 'Delete' }).click();
});

When('I cancel the dialog', async ({ page }) => {
	await page.locator('dialog[open]').getByRole('button', { name: 'Cancel' }).click();
	await expect(page.locator('dialog[open]')).toHaveCount(0);
});

Then('I see the policy {string}', async ({ page }, subject: string) => {
	await expect(policy(page, subject)).toHaveCount(1);
});

When('I remove the policy {string}', async ({ page }, subject: string) => {
	await policy(page, subject).first().getByRole('button', { name: 'Delete' }).click();
	await saved(page, () => page.locator('dialog[open]').getByRole('button', { name: 'Delete' }).click());
});

Then('I see no policy {string}', async ({ page }, subject: string) => {
	await expect(policy(page, subject)).toHaveCount(0);
});

Then('the access log lists {string} with the action {string}', async ({ page }, subject: string, action: string) => {
	await expect(row(page, new RegExp(`${action} ${subject}`)).first()).toBeVisible();
});

When('I confirm the deletion', async ({ page }) => {
	await page.locator('dialog[open]').getByRole('button', { name: 'Delete' }).click();
});

When(
	'I add the interval policy {string} from {string} to {string} with bounds {string}',
	async ({ page }, subject: string, lower: string, upper: string, bounds: string) => {
		const form = page.locator('form[action^="?/add"]');
		await form.getByLabel('Subject', { exact: true }).fill(subject);
		await form.getByLabel('Attribute', { exact: true }).fill('account');
		await form.getByRole('combobox', { name: 'Grant', exact: true }).selectOption('interval');
		await form.getByLabel('Lower bound', { exact: true }).fill(lower);
		await form.getByLabel('Upper bound', { exact: true }).fill(upper);
		await form.getByRole('combobox', { name: 'Bounds', exact: true }).selectOption(bounds);
		await saved(page, () => form.getByRole('button', { name: 'Add', exact: true }).click());
	}
);

Then('the policy {string} shows interval {string}', async ({ page }, subject: string, range: string) => {
	await expect(policy(page, subject).getByRole('cell', { name: range, exact: true })).toBeVisible();
});

When(
	'I change the upper bound of the policy {string} to {string}',
	async ({ page }, subject: string, upper: string) => {
		await policy(page, subject).getByRole('button', { name: 'Edit' }).click();
		await page.getByRole('dialog').getByLabel('Upper bound', { exact: true }).fill(upper);
		await saved(page, () => page.getByRole('dialog').getByRole('button', { name: 'Save', exact: true }).click());
	}
);
