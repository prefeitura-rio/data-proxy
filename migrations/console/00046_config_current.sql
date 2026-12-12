-- +goose Up
-- squawk-ignore-file renaming-object
-- Section 14 of refactor.txt: config.config repeats the name of its schema. Both overloads become config.current,
-- so PostgREST keeps one route with GET (read) and POST (import or preview), now at /rpc/current.
-- The grants stay on each function. The proxy, the sync worker, the chart jobs, the console and the provider follow.

ALTER FUNCTION config.config(jsonb) RENAME TO current;
ALTER FUNCTION config.config(jsonb, boolean) RENAME TO current;

COMMENT ON FUNCTION config.current(jsonb) IS
$$Export the configuration in the reach of the caller
The query document selects the scope. The anonymous proxy role receives a restricted projection.$$;
COMMENT ON FUNCTION config.current(jsonb, boolean) IS
$$Import a configuration document, or preview the import
A preview leaves no persistent change.$$;

-- +goose Down
ALTER FUNCTION config.current(jsonb, boolean) RENAME TO config;
ALTER FUNCTION config.current(jsonb) RENAME TO config;

COMMENT ON FUNCTION config.config(jsonb) IS
$$Export the configuration in the reach of the caller
The query document selects the scope. The anonymous proxy role receives a restricted projection.$$;
COMMENT ON FUNCTION config.config(jsonb, boolean) IS
$$Import a configuration document, or preview the import
A preview leaves no persistent change.$$;
