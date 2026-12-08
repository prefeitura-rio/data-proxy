{# Expire a nonempty bound list of snapshot identifiers through DuckLake. #}
-- noqa: disable=PRS
-- SQLFluff cannot parse a bound argument in this DuckLake CALL.
CALL ducklake_expire_snapshots('dl', versions => ?);
