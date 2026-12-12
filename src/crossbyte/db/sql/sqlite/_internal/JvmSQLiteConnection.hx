package crossbyte.db.sql.sqlite._internal;

#if jvm
import crossbyte.db.sql.SQLRow;
import crossbyte.db.sql._internal.ParamBinder;
import haxe.ds.StringMap;
import haxe.io.Bytes;
import sys.db.Connection;
import sys.db.ResultSet;
import sys.thread.Mutex;

/**
	SQLite on the jvm, through JDBC and the sqlite-jdbc driver
	(`org.xerial:sqlite-jdbc`), which carries SQLite itself, built for each
	platform, inside its jar. Only `java.sql` is compiled against, so
	CrossByte builds without the jar; a program that opens a database needs
	it on its class path, as `--java-lib` puts it beside the program's jar
	and names it in the manifest.

	It answers what `NativeSQLiteConnection` answers, as `SQLiteConnection`
	and `SQLiteStatement` ask it: a statement is prepared once and kept by
	its text, its `:name` parameters bound for each run (as JDBC numbers
	them, in the order SQLite gives them indexes), rows read as objects or by
	column (`eachRow`), and a run stopped from another thread
	(`interrupt()`, which is `sqlite3_interrupt`). Its errors read as the
	native connection's do: "Sqlite error : ...", "Database is busy : ..."
	for SQLITE_BUSY and SQLITE_LOCKED, and the native wording for a text
	holding more than one statement or naming a column twice.

	JDBC has no `sqlite3_get_autocommit`, so whether a transaction is open
	is asked of SQLite itself (`autocommit`): a `BEGIN` is refused inside
	one. A cancel() that lands as a statement starts, where SQLite clears an
	interrupt, is caught by sqlite-jdbc's progress handler, as the native
	connection's own catches it; neither is part of `java.sql`, and both
	are reached through `SQLiteProgressHandler` below, an extern of the
	driver's class.
**/
@:noCompletion
@:allow(crossbyte.db.sql.sqlite._internal.JvmSQLiteResultSet)
class JvmSQLiteConnection implements Connection {
	/**
		How many prepared statements the connection keeps, by their text. A
		statement prepared past this takes the place of the oldest kept.
	**/
	public static inline var PREPARED_LIMIT:Int = 64;

	@:noCompletion private static inline var INTERRUPTED:String = "Sqlite error : interrupted";
	@:noCompletion private static var __loaded:Bool = false;

	// The JDBC connection, or null once closed. Guarded by __lock: interrupt()
	// may run on any thread, and must never reach one close() has closed.
	@:noCompletion private var __jdbc:java.sql.Connection;
	@:noCompletion private var __lock:Mutex = new Mutex();
	// For interrupt(): any statement's cancel() interrupts the whole
	// connection (sqlite3_interrupt), and this one is never busy.
	@:noCompletion private var __interrupter:java.sql.Statement;
	// For lastInsertId(), apart from the statements kept by text.
	@:noCompletion private var __plain:java.sql.Statement;
	// The record of runs a cancel() stops: the connection's own on a
	// synchronous connection (each request a run), or the asynchronous
	// connection's, whose worker publishes its runs there.
	@:noCompletion private var __runs:JvmSQLiteRuns;
	@:noCompletion private var __own:Bool;
	// Numbers the runs of a synchronous connection; 0 is none.
	@:noCompletion private var __syncRun:Int = 0;
	@:noCompletion private var __prepared:StringMap<JvmSQLiteStatement> = new StringMap();
	@:noCompletion private var __preparedOrder:Array<String> = [];
	// The result of the last request while it may still have rows to give.
	@:noCompletion private var __live:JvmSQLiteResultSet;

	/**
		Opens `path` (`:memory:` for a database in memory). `runs` is an
		asynchronous connection's record, from `JvmSQLiteRuns`, which its
		worker publishes its runs in; null for a synchronous connection, which
		keeps one of its own.

		@throws String When the driver is not on the class path, or SQLite
		cannot open the file.
	**/
	public static function open(path:String, runs:Null<JvmSQLiteRuns>):JvmSQLiteConnection {
		__loadDriver();
		var jdbc:java.sql.Connection;

		try {
			jdbc = java.sql.DriverManager.getConnection("jdbc:sqlite:" + path);
		} catch (e:java.sql.SQLException) {
			throw __error(e);
		}

		var connection:JvmSQLiteConnection = new JvmSQLiteConnection(jdbc, runs);

		try {
			connection.__interrupter = jdbc.createStatement();
			connection.__plain = jdbc.createStatement();
			// Asked every thousand steps of SQLite's virtual machine whether
			// the run under way is to stop: the interrupt a cancel() makes as
			// a statement starts is cleared by SQLite, and this stops it.
			SQLiteProgressHandler.setHandler(jdbc, 1000, new JvmSQLiteProgress(connection.__runs));
		} catch (e:java.sql.SQLException) {
			try {
				jdbc.close();
			} catch (_:Dynamic) {}

			throw __error(e);
		}

		return connection;
	}

	/** Loads sqlite-jdbc's driver once, or says plainly where it should be. **/
	@:noCompletion private static function __loadDriver():Void {
		if (__loaded) {
			return;
		}

		try {
			java.lang.Class.forName("org.sqlite.JDBC");
		} catch (e:java.lang.ClassNotFoundException) {
			throw "SQLite on the jvm needs the sqlite-jdbc driver (org.xerial:sqlite-jdbc) on the class path: build with "
				+ "--java-lib naming its jar, which puts it beside the program's jar and in its manifest, or run with -cp.";
		}

		__loaded = true;
	}

	@:noCompletion private function new(jdbc:java.sql.Connection, runs:Null<JvmSQLiteRuns>) {
		__jdbc = jdbc;
		__own = runs == null;
		__runs = runs == null ? new JvmSQLiteRuns() : runs;
	}

	/**
		Stops the statement running on this connection at its next step (it
		fails with "interrupted"), from any thread. Does nothing once closed.
		On a synchronous connection it counts itself, and a request asked for
		before it (see `cancels()`) is refused as it starts.
	**/
	public function interrupt():Void {
		__lock.acquire();

		if (__jdbc != null) {
			if (__own) {
				var runs:JvmSQLiteRuns = __runs;
				runs.mutex.acquire();
				runs.cancels++;

				if (runs.current != 0) {
					runs.stopping = runs.current;
				}

				runs.mutex.release();
			}

			__interruptNow();
		}

		__lock.release();
	}

	/** `sqlite3_interrupt`, for whichever statement is running. Under `__lock`. **/
	@:noCompletion private function __interruptNow():Void {
		try {
			__interrupter.cancel();
		} catch (_:Dynamic) {
			// Closed under it: nothing is running.
		}
	}

	/**
		On a synchronous connection, how many `interrupt()`s there have been:
		read as work is asked for, and handed to `requestSince`. 0 on an
		asynchronous connection, whose worker keeps its own count.
	**/
	public function cancels():Int {
		if (!__own) {
			return 0;
		}

		var runs:JvmSQLiteRuns = __runs;
		runs.mutex.acquire();
		var count:Int = runs.cancels;
		runs.mutex.release();
		return count;
	}

	/**
		Reads the rows the result still live has left into its own hands now,
		as the next request would first: so that they are read before whatever
		is about to run, and not as part of it.
	**/
	public function settle():Void {
		var previous:JvmSQLiteResultSet = __live;

		if (previous != null) {
			__live = null;
			previous.__keepRest();
		}
	}

	public function request(s:String):ResultSet {
		return requestSince(s, cancels());
	}

	/**
		`request(s)`, asked for when `cancels()` read `since`: an
		`interrupt()` made since then stops it, before it starts or at its
		next step.
	**/
	public function requestSince(s:String, since:Int):ResultSet {
		return __requestWith(s, null, since);
	}

	/**
		`s` run with `parameters` bound to its `:name`s, prepared once and
		kept. Asked for when `cancels()` read `since`, and stopped by an
		`interrupt()` as `requestSince` is.
	**/
	public function requestBound(s:String, parameters:Null<StringMap<Dynamic>>, since:Int):ResultSet {
		return __requestWith(s, parameters, since);
	}

	@:noCompletion private function __requestWith(s:String, parameters:Null<StringMap<Dynamic>>, since:Int):ResultSet {
		settle();
		var statement:JvmSQLiteStatement = __take(s, parameters);
		var run:Int;

		try {
			run = __begin(since);
		} catch (e:Dynamic) {
			__give(statement);
			throw e;
		}

		var rows:java.sql.ResultSet = null;
		var changed:Int = 0;

		try {
			statement.bind(parameters);

			if (statement.prepared.execute()) {
				rows = statement.prepared.getResultSet();
			} else {
				changed = __changes(statement.prepared);
			}
		} catch (e:Dynamic) {
			__end(run);
			__drop(statement);
			throw __rethrown(e);
		}

		var stopped:Bool = __end(run);
		var result:JvmSQLiteResultSet = new JvmSQLiteResultSet(this, statement, rows, changed);

		if (stopped && !result.__exhausted) {
			// Asked to stop as it started, its first step over before the
			// interrupt could reach it: interrupted now, its next step fails.
			__lock.acquire();

			if (__jdbc != null) {
				__interruptNow();
			}

			__lock.release();
		}

		if (!result.__exhausted) {
			__live = result;
		}

		return result;
	}

	/**
		`s` run with `parameters` bound, its rows given to `each` one at a
		time, as an `SQLRow` that reads the row by column, with nothing made
		for a row: `SQLiteStatement.executeEach`. Answers the rows the
		statement changed, for one that returns none. A failure in `each` ends
		the run and is thrown as it is.
	**/
	public function eachRow(s:String, parameters:Null<StringMap<Dynamic>>, since:Int, each:SQLRow->Void):Int {
		settle();
		var statement:JvmSQLiteStatement = __take(s, parameters);
		var run:Int;

		try {
			run = __begin(since);
		} catch (e:Dynamic) {
			__give(statement);
			throw e;
		}

		var rows:java.sql.ResultSet = null;
		var changed:Int = 0;
		var stopped:Bool;

		try {
			statement.bind(parameters);

			if (statement.prepared.execute()) {
				rows = statement.prepared.getResultSet();
			} else {
				changed = __changes(statement.prepared);
			}
		} catch (e:Dynamic) {
			__end(run);
			__drop(statement);
			throw __rethrown(e);
		}

		stopped = __end(run);

		if (rows == null) {
			__give(statement);
			return changed;
		}

		var row:JvmSQLiteRow = new JvmSQLiteRow(rows, statement.describe(rows));
		var inCallback:Bool = false;

		try {
			var more:Bool = rows.next();

			if (stopped && more) {
				__lock.acquire();

				if (__jdbc != null) {
					__interruptNow();
				}

				__lock.release();
			}

			while (more) {
				inCallback = true;
				each(row);
				inCallback = false;
				more = rows.next();
			}
		} catch (e:Dynamic) {
			__close(rows);

			if (inCallback) {
				__give(statement);
				throw e;
			}

			__drop(statement);
			throw __rethrown(e);
		}

		__close(rows);
		__give(statement);
		return 0;
	}

	/**
		The start of a run: refused with "interrupted" when an `interrupt()`
		has been made since `since` (a synchronous connection) or the run the
		worker published has been asked to stop (an asynchronous one).
		Answers the run, which `__end` ends.
	**/
	@:noCompletion private function __begin(since:Int):Int {
		var runs:JvmSQLiteRuns = __runs;
		var run:Int;
		runs.mutex.acquire();

		if (__own) {
			if (runs.cancels != since) {
				runs.mutex.release();
				throw INTERRUPTED;
			}

			run = ++__syncRun;

			if (run == 0) {
				run = __syncRun = 1;
			}

			runs.current = run;
		} else {
			run = runs.current;

			if (run != 0 && runs.stopping == run) {
				runs.mutex.release();
				throw INTERRUPTED;
			}
		}

		runs.mutex.release();
		return run;
	}

	/** Once the first step is over: whether the run was asked to stop meanwhile. A synchronous run is over. **/
	@:noCompletion private function __end(run:Int):Bool {
		var runs:JvmSQLiteRuns = __runs;
		runs.mutex.acquire();
		var stopped:Bool = run != 0 && runs.stopping == run;

		if (__own) {
			runs.current = 0;

			if (stopped) {
				runs.stopping = 0;
			}
		}

		runs.mutex.release();
		return stopped;
	}

	/**
		`s`'s statement: the one kept for its text when it is idle, or a new
		one, kept for the text when it is not already. One whose `:name`s
		SQLite does not number as they are written (the text mixes them with
		`?`, `@name` or `$name`) has `parameters` written into its text as
		literals instead, and is prepared for that run alone. Given back with
		`__give` once its run is over.
	**/
	@:noCompletion private function __take(s:String, parameters:Null<StringMap<Dynamic>>):JvmSQLiteStatement {
		var kept:JvmSQLiteStatement = __prepared.get(s);

		if (kept != null && kept.names == null && parameters != null) {
			return __literal(s, parameters);
		}

		if (kept != null && !kept.busy) {
			kept.busy = true;
			return kept;
		}

		var statement:JvmSQLiteStatement = __prepare(s);

		if (statement.names == null && parameters != null && kept == null) {
			// Kept idle, so the next run of the text knows at once to write
			// its values in.
			__keep(s, statement);
			return __literal(s, parameters);
		}

		statement.busy = true;

		if (kept == null) {
			__keep(s, statement);
		} else {
			// Its text's kept one is running (a statement read a page at a
			// time, another run of the same text meanwhile): used once, freed.
			statement.kept = false;
		}

		return statement;
	}

	/** `s` with `parameters` written into it as literals, prepared for this run alone. **/
	@:noCompletion private function __literal(s:String, parameters:StringMap<Dynamic>):JvmSQLiteStatement {
		var statement:JvmSQLiteStatement = __prepare(@:privateAccess crossbyte.db.sql.sqlite.SQLiteConnection.__substitute(s, parameters));
		statement.kept = false;
		statement.literal = true;
		statement.busy = true;
		return statement;
	}

	/** Keeps `statement` for `s`, in place of the oldest kept once there are `PREPARED_LIMIT`. **/
	@:noCompletion private function __keep(s:String, statement:JvmSQLiteStatement):Void {
		__prepared.set(s, statement);
		__preparedOrder.push(s);

		if (__preparedOrder.length > PREPARED_LIMIT) {
			var oldest:String = __preparedOrder.shift();
			var old:JvmSQLiteStatement = __prepared.get(oldest);
			__prepared.remove(oldest);

			if (old != null) {
				if (old.busy) {
					// Running: freed when it is given back.
					old.kept = false;
				} else {
					old.free();
				}
			}
		}
	}

	/** `s` prepared, or refused as the native connection refuses it. **/
	@:noCompletion private function __prepare(s:String):JvmSQLiteStatement {
		var jdbc:java.sql.Connection = __jdbc;

		if (jdbc == null) {
			throw "Sqlite error : the connection is closed";
		}

		var prepared:java.sql.PreparedStatement;

		try {
			prepared = jdbc.prepareStatement(s);
		} catch (e:java.sql.SQLException) {
			throw "Sqlite error in " + s + " : " + __message(e);
		}

		// After the prepare, as SQLite reads the first statement before it
		// looks at what follows.
		if (JvmSQLiteText.firstEnd(s) < s.length) {
			try {
				prepared.close();
			} catch (_:Dynamic) {}

			throw "Cannot execute several SQL requests at the same time";
		}

		var statement:JvmSQLiteStatement;

		try {
			statement = new JvmSQLiteStatement(s, prepared);
		} catch (e:Dynamic) {
			try {
				prepared.close();
			} catch (_:Dynamic) {}

			throw __rethrown(e);
		}

		return statement;
	}

	/** `statement`'s run is over: kept for its next, or freed. **/
	@:noCompletion private function __give(statement:JvmSQLiteStatement):Void {
		statement.busy = false;

		if (!statement.kept) {
			statement.free();
		}
	}

	/**
		`statement`'s run failed: freed, and no longer kept for its text.
		sqlite-jdbc finalizes a statement whose step fails with anything but
		SQLITE_BUSY, SQLITE_LOCKED, SQLITE_MISUSE or SQLITE_CONSTRAINT (an
		interrupt among them), and one kept after that would refuse its next
		run as "statement is not executing". The next run prepares it afresh.
	**/
	@:noCompletion private function __drop(statement:JvmSQLiteStatement):Void {
		if (__prepared.get(statement.text) == statement) {
			__prepared.remove(statement.text);
			__preparedOrder.remove(statement.text);
		}

		statement.kept = false;
		__give(statement);
	}

	/** Whether no transaction is open, as SQLite has it. **/
	public var autocommit(get, never):Bool;

	/**
		Asks SQLite, which refuses a `BEGIN` inside a transaction: one it
		takes opened nothing yet (a deferred `BEGIN` takes no lock), and is
		rolled back at once. What the result still live has left is read
		first, as the next request would read it, so that no statement of
		the connection's is part way through as the transaction comes and goes.
	**/
	private function get_autocommit():Bool {
		if (__jdbc == null) {
			throw "Sqlite error : the connection is closed";
		}

		settle();

		try {
			__plain.execute("BEGIN");
		} catch (e:java.sql.SQLException) {
			if (__message(e).indexOf("within a transaction") >= 0) {
				return false;
			}

			throw __error(e);
		}

		try {
			__plain.execute("ROLLBACK");
		} catch (e:java.sql.SQLException) {
			throw __error(e);
		}

		return true;
	}

	/**
		Ends `result`, when it is the statement still part way through its
		rows: its read ended now, and the rows it had left never read, where
		the next request would first have read them all into its hands.
		Reading it again finds no rows.
	**/
	public function discard(result:ResultSet):Void {
		var live:JvmSQLiteResultSet = __live;

		if (result == null || result != live) {
			return;
		}

		__live = null;

		if (live.__exhausted) {
			return;
		}

		live.__exhausted = true;
		live.__cache.clear();
		live.__release();
	}

	public function close():Void {
		// Let go of under the lock first: an interrupt() already running
		// finishes with the connection before it is closed, and one arriving
		// later finds nothing.
		__lock.acquire();
		var jdbc:java.sql.Connection = __jdbc;
		__jdbc = null;
		__lock.release();

		if (jdbc == null) {
			return;
		}

		var live:JvmSQLiteResultSet = __live;
		__live = null;

		if (live != null && !live.__exhausted) {
			live.__exhausted = true;
			live.__cache.clear();
			live.__release();
		}

		for (statement in __prepared) {
			if (statement.busy) {
				statement.kept = false;
			}

			statement.free();
		}

		__prepared = new StringMap();
		__preparedOrder = [];

		try {
			__interrupter.close();
			__plain.close();
		} catch (_:Dynamic) {}

		try {
			jdbc.close();
		} catch (e:java.sql.SQLException) {
			throw __error(e);
		}
	}

	public function escape(s:String):String {
		return s.split("'").join("''");
	}

	public function quote(s:String):String {
		if (s.indexOf(String.fromCharCode(0)) >= 0) {
			return "x'" + Bytes.ofString(s).toHex() + "'";
		}

		return "'" + s.split("'").join("''") + "'";
	}

	public function addValue(s:StringBuf, v:Dynamic):Void {
		if (v == null) {
			s.add("NULL");
		} else if (Std.isOfType(v, Bool)) {
			s.add(v ? 1 : 0);
		} else if (Std.isOfType(v, Int) || Std.isOfType(v, Float)) {
			s.add(v);
		} else {
			s.add(quote(Std.string(v)));
		}
	}

	/**
		The rowid of the last insert, held to an Int as the native glue holds
		it: 2^31 - 1 for one past it, -1 for a negative one below -2^31, either
		of which `SQLiteConnection` asks SQLite for whole.
	**/
	public function lastInsertId():Int {
		var rows:java.sql.ResultSet;
		var id:haxe.Int64;

		try {
			rows = __plain.executeQuery("SELECT last_insert_rowid()");
			rows.next();
			id = rows.getLong(1);
			rows.close();
		} catch (e:java.sql.SQLException) {
			throw __error(e);
		}

		if (id > 0x7FFFFFFF) {
			return 0x7FFFFFFF;
		}

		if (id < -0x7FFFFFFF - 1) {
			return -1;
		}

		return haxe.Int64.toInt(id);
	}

	public function dbName():String {
		return "SQLite";
	}

	public function startTransaction():Void {
		request("BEGIN TRANSACTION");
	}

	public function commit():Void {
		request("COMMIT");
	}

	public function rollback():Void {
		request("ROLLBACK");
	}

	@:noCompletion private static function __close(rows:java.sql.ResultSet):Void {
		try {
			rows.close();
		} catch (_:Dynamic) {}
	}

	/** The rows a statement with no result columns changed, as `sqlite3_changes` counts them; never below 0. **/
	@:noCompletion private static function __changes(statement:java.sql.PreparedStatement):Int {
		var count:Int = statement.getUpdateCount();
		return count < 0 ? 0 : count;
	}

	/** `e`, a JDBC failure, as the native connection words its own; anything else as it is. **/
	@:noCompletion private static function __rethrown(e:Dynamic):Dynamic {
		if (Std.isOfType(e, java.sql.SQLException)) {
			return __error(cast e);
		}

		return e;
	}

	/** A failure of SQLite's, as the native connection words it. **/
	@:noCompletion private static function __error(e:java.sql.SQLException):String {
		// The primary result code: SQLITE_BUSY and SQLITE_LOCKED are a wait
		// that ran out, as the glue tells them apart.
		var code:Int = e.getErrorCode() & 0xFF;
		return (code == 5 || code == 6 ? "Database is busy : " : "Sqlite error : ") + __message(e);
	}

	/**
		SQLite's own message for `e`: sqlite-jdbc writes "[CODE] what the code
		means (message)", and the message is what `sqlite3_errmsg` gave.
	**/
	@:noCompletion private static function __message(e:java.sql.SQLException):String {
		var text:String = e.getMessage();

		if (text == null) {
			return "unknown error";
		}

		if (StringTools.startsWith(text, "[") && StringTools.endsWith(text, ")")) {
			var code:Int = text.indexOf("] ");
			var open:Int = code < 0 ? -1 : text.indexOf(" (", code);

			if (open >= 0) {
				return text.substring(open + 2, text.length - 1);
			}
		}

		return text;
	}
}

/**
	Where a run stands, for a `cancel()` to stop it and only it: the run under
	way, and the one asked to stop. A synchronous connection's own, with the
	count of its `interrupt()`s; or an asynchronous connection's, which its
	worker publishes its runs in (`SQLiteConnection.__sqlWork`) and its
	`cancel()` reads (`__stopRun`), under `mutex`, so that one of the two
	always sees the other.
**/
@:noCompletion
class JvmSQLiteRuns {
	public var mutex:Mutex = new Mutex();
	/** The run under way; 0 for none. **/
	public var current:Int = 0;
	/** The run a cancel() asked to stop; 0 for none. **/
	public var stopping:Int = 0;
	/** A synchronous connection's `interrupt()`s so far. **/
	public var cancels:Int = 0;

	public function new() {}
}

/**
	A statement prepared on a `JvmSQLiteConnection`, kept for its text, and
	the parameters it binds: the `:name` each of SQLite's indexes stands for.
**/
@:noCompletion
@:allow(crossbyte.db.sql.sqlite._internal.JvmSQLiteConnection)
@:allow(crossbyte.db.sql.sqlite._internal.JvmSQLiteResultSet)
class JvmSQLiteStatement {
	public var text(default, null):String;
	public var prepared(default, null):java.sql.PreparedStatement;
	/** Whether a run has it: one that has must not be run again until given back. **/
	public var busy:Bool = false;
	/** Whether the connection keeps it for its text; one not kept is freed when given back. **/
	public var kept:Bool = true;
	/** Whether its text has the run's values written into it. **/
	public var literal:Bool = false;
	/**
		The name each parameter index stands for, from 0, in the order SQLite
		numbers them, which is the order each `:name` is first written; null
		when SQLite counts other parameters than those (`?`, `@name`, `$name`).
	**/
	public var names(default, null):Null<Array<String>>;
	// Each column's name, and whether it was declared BOOL, as the last run
	// found them: SQLite prepares a statement again when the schema changes.
	@:noCompletion private var __columns:Array<String> = null;
	@:noCompletion private var __bools:Array<Bool> = null;

	public function new(text:String, prepared:java.sql.PreparedStatement) {
		this.text = text;
		this.prepared = prepared;
		var found:Array<Int> = ParamBinder.placeholders(text, false, false);
		var written:Array<String> = [];
		var k:Int = 0;

		while (k < found.length) {
			var name:String = text.substring(found[k] + 1, found[k + 1]);

			if (written.indexOf(name) < 0) {
				written.push(name);
			}

			k += 2;
		}

		var count:Int;

		try {
			count = prepared.getParameterMetaData().getParameterCount();
		} catch (e:java.sql.SQLException) {
			throw @:privateAccess JvmSQLiteConnection.__error(e);
		}

		names = count == written.length ? written : null;

		// Named twice, the glue refuses the statement: its rows would have one
		// field for two columns.
		var columns:Array<String> = __readColumns(prepared.getMetaData());
		var seen:StringMap<Bool> = new StringMap();

		for (column in columns) {
			if (seen.exists(column)) {
				throw "Error, same field is two times in the request " + text;
			}

			seen.set(column, true);
		}
	}

	/**
		Unbinds every value, and binds `parameters` to the `:name`s the
		statement has; one with no value reads as NULL.
	**/
	public function bind(parameters:Null<StringMap<Dynamic>>):Void {
		// What is left unbound reads as NULL.
		prepared.clearParameters();

		if (parameters == null || names == null || literal) {
			return;
		}

		for (i in 0...names.length) {
			var name:String = names[i];

			if (parameters.exists(name)) {
				__bindValue(i + 1, parameters.get(name));
			}
		}
	}

	/**
		`value` at `index`, as the native connection binds it: NULL, a Bool as
		1 or 0, an Int or Int64 as an integer, a Float as a real (a whole one
		within 2^53 as an integer), a String as text (as a blob of its UTF-8
		when it holds a NUL), Bytes as a blob, and anything else (a Date) as
		the text `Std.string` gives it.
	**/
	@:noCompletion private function __bindValue(index:Int, value:Dynamic):Void {
		if (value == null) {
			prepared.setNull(index, java.sql.Types.NULL);
		} else if (jvm.Jvm.instanceof(value, java.lang.Boolean.BooleanClass)) {
			prepared.setInt(index, (value : Bool) ? 1 : 0);
		} else if (jvm.Jvm.instanceof(value, java.lang.Integer.IntegerClass)) {
			prepared.setLong(index, (cast value : java.lang.Integer.IntegerClass).longValue());
		} else if (jvm.Jvm.instanceof(value, java.lang.Long.LongClass)) {
			prepared.setLong(index, (cast value : java.lang.Long.LongClass).longValue());
		} else if (jvm.Jvm.instanceof(value, java.lang.Number)) {
			var d:Float = (cast value : java.lang.Number).doubleValue();

			if (d == d && d >= -9007199254740992.0 && d <= 9007199254740992.0 && Math.ffloor(d) == d) {
				prepared.setLong(index, haxe.Int64.fromFloat(d));
			} else {
				prepared.setDouble(index, d);
			}
		} else if (Std.isOfType(value, String)) {
			var text:String = value;

			if (text.indexOf(String.fromCharCode(0)) >= 0) {
				prepared.setBytes(index, Bytes.ofString(text).getData());
			} else {
				prepared.setString(index, text);
			}
		} else if (Std.isOfType(value, Bytes)) {
			var bytes:Bytes = value;
			var data:haxe.io.BytesData = bytes.getData();

			if (data.length != bytes.length) {
				data = bytes.sub(0, bytes.length).getData();
			}

			prepared.setBytes(index, data);
		} else {
			prepared.setString(index, Std.string(value));
		}
	}

	/**
		Each column's name and whether it was declared BOOL, for `rows`, a run
		of this statement: kept while the columns stay what they were.
	**/
	public function describe(rows:java.sql.ResultSet):JvmSQLiteColumns {
		var meta:java.sql.ResultSetMetaData = rows.getMetaData();
		var count:Int = __columnCount(meta);

		if (__columns == null || __columns.length != count || (count > 0 && __columns[0] != meta.getColumnLabel(1))) {
			__columns = __readColumns(meta);
			__bools = [for (i in 0...count) meta.getColumnTypeName(i + 1) == "BOOL"];
		}

		return new JvmSQLiteColumns(__columns, __bools);
	}

	@:noCompletion private static function __readColumns(meta:java.sql.ResultSetMetaData):Array<String> {
		var count:Int = __columnCount(meta);
		return [for (i in 0...count) meta.getColumnLabel(i + 1)];
	}

	/** How many columns `meta` has: sqlite-jdbc's `getColumnCount` refuses a statement with none, as column 1 out of bounds. **/
	@:noCompletion private static function __columnCount(meta:Null<java.sql.ResultSetMetaData>):Int {
		if (meta == null) {
			return 0;
		}

		try {
			return meta.getColumnCount();
		} catch (_:java.sql.SQLException) {
			return 0;
		}
	}

	/** Closes it. Nothing may use it after. **/
	public function free():Void {
		var statement:java.sql.PreparedStatement = prepared;

		if (statement != null) {
			prepared = null;

			try {
				statement.close();
			} catch (_:Dynamic) {}
		}
	}
}

/** A run's columns: each one's name, and whether it was declared BOOL. **/
@:noCompletion
class JvmSQLiteColumns {
	public var names(default, null):Array<String>;
	public var bools(default, null):Array<Bool>;

	public inline function new(names:Array<String>, bools:Array<Bool>) {
		this.names = names;
		this.bools = bools;
	}
}

/**
	`SQLRow` over a JDBC result standing on a row: each read is one
	`sqlite3_column_*` call through the driver, and nothing is made for the
	row but what is read out of it.
**/
@:noCompletion
class JvmSQLiteRow implements SQLRow {
	public var columnCount(get, never):Int;

	@:noCompletion private var __rows:java.sql.ResultSet;
	@:noCompletion private var __columns:JvmSQLiteColumns;

	public function new(rows:java.sql.ResultSet, columns:JvmSQLiteColumns) {
		__rows = rows;
		__columns = columns;
	}

	private function get_columnCount():Int {
		return __columns.names.length;
	}

	public function columnName(index:Int):String {
		__check(index);
		return __columns.names[index];
	}

	public function isNull(index:Int):Bool {
		__check(index);
		return __rows.getObject(index + 1) == null;
	}

	public function getInt(index:Int):Int {
		__check(index);
		return __rows.getInt(index + 1);
	}

	public function getFloat(index:Int):Float {
		__check(index);
		return __rows.getDouble(index + 1);
	}

	public function getBool(index:Int):Bool {
		__check(index);
		return JvmSQLiteResultSet.truth(__rows, index);
	}

	public function getString(index:Int):Null<String> {
		__check(index);
		return __rows.getString(index + 1);
	}

	public function getBytes(index:Int):Null<Bytes> {
		__check(index);
		var data:haxe.io.BytesData = __rows.getBytes(index + 1);
		return data == null ? null : Bytes.ofData(data);
	}

	public function getValue(index:Int):Dynamic {
		__check(index);
		return JvmSQLiteResultSet.valueOf(__rows, index, __columns.bools[index]);
	}

	@:noCompletion private inline function __check(index:Int):Void {
		if (index < 0 || index >= __columns.names.length) {
			throw new crossbyte.errors.RangeError('Column $index of ${__columns.names.length}.');
		}
	}
}

/**
	A request's result: its rows as objects with a field per column (an Int,
	or an Int64 past 32 bits; a Float; a String; a blob's `BytesData`; a Bool
	for a column declared BOOL; null for NULL), read as they are asked for,
	or, for a statement with no result columns, the rows it changed as its
	`length`.
**/
@:noCompletion
@:allow(crossbyte.db.sql.sqlite._internal.JvmSQLiteConnection)
class JvmSQLiteResultSet implements ResultSet {
	public var length(get, null):Int;
	public var nfields(get, null):Int;

	@:noCompletion private var __owner:JvmSQLiteConnection;
	// The statement being read, until its run is over; then null, and given
	// back to the connection.
	@:noCompletion private var __statement:JvmSQLiteStatement;
	@:noCompletion private var __rows:java.sql.ResultSet;
	@:noCompletion private var __columns:JvmSQLiteColumns;
	@:noCompletion private var __changed:Int;
	@:noCompletion private var __cache:List<Dynamic> = new List();
	// Whether the statement has no row left to give: read to its end.
	@:noCompletion private var __exhausted:Bool = false;
	// A failure __keepRest met reading ahead, thrown once the rows before it
	// have been taken, where reading them in turn would have met it.
	@:noCompletion private var __failed:Bool = false;
	@:noCompletion private var __failure:Dynamic = null;

	@:noCompletion private function new(owner:JvmSQLiteConnection, statement:JvmSQLiteStatement, rows:Null<java.sql.ResultSet>, changed:Int) {
		__owner = owner;
		__statement = statement;
		__rows = rows;
		__changed = changed;

		if (rows == null) {
			__columns = new JvmSQLiteColumns([], []);
			__exhausted = true;
			__release();
			return;
		}

		__columns = statement.describe(rows);
		// The first row, which the statement's first step found, read now:
		// a statement with none is over at once.
		hasNext();
	}

	private function get_length():Int {
		if (__columns.names.length != 0) {
			var row:Dynamic = __step();

			while (row != null) {
				__cache.add(row);
				row = __step();
			}

			return __cache.length;
		}

		return __changed;
	}

	private function get_nfields():Int {
		return __columns.names.length;
	}

	/** The next row from the statement itself, or null once it has none. **/
	@:noCompletion private function __step():Dynamic {
		if (__exhausted) {
			return null;
		}

		var rows:java.sql.ResultSet = __rows;
		var more:Bool;

		try {
			more = rows.next();
		} catch (e:Dynamic) {
			__exhausted = true;
			__fail();
			throw @:privateAccess JvmSQLiteConnection.__rethrown(e);
		}

		if (!more) {
			__exhausted = true;
			__release();
			return null;
		}

		var row:Dynamic = {};
		var names:Array<String> = __columns.names;
		var bools:Array<Bool> = __columns.bools;

		for (i in 0...names.length) {
			Reflect.setField(row, names[i], valueOf(rows, i, bools[i]));
		}

		return row;
	}

	/** Ends the run: the statement given back to be run again. **/
	@:noCompletion private function __release():Void {
		var rows:java.sql.ResultSet = __rows;

		if (rows != null) {
			// Kept for reading the row it stood on (getResult), as the glue
			// reads its current row until it is told to read another.
			@:privateAccess JvmSQLiteConnection.__close(rows);
		}

		var statement:JvmSQLiteStatement = __statement;

		if (statement != null) {
			__statement = null;
			__owner.__give(statement);
		}
	}

	/** Ends the run that failed: the statement let go of, as sqlite-jdbc may have finalized it. **/
	@:noCompletion private function __fail():Void {
		var rows:java.sql.ResultSet = __rows;

		if (rows != null) {
			@:privateAccess JvmSQLiteConnection.__close(rows);
		}

		var statement:JvmSQLiteStatement = __statement;

		if (statement != null) {
			__statement = null;
			__owner.__drop(statement);
		}
	}

	/** Reads the rows the statement has left into this result's own hands. **/
	@:noCompletion private function __keepRest():Void {
		try {
			var row:Dynamic = __step();

			while (row != null) {
				__cache.add(row);
				row = __step();
			}
		} catch (e:Dynamic) {
			__exhausted = true;
			__failed = true;
			__failure = e;
		}
	}

	public function hasNext():Bool {
		var row:Dynamic = next();

		if (row == null) {
			return false;
		}

		__cache.push(row);
		return true;
	}

	public function next():Dynamic {
		var cached:Dynamic = __cache.pop();

		if (cached != null) {
			return cached;
		}

		if (__failed) {
			__failed = false;
			var failure:Dynamic = __failure;
			__failure = null;
			throw failure;
		}

		return __step();
	}

	public function results():List<Dynamic> {
		var out:List<Dynamic> = new List();

		while (true) {
			var row:Dynamic = next();

			if (row == null) {
				break;
			}

			out.add(row);
		}

		return out;
	}

	public function getResult(n:Int):String {
		return __current(n).getString(n + 1);
	}

	public function getIntResult(n:Int):Int {
		return __current(n).getInt(n + 1);
	}

	public function getFloatResult(n:Int):Float {
		return __current(n).getDouble(n + 1);
	}

	/**
		The result standing on the row last read, for reading column `n` of it
		by position; refused as the glue refuses once there is none.
	**/
	@:noCompletion private function __current(n:Int):java.sql.ResultSet {
		if (__statement == null) {
			throw "Sqlite: no more results";
		}

		if (n < 0 || n >= __columns.names.length) {
			throw "Sqlite: Invalid index";
		}

		return __rows;
	}

	public function getFieldsNames():Null<Array<String>> {
		return null;
	}

	/**
		Column `index` of the row `rows` stands on, as the glue makes it: an
		Int, or an Int64 past 32 bits (a Bool for a column declared BOOL); a
		Float; a String; a blob's `BytesData`; null for NULL.
	**/
	public static function valueOf(rows:java.sql.ResultSet, index:Int, bool:Bool):Dynamic {
		var value:Dynamic = rows.getObject(index + 1);

		if (value == null) {
			return null;
		}

		if (jvm.Jvm.instanceof(value, java.lang.Integer.IntegerClass)) {
			return bool ? (cast value : java.lang.Integer.IntegerClass).intValue() != 0 : value;
		}

		if (jvm.Jvm.instanceof(value, java.lang.Long.LongClass)) {
			// Past 32 bits: an Int64, as the native glue gives it.
			return bool ? (cast value : java.lang.Long.LongClass).longValue() != 0 : value;
		}

		return value;
	}

	/** Column `index` as `SQLRow.getBool` reads it. **/
	public static function truth(rows:java.sql.ResultSet, index:Int):Bool {
		var value:Dynamic = rows.getObject(index + 1);

		if (value == null) {
			return false;
		}

		if (jvm.Jvm.instanceof(value, java.lang.Number)) {
			return (cast value : java.lang.Number).doubleValue() != 0;
		}

		var text:String = rows.getString(index + 1);
		return !(text == null || text == "" || text == "0" || text == "f" || text == "false");
	}
}

/**
	Where a statement's text ends as SQLite reads it: what `sqlite3_prepare`
	would leave as its tail, so a text holding a second statement is refused
	as the native connection refuses it (sqlite-jdbc would run the first and
	drop the rest without a word). The tokens and states are SQLite's own
	`sqlite3_complete`'s, which a trigger's body, with semicolons inside its
	BEGIN and END, does not end.
**/
@:noCompletion
class JvmSQLiteText {
	// Tokens.
	static inline var SEMI:Int = 0;
	static inline var WS:Int = 1;
	static inline var OTHER:Int = 2;
	static inline var EXPLAIN:Int = 3;
	static inline var CREATE:Int = 4;
	static inline var TEMP:Int = 5;
	static inline var TRIGGER:Int = 6;
	static inline var END:Int = 7;

	// complete.c's table: the state after each token, by state and token.
	static final TRANS:Array<Array<Int>> = [
		[1, 0, 2, 3, 4, 2, 2, 2], // 0 INVALID
		[1, 1, 2, 3, 4, 2, 2, 2], // 1 START
		[1, 2, 2, 2, 2, 2, 2, 2], // 2 NORMAL
		[1, 3, 3, 2, 4, 2, 2, 2], // 3 EXPLAIN
		[1, 4, 2, 2, 2, 4, 5, 2], // 4 CREATE
		[6, 5, 5, 5, 5, 5, 5, 5], // 5 TRIGGER
		[6, 6, 5, 5, 5, 5, 5, 7], // 6 SEMI
		[1, 7, 5, 5, 5, 5, 5, 5], // 7 END
	];

	/**
		The index just past the semicolon that ends `text`'s first statement,
		or `text.length` when nothing does: anything from there on, whitespace
		included, is a tail the native connection refuses.
	**/
	public static function firstEnd(text:String):Int {
		var state:Int = 0;
		var i:Int = 0;
		var len:Int = text.length;

		while (i < len) {
			var c:Int = StringTools.fastCodeAt(text, i);
			var token:Int;
			var next:Int = i + 1;

			if (c == ";".code) {
				token = SEMI;
			} else if (c == " ".code || c == "\t".code || c == "\n".code || c == "\r".code || c == 12) {
				token = WS;
			} else if (c == "/".code && i + 1 < len && StringTools.fastCodeAt(text, i + 1) == "*".code) {
				var close:Int = text.indexOf("*/", i + 2);
				next = close < 0 ? len : close + 2;
				token = WS;
			} else if (c == "-".code && i + 1 < len && StringTools.fastCodeAt(text, i + 1) == "-".code) {
				var eol:Int = text.indexOf("\n", i + 2);
				next = eol < 0 ? len : eol + 1;
				token = WS;
			} else if (c == "[".code) {
				var close:Int = text.indexOf("]", i + 1);
				next = close < 0 ? len : close + 1;
				token = OTHER;
			} else if (c == "'".code || c == "\"".code || c == "`".code) {
				// To the closing quote; a doubled one stands for itself and
				// the scan goes on past it.
				var j:Int = i + 1;

				while (j < len && StringTools.fastCodeAt(text, j) != c) {
					j++;
				}

				next = j < len ? j + 1 : len;
				token = OTHER;
			} else if (__isIdChar(c)) {
				var j:Int = i + 1;

				while (j < len && __isIdChar(StringTools.fastCodeAt(text, j))) {
					j++;
				}

				next = j;
				token = switch (text.substring(i, j).toLowerCase()) {
					case "create": CREATE;
					case "trigger": TRIGGER;
					case "temp", "temporary": TEMP;
					case "end": END;
					case "explain": EXPLAIN;
					default: OTHER;
				}
			} else {
				token = OTHER;
			}

			var after:Int = TRANS[state][token];

			if (token == SEMI && after == 1 && state != 0 && state != 1) {
				return next;
			}

			state = after;
			i = next;
		}

		return len;
	}

	static inline function __isIdChar(c:Int):Bool {
		return (c >= "a".code && c <= "z".code) || (c >= "A".code && c <= "Z".code) || (c >= "0".code && c <= "9".code) || c == "_".code
			|| c == "$".code || c >= 0x80;
	}
}
/** sqlite-jdbc's progress handler (`org.sqlite.ProgressHandler`): extern, so CrossByte builds without the driver's jar. **/
@:native("org.sqlite.ProgressHandler")
@:noCompletion
extern class SQLiteProgressHandler {
	function new():Void;
	static function setHandler(connection:java.sql.Connection, vmCalls:Int, handler:SQLiteProgressHandler):Void;
	static function clearHandler(connection:java.sql.Connection):Void;
	private function progress():Int;
}

/**
	A connection's progress handler: stops the run under way when a
	`cancel()` has asked for that run to stop (`JvmSQLiteRuns.stopping`), as
	the native connection's does, so an interrupt SQLite cleared as the run
	started does not let it run on.
**/
@:noCompletion
class JvmSQLiteProgress extends SQLiteProgressHandler {
	@:noCompletion private var __runs:JvmSQLiteRuns;

	public function new(runs:JvmSQLiteRuns) {
		super();
		__runs = runs;
	}

	override private function progress():Int {
		var runs:JvmSQLiteRuns = __runs;
		runs.mutex.acquire();
		var stop:Bool = runs.current != 0 && runs.stopping == runs.current;
		runs.mutex.release();
		return stop ? 1 : 0;
	}
}

#end
