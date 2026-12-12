-- Spike for refactor.txt section 16, item (a): SetUserIdAndSecContext around SPI and pg_duckdb.
-- Not part of any suite. Run it by hand against a disposable server.
--
-- Setup (a scratch container of the test image, so the shared server does not restart):
--   podman run -d --name spike-pg --user root -e POSTGRES_PASSWORD=test -e POSTGRES_USER=test -e POSTGRES_DB=spike \
--     -p 127.0.0.1:15999:15999 <test image> postgres -p 15999 -c shared_preload_libraries=pg_duckdb \
--     -c duckdb.postgres_role=spike_owner -c duckdb.unsafe_allow_execution_inside_functions=on \
--     -c duckdb.extension_directory=/usr/local/lib/pg_duckdb/extensions
--   gcc -shared -fPIC -I"$(pg_config --includedir-server)" -o spike_owner.so owner_switch.c
--   gcc -shared -fPIC -DSPIKE_NO_RESTORE ... -o spike_owner_nr.so owner_switch.c   (the variant without the catch restore)
--   podman cp both .so files to /usr/lib/postgresql/18/lib/ in the container.
--
-- The caller role has no right on public.priv and none on DuckDB. The owner has both.

create extension pg_duckdb;
create function spike_as_owner(oid, text) returns text as '/usr/lib/postgresql/18/lib/spike_owner.so' language c;
create function spike_who() returns text as '/usr/lib/postgresql/18/lib/spike_owner.so' language c;
create function spike_as_owner_nr(oid, text) returns text as '/usr/lib/postgresql/18/lib/spike_owner_nr.so', 'spike_as_owner' language c;
create role spike_caller login;
create table priv(v int); insert into priv values (42);
revoke all on priv from public; grant select on priv to spike_owner;
grant execute on function spike_as_owner(oid,text), spike_who(), spike_as_owner_nr(oid,text) to spike_caller;
grant usage on schema duckdb to spike_owner;

set role spike_caller;
select count(*) from priv;                                                              -- expect: permission denied
select count(*) from duckdb.query('select 1 as x');                                     -- expect: not granted duckdb.postgres_role
select spike_as_owner('spike_owner'::regrole::oid, 'select v::text from priv');         -- expect: 42
select spike_as_owner('spike_owner'::regrole::oid, $$select count(*)::text from duckdb.query('select 1 as x union all select 2')$$); -- expect: 2
select spike_who();                                                                     -- expect: spike_caller:0
select spike_as_owner('spike_owner'::regrole::oid, 'select 1/0');                       -- expect: division by zero
select spike_who();                                                                     -- expect: spike_caller:0
set statement_timeout = '700ms';
select spike_as_owner('spike_owner'::regrole::oid, $$select count(*)::text from duckdb.query('select count(*) from range(100000000) a, range(1000) b')$$); -- expect: Query cancelled
reset statement_timeout;
select spike_who();                                                                     -- expect: spike_caller:0
select count(*) from priv;                                                              -- expect: permission denied again
