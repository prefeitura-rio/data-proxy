-- Disposable JWTs use PostgreSQL's bundled cryptography extension.
CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE FUNCTION pg_temp.fixture_b64(value bytea) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT rtrim(translate(encode(value,'base64'),E'+/\n','-_'),'=')
$$;
CREATE FUNCTION pg_temp.fixture_token(subject text, role text, extra jsonb DEFAULT '{}') RETURNS text LANGUAGE sql AS $$
  WITH payload AS (
    SELECT pg_temp.fixture_b64(convert_to('{"alg":"HS256","typ":"JWT"}','UTF8')) || '.' ||
      pg_temp.fixture_b64(convert_to((jsonb_strip_nulls(jsonb_build_object(
        'role',role,'sub',subject,'project','default','schemas',jsonb_build_array('plugin'),'aud','plugin-tests'
      )) || extra)::text,'UTF8')) AS value
  )
  SELECT value || '.' || pg_temp.fixture_b64(public.hmac(convert_to(value,'UTF8'),
    convert_to('plugin-http-test-secret-32-bytes!!','UTF8'),'sha256')) FROM payload
$$;
SELECT jsonb_build_object(
  'all',pg_temp.fixture_token('all',:'http_role'),
  'authenticated',pg_temp.fixture_token('all','http_authenticated'),
  'restricted',pg_temp.fixture_token('restricted',:'http_role'),
  'denied',pg_temp.fixture_token('denied',:'http_role'),
  'expired',pg_temp.fixture_token('all',:'http_role','{"exp":0}'),
  'wrong_audience',pg_temp.fixture_token('all',:'http_role','{"aud":"wrong"}'),
  'no_role',pg_temp.fixture_token('all',NULL)
);
