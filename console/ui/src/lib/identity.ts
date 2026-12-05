import * as v from 'valibot';

const Claims = v.object({
	preferred_username: v.optional(v.string()),
	sub: v.optional(v.string()),
	role: v.optional(v.string()),
	project: v.pipe(v.string(), v.regex(/^([a-z][a-z0-9]{0,29}|\*)$/)),
	schemas: v.optional(v.array(v.string()), [])
});

type Identity = { name: string; role: string; project: string; schemas: string[] };

/** Read the user name, role and project from the payload of an access token. PostgREST verifies the token; this only labels the page. */
export function decodeIdentity(accessToken: string): Identity | null {
	const payload = accessToken.split('.')[1];
	const claims = v.safeParse(
		v.pipe(
			v.string(),
			v.transform((text) => Buffer.from(text, 'base64url').toString('utf8')),
			v.parseJson(),
			Claims
		),
		payload
	);

	if (!claims.success) {
		return null;
	}

	const name = claims.output.preferred_username ?? claims.output.sub;

	return name === undefined
		? null
		: { name, role: claims.output.role ?? '', project: claims.output.project, schemas: claims.output.schemas };
}
