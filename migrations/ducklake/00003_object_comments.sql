-- +goose Up
-- Describe the signer schema and its table in the catalog database.

COMMENT ON SCHEMA signer IS
$$Storage keys of the schemas
Only the signer login reads and writes this schema.$$;

COMMENT ON TABLE signer.keys IS
$$Sealed storage key of each schema
Holds one row for each schema. The signer login cannot delete a row.$$;

-- +goose Down
COMMENT ON TABLE signer.keys IS NULL;
COMMENT ON SCHEMA signer IS NULL;
