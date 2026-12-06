// Bundle the page script and the worker script with their packages: DuckDB-WASM imports apache-arrow by its bare name.
import { createRequire } from 'node:module';
import { ConsoleLogger, LogLevel, NODE_RUNTIME, createDuckDB } from '@duckdb/duckdb-wasm/blocking';
import { build } from 'rolldown';

const [outdir] = process.argv.slice(2);

if (outdir === undefined) {
	throw new Error('Usage: node bundle.ts <output folder>');
}

await build({ input: 'src/helper.ts', output: { dir: outdir, format: 'esm' }, platform: 'browser' });
await build({ input: 'src/bridge.ts', output: { dir: outdir, format: 'iife' }, platform: 'browser' });

const require = createRequire(import.meta.url);
const database = await createDuckDB(
	{
		mvp: {
			mainModule: require.resolve('@duckdb/duckdb-wasm/dist/duckdb-mvp.wasm'),
			mainWorker: require.resolve('@duckdb/duckdb-wasm/dist/duckdb-node-mvp.worker.cjs')
		},
		eh: {
			mainModule: require.resolve('@duckdb/duckdb-wasm/dist/duckdb-eh.wasm'),
			mainWorker: require.resolve('@duckdb/duckdb-wasm/dist/duckdb-node-eh.worker.cjs')
		}
	},
	new ConsoleLogger(LogLevel.WARNING),
	NODE_RUNTIME
);

await database.instantiate();
console.log(database.getVersion());
