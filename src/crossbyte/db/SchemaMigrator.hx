package crossbyte.db;

import crossbyte.errors.ArgumentError;
import crossbyte.errors.SQLError;
import crossbyte.utils.Logger;

/**
 * A row of the bookkeeping table: what was applied, and the fingerprint it had
 * at the time.
 */
typedef AppliedMigration = {
	var version:Int;
	var name:String;
	var checksum:Null<String>;
}

/**
 * The driver-specific seams `SchemaMigrator` needs.
 *
 * Callbacks rather than an interface, for the same reason `ConnectionPool` and
 * `AsyncDatabase.transaction` take them: the drivers in this package share no
 * base type, and requiring one would exclude every driver written outside it.
 */
typedef SchemaMigratorOptions<T> = {
	/**
	 * Runs one statement that returns no rows.
	 */
	var execute:T->String->Void;

	/**
	 * Reads every row of the bookkeeping table. Order does not matter.
	 */
	var readApplied:T->Array<AppliedMigration>;

	/**
	 * Records one migration as applied. Written by the caller rather than
	 * generated here so that the values go through the driver's own parameter
	 * binding; building this INSERT from strings would put a migration name
	 * into SQL text.
	 */
	var recordApplied:T->AppliedMigration->Void;

	/**
	 * Creates the bookkeeping table if it is absent. Defaults to executing
	 * `SchemaMigrator.defaultTableSql(tableName)`, which is accepted by SQLite,
	 * PostgreSQL and MySQL.
	 */
	@:optional var ensureTable:T->Void;

	/**
	 * Bookkeeping table name. Defaults to `schema_migrations`. Must be a plain
	 * identifier, since it is interpolated into the default DDL.
	 */
	@:optional var tableName:String;

	/**
	 * Wraps each migration, so a failure leaves the schema as it was rather
	 * than half-changed. Strongly advised where the engine supports
	 * transactional DDL: SQLite and PostgreSQL do, MySQL does not, and on
	 * MySQL a failed migration has to be repaired by hand whatever is passed
	 * here.
	 *
	 * All three are needed together; supplying some but not all is rejected.
	 */
	@:optional var begin:T->Void;

	@:optional var commit:T->Void;

	@:optional var rollback:T->Void;

	/**
	 * Serialises migrators against each other, held across the whole of
	 * `migrate()` so that two processes cannot both read an empty bookkeeping
	 * table and both apply the same migration. The shape a rolling deploy
	 * produces, where several instances start within a second of each other.
	 *
	 * Advisory locks are engine-specific and there is no portable one, so this
	 * is a seam rather than a default: PostgreSQL has `pg_advisory_lock(key)`
	 * and MySQL `GET_LOCK(name, timeout)`; SQLite has no equivalent and does
	 * not need one, since a single file is not shared between hosts.
	 *
	 * Needed together with `unlock`; supplying one alone is rejected.
	 */
	@:optional var lock:T->Void;

	@:optional var unlock:T->Void;

	/**
	 * Allows a pending migration numbered below one already applied. Defaults
	 * to `false`, which is what catches the merge that lands version 7 in a
	 * database already holding 8: applying it now produces a schema no other
	 * database will ever have, because the ones that ran 8 first will never go
	 * back for it.
	 */
	@:optional var allowOutOfOrder:Bool;
}

/**
 * What a `migrate()` call did. An object literal with these fields makes
 * one.
 */
@:structInit
final class MigrationReport {
	/**
	 * Versions applied by this call, in the order applied. Empty when the
	 * schema was already current.
	 */
	public final applied:Array<Int>;

	/**
	 * Registered migrations that were already recorded and so were left alone.
	 */
	public final alreadyApplied:Int;
}

/**
 * Applies schema migrations in version order, exactly once each, and records
 * what it did so the next run knows where it left off.
 *
 * Driver-agnostic: it never builds SQL for your data and never parses your
 * statements. It needs three things it cannot do itself (run a statement,
 * read the bookkeeping table, write a row to it), and everything else is ordering,
 * bookkeeping and refusing to do the unsafe thing. For SQLite and PostgreSQL,
 * `sqlite()` and `postgres()` make one with all of that filled in.
 *
 * ```haxe
 * import crossbyte.db.sql.sqlite.SQLiteConnection;
 *
 * // Given connection:SQLiteConnection.
 * var migrator:SchemaMigrator<SQLiteConnection> = SchemaMigrator.sqlite();
 * migrator.addAll([
 * 	Migration.ofSql(1, "create accounts", "CREATE TABLE accounts (id INTEGER PRIMARY KEY)"),
 * 	Migration.ofSql(2, "create devices", "CREATE TABLE devices (id INTEGER PRIMARY KEY)")
 * ]);
 *
 * var report = migrator.migrate(connection);
 * ```
 *
 * Another driver supplies them itself. MySQL, which cannot roll back DDL, is
 * given a lock instead of a transaction:
 *
 * ```haxe
 * import crossbyte.db.SchemaMigrator.AppliedMigration;
 * import crossbyte.db.mysql.MySQLConnection;
 *
 * // Given connection:MySQLConnection, readAppliedRows:MySQLConnection->Array<AppliedMigration>, insertAppliedRow:MySQLConnection->AppliedMigration->Void.
 * var migrator = new SchemaMigrator<MySQLConnection>({
 * 	execute: (c, sql) -> c.request(sql),
 * 	readApplied: readAppliedRows,
 * 	recordApplied: insertAppliedRow,
 * 	lock: c -> c.request("SELECT GET_LOCK('schema_migrations', 60)"),
 * 	unlock: c -> c.request("SELECT RELEASE_LOCK('schema_migrations')")
 * });
 * migrator.migrate(connection);
 * ```
 *
 * Running it twice is a no-op; running it against a database that is ahead of
 * the registered set is also a no-op, since only forward steps exist. There is
 * deliberately no `down`: a rollback that has to be written before the failure
 * it undoes is understood is guesswork, and one that drops a column destroys
 * the data the incident needed.
 *
 * @author Christopher Speciale
 */
class SchemaMigrator<T> {
	/**
	 * Bookkeeping table used when `tableName` is not supplied.
	 */
	public static inline var DEFAULT_TABLE_NAME:String = "schema_migrations";

	/**
	 * The table this migrator records against.
	 */
	public var tableName(default, null):String;

	@:noCompletion private var __options:SchemaMigratorOptions<T>;
	@:noCompletion private var __migrations:Array<Migration<T>> = [];
	@:noCompletion private var __versions:Map<Int, Bool> = new Map();
	@:noCompletion private var __transactional:Bool;
	@:noCompletion private var __locking:Bool;

	public function new(options:SchemaMigratorOptions<T>) {
		if (options == null || options.execute == null || options.readApplied == null || options.recordApplied == null) {
			throw new ArgumentError("SchemaMigrator requires execute, readApplied and recordApplied.");
		}

		var supplied:Int = (options.begin != null ? 1 : 0) + (options.commit != null ? 1 : 0) + (options.rollback != null ? 1 : 0);

		if (supplied != 0 && supplied != 3) {
			// A half-supplied transaction is worse than none: it would open one
			// and then have no way to close or undo it.
			throw new ArgumentError("SchemaMigrator needs begin, commit and rollback together, or none of them.");
		}

		if ((options.lock == null) != (options.unlock == null)) {
			// A lock with no release would be taken once and held for the life
			// of the process, blocking every other instance for good.
			throw new ArgumentError("SchemaMigrator needs lock and unlock together, or neither.");
		}

		__options = options;
		__transactional = supplied == 3;
		__locking = options.lock != null;
		tableName = options.tableName == null ? DEFAULT_TABLE_NAME : options.tableName;

		if (!~/^[A-Za-z_][A-Za-z0-9_]*$/.match(tableName)) {
			// It is interpolated into DDL, and a table name is exactly the kind
			// of value that arrives from configuration.
			throw new ArgumentError('Invalid bookkeeping table name "$tableName": expected a plain identifier.');
		}
	}

	#if !js
	/**
	 * A migrator for SQLite, with every seam filled in: for an
	 * `SQLiteConnection`, or a class of your own that extends it, opened with
	 * `open()` (not `openAsync()`, whose statements run on its worker).
	 *
	 * ```haxe
	 * var connection = new SQLiteConnection();
	 * connection.open(new crossbyte.io.File("data/app.db"));
	 * var migrator:SchemaMigrator<SQLiteConnection> = SchemaMigrator.sqlite();
	 * migrator.addAll([Migration.ofSql(1, "create accounts", "CREATE TABLE accounts (id INTEGER PRIMARY KEY)")]);
	 * migrator.migrate(connection);
	 * ```
	 *
	 * Statements run with `request()`; the bookkeeping table is
	 * `defaultTableSql`'s; a migration is recorded through a statement whose
	 * values are bound, with `applied_at` SQLite's UTC time in ISO-8601
	 * (`strftime('%Y-%m-%dT%H:%M:%fZ', 'now')`). Each migration runs inside
	 * `BEGIN IMMEDIATE`, which takes the write lock as it starts, so a
	 * migration cannot fail with SQLITE_BUSY part way through, and is rolled
	 * back if it fails. There is no lock across the run: a database file is
	 * not shared between hosts, and processes on one host should not migrate
	 * it at the same time. Natively, on the jvm and on PHP, where
	 * `SQLiteConnection` opens a database.
	 *
	 * @param tableName The bookkeeping table; `DEFAULT_TABLE_NAME` unless
	 *        given.
	 * @param allowOutOfOrder As `SchemaMigratorOptions.allowOutOfOrder`.
	 */
	public static function sqlite<C:crossbyte.db.sql.sqlite.SQLiteConnection>(?tableName:String, allowOutOfOrder:Bool = false):SchemaMigrator<C> {
		var table:String = tableName == null ? DEFAULT_TABLE_NAME : tableName;
		return new SchemaMigrator<C>({
			execute: (c, sql) -> c.request(sql),
			readApplied: c -> __appliedRows(c.request('SELECT version, name, checksum FROM $table')),
			recordApplied: (c, row) -> {
				var statement = new crossbyte.db.sql.sqlite.SQLiteStatement();
				statement.sqlConnection = c;
				statement.text = 'INSERT INTO $table (version, name, checksum, applied_at) VALUES (:version, :name, :checksum, strftime(\'%Y-%m-%dT%H:%M:%fZ\', \'now\'))';
				statement.parameters["version"] = row.version;
				statement.parameters["name"] = row.name;
				statement.parameters["checksum"] = row.checksum;
				statement.execute();
			},
			begin: c -> c.begin("IMMEDIATE"),
			commit: c -> c.commit(),
			rollback: c -> c.rollback(),
			tableName: table,
			allowOutOfOrder: allowOutOfOrder
		});
	}
	#end

	#if !(js && !nodejs)
	/**
	 * A migrator for PostgreSQL, with every seam filled in: for a
	 * `PostgresConnection`, or a class of your own that extends it.
	 *
	 * ```haxe
	 * // Given connection:crossbyte.db.postgres.PostgresConnection.
	 * var migrator:SchemaMigrator<crossbyte.db.postgres.PostgresConnection> = SchemaMigrator.postgres();
	 * migrator.add(Migration.ofSql(1, "create accounts", "CREATE TABLE accounts (id BIGSERIAL PRIMARY KEY)"));
	 * migrator.migrate(connection);
	 * ```
	 *
	 * Statements run with `request()`; the bookkeeping table is
	 * `defaultTableSql`'s; a migration is recorded with its values bound
	 * natively (`requestParams`) and escaped by the driver on PHP, with
	 * `applied_at` the server's UTC time in ISO-8601. Each migration runs in
	 * a transaction, which PostgreSQL extends to DDL, and is rolled back if it
	 * fails.
	 *
	 * The whole run holds a session advisory lock (`pg_advisory_lock`), so
	 * instances of a service starting together migrate one at a time and the
	 * others then find nothing to do. Its key is fixed by the table name, so
	 * migrators of different tables do not wait for each other. A session lock
	 * needs the same server session from the lock to the unlock: through a
	 * pooler in transaction mode (PgBouncer's `pool_mode = transaction`),
	 * connect to the server directly to migrate. Natively and on PHP, where
	 * `PostgresConnection` has a driver.
	 *
	 * @param tableName The bookkeeping table; `DEFAULT_TABLE_NAME` unless
	 *        given.
	 * @param allowOutOfOrder As `SchemaMigratorOptions.allowOutOfOrder`.
	 */
	public static function postgres<C:crossbyte.db.postgres.PostgresConnection>(?tableName:String, allowOutOfOrder:Bool = false):SchemaMigrator<C> {
		var table:String = tableName == null ? DEFAULT_TABLE_NAME : tableName;
		var key:String = Std.string(lockKey(table));
		var now:String = "to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.MS\"Z\"')";
		return new SchemaMigrator<C>({
			execute: (c, sql) -> c.request(sql),
			readApplied: c -> __appliedRows(c.request('SELECT version, name, checksum FROM $table')),
			recordApplied: (c, row) -> {
				#if cpp
				c.requestParams('INSERT INTO $table (version, name, checksum, applied_at) VALUES ($$1, $$2, $$3, $now)',
					[Text(Std.string(row.version)), Text(row.name), row.checksum == null ? Null : Text(row.checksum)]);
				#else
				c.request('INSERT INTO $table (version, name, checksum, applied_at) VALUES (${row.version}, ${c.quote(row.name)}, '
					+ (row.checksum == null ? "NULL" : c.quote(row.checksum)) + ', $now)');
				#end
			},
			begin: c -> c.begin(),
			commit: c -> c.commit(),
			rollback: c -> c.rollback(),
			lock: c -> c.request('SELECT pg_advisory_lock($key)'),
			unlock: c -> c.request('SELECT pg_advisory_unlock($key)'),
			tableName: table,
			allowOutOfOrder: allowOutOfOrder
		});
	}
	#end

	/**
	 * The advisory lock key `postgres()` holds while it migrates against
	 * `tableName`: a 32-bit FNV-1a hash of `crossbyte.SchemaMigrator.` and the
	 * name, the same on every target, so a tool of your own can take the same
	 * lock.
	 */
	public static function lockKey(tableName:String):Int {
		var text:String = "crossbyte.SchemaMigrator." + tableName;
		var bytes:haxe.io.Bytes = haxe.io.Bytes.ofString(text);
		// Int32, which wraps at 32 bits where an Int does not: a double's 53
		// bits on JavaScript, PHP's 64.
		var hash:haxe.Int32 = 0x811C9DC5;
		for (i in 0...bytes.length) {
			hash = hash ^ bytes.get(i);
			hash = hash * 0x01000193;
		}
		return hash;
	}

	// The bookkeeping table's rows as a driver gives them: numbers or text.
	@:noCompletion private static function __appliedRows(rows:Iterator<Dynamic>):Array<AppliedMigration> {
		var out:Array<AppliedMigration> = [];
		for (row in rows) {
			var version:Dynamic = Reflect.field(row, "version");
			var checksum:Dynamic = Reflect.field(row, "checksum");
			out.push({
				version: Std.isOfType(version, Int) ? (version : Int) : Std.parseInt(Std.string(version)),
				name: Std.string(Reflect.field(row, "name")),
				checksum: checksum == null ? null : Std.string(checksum)
			});
		}
		return out;
	}

	/**
	 * The default bookkeeping table, accepted by SQLite, PostgreSQL and MySQL.
	 * `applied_at` is nullable so that a `recordApplied` which does not set it
	 * still works.
	 */
	public static function defaultTableSql(tableName:String):String {
		return 'CREATE TABLE IF NOT EXISTS $tableName ('
			+ 'version INTEGER NOT NULL PRIMARY KEY, '
			+ 'name TEXT NOT NULL, '
			+ 'checksum TEXT, '
			+ 'applied_at TEXT)';
	}

	/**
	 * Registers a migration. Order of registration does not matter; version
	 * order does. Returns `this` so calls chain.
	 */
	public function add(migration:Migration<T>):SchemaMigrator<T> {
		if (migration == null) {
			throw new ArgumentError("SchemaMigrator.add requires a migration.");
		}

		if (__versions.exists(migration.version)) {
			// Two migrations sharing a version means one of them would never
			// run, and which one would depend on registration order.
			throw new ArgumentError('Duplicate migration version ${migration.version}.');
		}

		__versions.set(migration.version, true);
		__migrations.push(migration);
		// Compared, not subtracted. Two versions stamped with a date, as
		// 2026093001 is, differ by more than neko's 31-bit Int holds, and
		// neko's native sort takes any answer that large for "less", so a
		// subtraction would run a date-stamped history in whatever order the
		// sort ended with. It also wraps where versions of opposite sign meet.
		__migrations.sort((a, b) -> a.version < b.version ? -1 : (a.version > b.version ? 1 : 0));
		return this;
	}

	/**
	 * Registers several migrations. Returns `this` so calls chain.
	 */
	public function addAll(migrations:Array<Migration<T>>):SchemaMigrator<T> {
		if (migrations == null) {
			throw new ArgumentError("SchemaMigrator.addAll requires an array.");
		}

		for (migration in migrations) {
			add(migration);
		}

		return this;
	}

	/**
	 * Every registered migration, in version order.
	 */
	public function migrations():Array<Migration<T>> {
		return __migrations.copy();
	}

	/**
	 * Migrations not yet recorded against this connection, in version order.
	 * Creates the bookkeeping table if absent, and validates checksums, so a
	 * drifted migration is reported here as well as by `migrate()`.
	 */
	public function pending(connection:T):Array<Migration<T>> {
		__ensureTable(connection);
		return __pendingFrom(__readApplied(connection));
	}

	/**
	 * Applies every pending migration in version order, each one recorded
	 * before the next begins.
	 *
	 * Throws without applying anything when a registered migration's checksum
	 * disagrees with what was recorded, or when a pending migration is numbered
	 * below one already applied and `allowOutOfOrder` is not set. A migration
	 * that throws is rolled back where a transaction was supplied, is not
	 * recorded, and stops the run: later migrations are not attempted, because
	 * they were written against a schema that now does not exist.
	 */
	public function migrate(connection:T):MigrationReport {
		if (!__locking) {
			return __migrateNow(connection);
		}

		__options.lock(connection);

		var report:MigrationReport = null;
		var failure:Dynamic = null;

		try {
			report = __migrateNow(connection);
		} catch (e:Dynamic) {
			failure = e;
		}

		// Released once, whichever way the run went. A lock left held by a
		// failed migration would stop every other instance from ever
		// migrating, turning one bad deploy into a fleet that cannot start.
		//
		// The release sits outside the try, so a failure to release is not
		// caught by the handler that exists to release, unlocking a second
		// time and turning a run that applied and recorded everything into
		// a thrown error. An instance refusing to start after successfully
		// migrating is a worse outcome than the stuck lock, so the outcome
		// of the run is reported as it happened and the stuck lock is
		// logged instead.
		try {
			__options.unlock(connection);
		} catch (unlockError:Dynamic) {
			Logger.error("SchemaMigrator could not release its migration lock; another instance may block until it is cleared: " + Std.string(unlockError));
		}

		if (failure != null) {
			#if cpp
			cpp.Lib.rethrow(failure);
			#else
			throw failure;
			#end
		}

		return report;
	}

	@:noCompletion private function __migrateNow(connection:T):MigrationReport {
		__ensureTable(connection);

		var applied:Map<Int, AppliedMigration> = __readApplied(connection);
		var pending:Array<Migration<T>> = __pendingFrom(applied);
		var report:MigrationReport = {
			applied: [],
			alreadyApplied: __migrations.length - pending.length
		};

		for (migration in pending) {
			__applyOne(connection, migration);
			report.applied.push(migration.version);
		}

		return report;
	}

	@:noCompletion private function __applyOne(connection:T, migration:Migration<T>):Void {
		if (__transactional) {
			__options.begin(connection);
		}

		try {
			migration.apply(connection, __options.execute);
			__options.recordApplied(connection, {
				version: migration.version,
				name: migration.name,
				checksum: migration.checksum
			});

			// Inside the try, because a commit fails too (a disk that filled,
			// a serialisation conflict, a connection lost between the last
			// statement and this one). Outside it, that one path would open a
			// transaction and neither close nor undo it, and hand the connection
			// back to its caller, and through a pool to the next borrower,
			// still inside it.
			if (__transactional) {
				__options.commit(connection);
			}
		} catch (e:Dynamic) {
			if (__transactional) {
				// Swallowed deliberately: the original failure is what the
				// caller needs, and a rollback that also fails would otherwise
				// replace it with a less useful one.
				//
				// Rolling back after a failed commit is correct on both shapes
				// of engine: where the transaction is already aborted it is a
				// no-op, and where the commit left it open it is the thing that
				// closes it.
				try {
					__options.rollback(connection);
				} catch (_:Dynamic) {}
			}

			throw new SQLError("migrate", Std.string(e), 'Migration ${migration.version} ("${migration.name}") failed: ${Std.string(e)}');
		}
	}

	@:noCompletion private function __ensureTable(connection:T):Void {
		if (__options.ensureTable != null) {
			__options.ensureTable(connection);
			return;
		}

		__options.execute(connection, defaultTableSql(tableName));
	}

	@:noCompletion private function __readApplied(connection:T):Map<Int, AppliedMigration> {
		var rows:Array<AppliedMigration> = __options.readApplied(connection);
		var applied:Map<Int, AppliedMigration> = new Map();

		if (rows == null) {
			return applied;
		}

		for (row in rows) {
			if (row != null) {
				applied.set(row.version, row);
			}
		}

		return applied;
	}

	@:noCompletion private function __pendingFrom(applied:Map<Int, AppliedMigration>):Array<Migration<T>> {
		var highestApplied:Int = 0;

		for (version in applied.keys()) {
			if (version > highestApplied) {
				highestApplied = version;
			}
		}

		var pending:Array<Migration<T>> = [];

		for (migration in __migrations) {
			var record:AppliedMigration = applied.get(migration.version);

			if (record == null) {
				pending.push(migration);
				continue;
			}

			// Both sides have to have a fingerprint for the comparison to mean
			// anything; a function-bodied migration without one is exempt.
			if (migration.checksum != null && record.checksum != null && migration.checksum != record.checksum) {
				throw new SQLError("migrate", 'recorded=${record.checksum} current=${migration.checksum}',
					'Migration ${migration.version} ("${migration.name}") has changed since it was applied. '
					+ 'Editing an applied migration does not re-run it, so this database and any that ran the original are now different. '
					+ 'Add a new migration instead.');
			}
		}

		if (!__allowOutOfOrder()) {
			for (migration in pending) {
				if (migration.version < highestApplied) {
					throw new SQLError("migrate", 'version=${migration.version} highestApplied=$highestApplied',
						'Migration ${migration.version} ("${migration.name}") is numbered below the applied version $highestApplied. '
						+ 'Applying it now produces a schema no database that migrated in order will ever have. '
						+ 'Renumber it above $highestApplied, or set allowOutOfOrder.');
				}
			}
		}

		return pending;
	}

	@:noCompletion private inline function __allowOutOfOrder():Bool {
		return __options.allowOutOfOrder == true;
	}
}
