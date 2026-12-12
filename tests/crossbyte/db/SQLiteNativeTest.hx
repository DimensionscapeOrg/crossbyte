package crossbyte.db;

#if (cpp || jvm)
import crossbyte.db.sql.sqlite.SQLiteConnection;
import crossbyte.db.sql.sqlite.SQLiteMode;
import crossbyte.db.sql.sqlite.SQLiteStatement;
import crossbyte.errors.IllegalOperationError;
import crossbyte.errors.SQLError;
import crossbyte.events.SQLErrorEvent;
import crossbyte.events.SQLEvent;
import crossbyte.test.Require;
import crossbyte.utils.Logger;
import haxe.io.Path;
import sys.FileSystem;
import utest.Assert;

/**
 * SQLite through the driver, natively and on the jvm, where the driver can open one.
 */
class SQLiteNativeTest extends utest.Test {
	private var __paths:Array<String> = [];

	public function teardown():Void {
		for (path in __paths) {
			for (suffix in ["", "-journal", "-wal", "-shm"]) {
				try {
					if (FileSystem.exists(path + suffix)) {
						FileSystem.deleteFile(path + suffix);
					}
				} catch (_:Dynamic) {}
			}
		}

		__paths = [];
	}

	public function testATransactionBegunAsSqlIsSeen():Void {
		// inTransaction follows SQLite, not only begin(), commit() and
		// rollback(), so a BEGIN sent as SQL reads as a transaction.
		var connection:SQLiteConnection = new SQLiteConnection();
		connection.open(null, SQLiteMode.CREATE, false, 4096);

		connection.request("BEGIN");
		Assert.isTrue(connection.inTransaction);

		connection.request("COMMIT");
		Assert.isFalse(connection.inTransaction);

		connection.begin();
		Assert.isTrue(connection.inTransaction);
		connection.request("ROLLBACK");
		Assert.isFalse(connection.inTransaction, "a ROLLBACK sent as SQL left the flag set");

		connection.close();
		Assert.isFalse(connection.inTransaction);
	}

	public function testThePoolRollsBackATransactionBegunAsSql():Void {
		var path:String = __path("pool-rollback");
		var setup:SQLiteConnection = new SQLiteConnection();
		setup.open(path, SQLiteMode.CREATE, false, 4096);
		setup.request("CREATE TABLE ledger (amount INTEGER)");
		setup.close();

		var pool:ConnectionPool<SQLiteConnection> = new ConnectionPool<SQLiteConnection>({
			factory: function():SQLiteConnection {
				var connection:SQLiteConnection = new SQLiteConnection();
				connection.open(path, SQLiteMode.UPDATE, false, 4096);
				return connection;
			},
			close: c -> c.close(),
			maxSize: 1
		});

		var first:SQLiteConnection = pool.acquire();
		first.request("BEGIN");
		first.request("INSERT INTO ledger (amount) VALUES (100)");
		Logger.recordSink = _ -> {};
		pool.release(first);
		Logger.recordSink = null;

		var rows:Int = pool.withConnection(function(c:SQLiteConnection):Int {
			var result = c.request("SELECT COUNT(*) AS n FROM ledger");
			return result.hasNext() ? Std.int(Reflect.field(result.next(), "n")) : -1;
		});

		Assert.equals(0, rows, "the write of an abandoned transaction survived its release");
		Assert.isFalse(pool.withConnection(c -> c.inTransaction));
		pool.close();
	}

	public function testIntegersAreReadAtSixtyFourBits():Void {
		// An INTEGER column is not read with sqlite3_column_int, which keeps the
		// low 32 bits: a millisecond timestamp, 1727600000000, would come back
		// as 1023147008.
		var connection:SQLiteConnection = new SQLiteConnection();
		connection.open(null, SQLiteMode.CREATE, false, 4096);
		connection.request("CREATE TABLE t (ms INTEGER, big INTEGER, small INTEGER, negative INTEGER)");
		connection.request("INSERT INTO t VALUES (1727600000000, 9007199254740993, 5, -9223372036854775808)");

		var rows = connection.request("SELECT ms, big, small, negative FROM t");
		Assert.isTrue(rows.hasNext());
		var row:Dynamic = rows.next();

		var ms:haxe.Int64 = Reflect.field(row, "ms");
		Assert.equals("1727600000000", haxe.Int64.toStr(ms));
		// Past 2^53, where a Float would round it.
		var big:haxe.Int64 = Reflect.field(row, "big");
		Assert.equals("9007199254740993", haxe.Int64.toStr(big));
		var negative:haxe.Int64 = Reflect.field(row, "negative");
		Assert.equals("-9223372036854775808", haxe.Int64.toStr(negative));
		// One that fits an Int stays one.
		var small:Dynamic = Reflect.field(row, "small");
		Assert.isTrue(Std.isOfType(small, Int));
		Assert.equals(5, (small : Int));

		connection.close();
	}

	public function testAnAsyncBeginImmediateTakesItsLockAtOnce():Void {
		// The asynchronous begin() honours its option, rather than always
		// beginning a deferred transaction, which takes no lock until its first
		// write and can fail with SQLITE_BUSY there, part way through.
		var path:String = __path("async-immediate");
		var setup:SQLiteConnection = new SQLiteConnection();
		setup.open(path, SQLiteMode.CREATE, false, 4096);
		setup.request("CREATE TABLE t (x INTEGER)");
		setup.close();

		var holder:SQLiteConnection = new SQLiteConnection();
		var events:Array<String> = [];

		for (type in [SQLEvent.OPEN, SQLEvent.BEGIN, SQLEvent.ROLLBACK, SQLEvent.CLOSE]) {
			holder.addEventListener(type, e -> events.push(e.type));
		}

		holder.addEventListener(SQLErrorEvent.ERROR, e -> events.push("error"));
		holder.openAsync(path, SQLiteMode.UPDATE, false, 4096);
		holder.begin("IMMEDIATE");
		__pumpUntil(() -> events.indexOf(SQLEvent.BEGIN) >= 0 || events.indexOf("error") >= 0);
		Assert.isTrue(events.indexOf(SQLEvent.BEGIN) >= 0, events.join(","));

		// A second connection cannot take the write lock now.
		var other:SQLiteConnection = new SQLiteConnection();
		other.open(path, SQLiteMode.UPDATE, false, 4096);
		// Refused at once, rather than after lockWaitTimeout's 5 s.
		other.lockWaitTimeout = 0;
		var locked:Bool = false;

		try {
			other.request("BEGIN IMMEDIATE");
			other.request("ROLLBACK");
		} catch (_:Dynamic) {
			locked = true;
		}

		other.close();
		Assert.isTrue(locked, "the asynchronous BEGIN IMMEDIATE began deferred, holding no lock");

		holder.rollback();
		holder.close();
		__pumpUntil(() -> events.indexOf(SQLEvent.CLOSE) >= 0);
	}

	public function testAFailedStatementDoesNotFailTheNextOne():Void {
		// A statement whose step failed is finalized at once, not only when the
		// next one replaces it, which would return the old failure again, thrown
		// as "Could not finalize request": after one constraint violation, the
		// connection's next statement would fail too, and so would close(). And
		// the failure says what failed, not only "SQL logic error".
		var connection:SQLiteConnection = new SQLiteConnection();
		connection.open(null, SQLiteMode.CREATE, false, 4096);
		connection.request("CREATE TABLE users (email TEXT UNIQUE)");
		connection.request("INSERT INTO users VALUES ('a@example.com')");

		var message:String = "";

		try {
			connection.request("INSERT INTO users VALUES ('a@example.com')");
		} catch (e:Dynamic) {
			message = Std.string(e);
		}

		Assert.isTrue(message.indexOf("UNIQUE") >= 0, message);

		var rows = connection.request("SELECT COUNT(*) AS n FROM users");
		Assert.isTrue(rows.hasNext());
		Assert.equals(1, (Reflect.field(rows.next(), "n") : Int));

		// The same through a failed step that leaves nothing after it.
		try {
			connection.request("INSERT INTO users VALUES ('a@example.com')");
		} catch (_:Dynamic) {}

		var closed:Bool = false;

		try {
			connection.close();
			closed = true;
		} catch (e:Dynamic) {
			message = Std.string(e);
		}

		Assert.isTrue(closed, message);
	}

	public function testASelectKeepsItsRowsOnceARowIdHasPassedThirtyTwoBits():Void {
		// A statement must not read the connection's last rowid as soon as it
		// has started: past 2^31 that is a query of its own, which hxcpp's glue
		// answers by finalizing the statement before it, and every SELECT after
		// the first rowid past 2^31 would come back with its first row only.
		var connection:SQLiteConnection = new SQLiteConnection();
		connection.open(null, SQLiteMode.CREATE, false, 4096);
		connection.request("CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)");

		for (i in 0...50) {
			connection.request('INSERT INTO t (v) VALUES ($i)');
		}

		connection.request("INSERT INTO t (id, v) VALUES (3000000000, 99)");

		var select:SQLiteStatement = new SQLiteStatement();
		select.sqlConnection = connection;
		select.text = "SELECT v FROM t";
		select.execute();
		var whole = select.getResult();
		Require.notNull(whole);
		Assert.equals(51, whole.data.length);

		// Paged, the rows still all arrive.
		select.execute(20);
		var rows:Int = select.getResult().data.length;

		while (select.executing) {
			select.next(20);
			var page = select.getResult();
			rows += page == null ? 0 : page.data.length;
		}

		Assert.equals(51, rows);

		// And an insert's own rowid is still whole.
		var insert:SQLiteStatement = new SQLiteStatement();
		insert.sqlConnection = connection;
		insert.text = "INSERT INTO t (id, v) VALUES (3000000001, 100)";
		insert.execute();
		Assert.equals(3000000001.0, insert.getResult().lastInsertRowId);
		connection.close();
	}

	public function testAnAsynchronousFailureReachesItsListener():Void {
		// A failure on an asynchronous connection is reported, not fatal: the
		// connection's own errors are not taken for a statement's message, and a
		// statement's error does not have its absent result set read.
		var connection:SQLiteConnection = new SQLiteConnection();
		var events:Array<String> = [];

		for (type in [SQLEvent.OPEN, SQLEvent.BEGIN, SQLEvent.ROLLBACK, SQLEvent.CLOSE]) {
			connection.addEventListener(type, e -> events.push(e.type));
		}

		connection.addEventListener(SQLErrorEvent.ERROR, e -> events.push("error:" + e.error.operation));
		connection.openAsync(null, SQLiteMode.CREATE, false, 4096);
		connection.begin();
		// SQLite refuses a transaction inside one.
		connection.begin();
		connection.rollback();

		var statement:SQLiteStatement = new SQLiteStatement();
		statement.sqlConnection = connection;
		statement.text = "SELECT * FROM nowhere";
		var failed:SQLError = null;
		statement.addEventListener(SQLErrorEvent.ERROR, e -> failed = e.error);
		statement.execute();

		var after:SQLiteStatement = new SQLiteStatement();
		after.sqlConnection = connection;
		after.text = "SELECT 7 AS seven";
		var seven:Dynamic = null;
		after.addEventListener(SQLEvent.RESULT, _ -> seven = Reflect.field(after.getResult().data[0], "seven"));
		after.execute();
		connection.close();

		__pumpUntil(() -> events.indexOf(SQLEvent.CLOSE) >= 0);
		Assert.same([SQLEvent.OPEN, SQLEvent.BEGIN, "error:" + SQLEvent.BEGIN, SQLEvent.ROLLBACK, SQLEvent.CLOSE], events);
		Require.notNull(failed);
		Assert.isTrue(failed.details().indexOf("no such table") >= 0, failed.details());
		Assert.isFalse(statement.executing);
		Assert.equals(7, seven, "the connection stopped answering after a failure");
	}

	public function testAsynchronousStatementsQueuedTogetherEachGetEveryRow():Void {
		// The worker reads each statement's rows before going on to the next:
		// handing each its result set while the runtime's thread read the rows,
		// with hxcpp's glue starting a statement by finalizing the one before
		// it, the first of two SELECTs of 5000 rows queued together would get
		// one row.
		var connection:SQLiteConnection = new SQLiteConnection();
		var opened:Bool = false;
		connection.addEventListener(SQLEvent.OPEN, _ -> opened = true);
		connection.openAsync(null, SQLiteMode.CREATE, false, 4096);

		var setup:SQLiteStatement = new SQLiteStatement();
		setup.sqlConnection = connection;
		setup.text = "CREATE TABLE t AS WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 5000) SELECT i FROM n";
		setup.execute();

		var counts:Array<String> = [];
		var first:SQLiteStatement = new SQLiteStatement();
		first.sqlConnection = connection;
		first.text = "SELECT i FROM t";
		first.addEventListener(SQLEvent.RESULT, _ -> counts.push("first:" + first.getResult().data.length));
		var second:SQLiteStatement = new SQLiteStatement();
		second.sqlConnection = connection;
		second.text = "SELECT i FROM t";
		second.addEventListener(SQLEvent.RESULT, _ -> counts.push("second:" + second.getResult().data.length));
		first.execute();
		second.execute();

		// And paged, with a rowid past 2^31 making each statement's rowid a
		// query of its own.
		var insert:SQLiteStatement = new SQLiteStatement();
		insert.sqlConnection = connection;
		insert.text = "INSERT INTO t (rowid, i) VALUES (3000000000, 0)";
		insert.execute();
		var paged:SQLiteStatement = new SQLiteStatement();
		paged.sqlConnection = connection;
		paged.text = "SELECT i FROM t";
		var pagedRows:Int = 0;
		paged.addEventListener(SQLEvent.RESULT, function(_) {
			var page = paged.getResult();
			pagedRows += page == null ? 0 : page.data.length;

			if (paged.executing) {
				paged.next(1000);
			}
		});
		paged.execute(1000);

		__pumpUntil(() -> counts.length >= 2 && !paged.executing);
		connection.close();
		__pumpUntil(() -> false, 0.2);

		Assert.isTrue(opened);
		Assert.same(["first:5000", "second:5000"], counts);
		Assert.equals(5001, pagedRows);
	}

	public function testOpeningAnOpenConnectionAgainIsRefused():Void {
		// open() on an open connection must not replace its handle and leave
		// the first open, unreachable and holding whatever locks it had. AIR's
		// open() throws IllegalOperationError then; so does this, and a
		// statement kept across close() and open() runs on the open one.
		var path:String = __path("reopen");
		var connection:SQLiteConnection = new SQLiteConnection();
		connection.open(path, SQLiteMode.CREATE, false, 4096);
		connection.request("CREATE TABLE t (x INTEGER)");
		connection.request("BEGIN IMMEDIATE");

		var refused:Bool = false;

		try {
			connection.open(path, SQLiteMode.UPDATE, false, 4096);
		} catch (_:IllegalOperationError) {
			refused = true;
		}

		if (!Assert.isTrue(refused, "a second open() was taken, and the first connection left open")) {
			return;
		}

		Assert.raises(() -> connection.openAsync(path, SQLiteMode.UPDATE, false, 4096), IllegalOperationError);
		Assert.isTrue(connection.inTransaction, "the connection in use is not the first");
		connection.request("ROLLBACK");

		var count:SQLiteStatement = new SQLiteStatement();
		count.sqlConnection = connection;
		count.text = "SELECT COUNT(*) AS n FROM t";
		connection.close();

		// Closed: refused, not a dereference of the connection it does not have.
		Assert.raises(() -> count.execute(), IllegalOperationError);
		Assert.raises(() -> connection.begin(), IllegalOperationError);
		Assert.raises(() -> connection.request("SELECT 1"), IllegalOperationError);
		Assert.raises(function() {
			var id:Float = connection.lastInsertRowId;
		}, IllegalOperationError);

		connection.open(path, SQLiteMode.UPDATE, false, 4096);
		count.execute();
		Assert.equals(0, (Reflect.field(count.getResult().data[0], "n") : Int));

		// Nothing was left behind holding the write lock.
		var other:SQLiteConnection = new SQLiteConnection();
		other.open(path, SQLiteMode.UPDATE, false, 4096);
		other.request("BEGIN IMMEDIATE");
		other.request("ROLLBACK");
		other.close();
		connection.close();

		// Asynchronously the same, and a close is over once CLOSE arrives:
		// until then the old worker still holds its connection.
		var events:Array<String> = [];
		connection.addEventListener(SQLEvent.OPEN, _ -> events.push("open"));
		connection.addEventListener(SQLEvent.CLOSE, _ -> events.push("close"));
		connection.openAsync(path, SQLiteMode.UPDATE, false, 4096);
		Assert.raises(() -> connection.openAsync(path, SQLiteMode.UPDATE, false, 4096), IllegalOperationError);
		connection.close();
		Assert.raises(() -> connection.openAsync(path, SQLiteMode.UPDATE, false, 4096), IllegalOperationError);
		Assert.raises(() -> connection.begin(), IllegalOperationError);
		__pumpUntil(() -> events.indexOf("close") >= 0);
		connection.openAsync(path, SQLiteMode.UPDATE, false, 4096);
		connection.close();
		__pumpUntil(() -> events.length >= 4);
		Assert.same(["open", "close", "open", "close"], events);
	}

	public function testAWriteWaitsForAnotherConnectionsLockByDefault():Void {
		// SQLite's own busy_timeout is 0, and a connection opened with it would
		// fail a write while another connection was writing at once with
		// "database is locked", though the lock went a moment later.
		var path:String = __path("busy-default");
		var setup:SQLiteConnection = new SQLiteConnection();
		setup.open(path, SQLiteMode.CREATE, false, 4096);
		setup.request("CREATE TABLE t (x INTEGER)");
		setup.close();

		var holder:SQLiteConnection = new SQLiteConnection();
		holder.open(path, SQLiteMode.UPDATE, false, 4096);
		holder.request("BEGIN IMMEDIATE");
		holder.request("INSERT INTO t VALUES (1)");

		// Told not to wait: refused at once.
		var impatient:SQLiteConnection = new SQLiteConnection();
		impatient.open(path, SQLiteMode.UPDATE, false, 4096);
		impatient.lockWaitTimeout = 0;
		var refused:String = null;
		try {
			impatient.request("INSERT INTO t VALUES (2)");
		} catch (e:Dynamic) {
			refused = Std.string(e);
		}
		impatient.close();
		Assert.isTrue(refused != null && refused.indexOf("locked") >= 0, "a write with no wait was not refused as locked: " + refused);

		// The holder commits 300 ms from now, on another thread, while this
		// one waits on the lock.
		var waiter:SQLiteConnection = new SQLiteConnection();
		waiter.open(path, SQLiteMode.UPDATE, false, 4096);
		Assert.equals(SQLiteConnection.DEFAULT_LOCK_WAIT_TIMEOUT, waiter.lockWaitTimeout);
		var committed:sys.thread.Lock = new sys.thread.Lock();
		sys.thread.Thread.create(function() {
			crossbyte.sys.System.sleep(0.3);
			try {
				holder.request("COMMIT");
			} catch (_:Dynamic) {}
			committed.release();
		});

		var started:Float = haxe.Timer.stamp();
		var failure:String = null;
		try {
			waiter.request("INSERT INTO t VALUES (3)");
		} catch (e:Dynamic) {
			failure = Std.string(e);
		}
		var waited:Float = haxe.Timer.stamp() - started;
		Assert.isTrue(committed.wait(10.0), "the holder never committed");

		Assert.isNull(failure, "the write did not wait for the lock");
		Assert.isTrue(waited >= 0.1, "the write did not wait at all: " + waited + " s");
		Assert.equals(2, __count(waiter, "t"), "the rows written are not the holder's and the waiter's");
		waiter.close();
		holder.close();
	}

	public function testDeanalyzeRemovesTheStatisticsAndKeepsTheConnection():Void {
		// deanalyze() removes the statistics without closing and reopening the
		// connection, which would lose every table of an in-memory database,
		// keep a file's sqlite_stat1, and lose what the session held (a
		// transaction, an attached database, busy_timeout) on the way.
		var connection:SQLiteConnection = new SQLiteConnection();
		var events:Array<String> = [];

		for (type in [SQLEvent.OPEN, SQLEvent.CLOSE, SQLEvent.ANALYZE, SQLEvent.DEANALYZE]) {
			connection.addEventListener(type, e -> events.push(e.type));
		}

		connection.open(null, SQLiteMode.CREATE, false, 4096);
		connection.request("CREATE TABLE t (x INTEGER, y INTEGER)");
		connection.request("CREATE INDEX t_x ON t (x)");

		for (i in 0...50) {
			connection.request('INSERT INTO t VALUES ($i, $i)');
		}

		connection.attach("extra");
		connection.request("CREATE TABLE extra.u (z INTEGER)");
		connection.request("CREATE INDEX extra.u_z ON u (z)");
		connection.request("INSERT INTO extra.u VALUES (1)");
		connection.analyze();
		Assert.isTrue(__count(connection, "main.sqlite_stat1") > 0, "analyze() gathered nothing to remove");
		Assert.isTrue(__count(connection, "extra.sqlite_stat1") > 0, "analyze() gathered nothing to remove");

		connection.lockWaitTimeout = 1.234;
		connection.begin();
		connection.deanalyze();

		Assert.equals(0, __count(connection, "main.sqlite_stat1"));
		Assert.equals(0, __count(connection, "extra.sqlite_stat1"), "an attached database kept its statistics");
		Assert.equals(50, __count(connection, "t"), "the tables went with the statistics");
		Assert.equals(1.234, connection.lockWaitTimeout);
		Assert.isTrue(connection.inTransaction, "the open transaction was ended");
		Assert.same([SQLEvent.OPEN, SQLEvent.ANALYZE, SQLEvent.DEANALYZE], events);
		connection.rollback();
		connection.close();
	}

	public function testAnAsynchronousDeanalyzeReportsOnceItIsDone():Void {
		// DEANALYZE is dispatched once the work is done, not as the call
		// returns, and the work runs on the connection's own worker, not
		// reopening it from a thread with no runtime, where nothing on the
		// connection would answer again.
		var path:String = __path("deanalyze");
		var setup:SQLiteConnection = new SQLiteConnection();
		setup.open(path, SQLiteMode.CREATE, false, 4096);
		setup.request("CREATE TABLE t (x INTEGER)");
		setup.request("CREATE INDEX t_x ON t (x)");

		for (i in 0...50) {
			setup.request('INSERT INTO t VALUES ($i)');
		}

		setup.analyze();
		setup.close();

		var connection:SQLiteConnection = new SQLiteConnection();
		var events:Array<String> = [];

		for (type in [SQLEvent.OPEN, SQLEvent.DEANALYZE, SQLEvent.CLOSE]) {
			connection.addEventListener(type, e -> events.push(e.type));
		}

		connection.addEventListener(SQLErrorEvent.ERROR, e -> events.push("error: " + e.error.details()));
		connection.openAsync(path, SQLiteMode.UPDATE, false, 4096);
		connection.deanalyze();
		Assert.same([], events, "dispatched before the work was done");

		var count:SQLiteStatement = new SQLiteStatement();
		count.sqlConnection = connection;
		count.text = "SELECT COUNT(*) AS n FROM sqlite_stat1";
		var rows:Dynamic = null;
		count.addEventListener(SQLEvent.RESULT, _ -> rows = Reflect.field(count.getResult().data[0], "n"));
		count.execute();
		__pumpUntil(() -> rows != null || events.length > 2);
		connection.close();
		__pumpUntil(() -> events.indexOf(SQLEvent.CLOSE) >= 0);

		Assert.same([SQLEvent.OPEN, SQLEvent.DEANALYZE, SQLEvent.CLOSE], events);
		Assert.equals(0, rows);
	}

	/** The rows in `table`. **/
	private static function __count(connection:SQLiteConnection, table:String):Int {
		return Std.int(Reflect.field(connection.request("SELECT COUNT(*) AS n FROM " + table).next(), "n"));
	}

	public function testCancelStopsTheWorkAndKeepsTheConnection():Void {
		// cancel() interrupts the statement running rather than cancelling the
		// connection's worker, which would let the statement run on to its end
		// with nothing left to report it, drop the work queued behind it
		// without a word, send CANCEL at once, and leave close() never closing,
		// the connection and its file held for the life of the process.
		var path:String = __path("cancel");
		var connection:SQLiteConnection = new SQLiteConnection();
		var events:Array<String> = [];
		var errors:Map<String, SQLError> = new Map();

		for (type in [SQLEvent.OPEN, SQLEvent.BEGIN, SQLEvent.CANCEL, SQLEvent.CLOSE]) {
			connection.addEventListener(type, e -> events.push(e.type));
		}

		connection.addEventListener(SQLErrorEvent.ERROR, e -> events.push("error:" + e.error.operation));
		connection.openAsync(path, SQLiteMode.CREATE, false, 4096);

		var first:SQLiteStatement = __watched(connection, "first", "SELECT 1 AS one", events, errors);
		// Hours of work, which only an interrupt ends.
		var long:SQLiteStatement = __watched(connection, "long",
			"WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000000000) SELECT COUNT(*) AS c FROM n", events, errors);
		var queued:SQLiteStatement = __watched(connection, "queued", "SELECT 2 AS two", events, errors);
		first.execute();
		long.execute();
		queued.execute();
		connection.begin();

		// The worker takes up the long statement as soon as the first is done.
		__pumpUntil(() -> events.indexOf("first") >= 0);
		__pumpUntil(() -> false, 0.2);

		var asked:Float = haxe.Timer.stamp();
		connection.cancel();
		__pumpUntil(() -> events.indexOf(SQLEvent.CANCEL) >= 0);
		var took:Float = haxe.Timer.stamp() - asked;

		Assert.same([SQLEvent.OPEN, "first", "long:error", "queued:error", "error:" + SQLEvent.BEGIN, SQLEvent.CANCEL], events);
		Assert.isTrue(took < 5, 'the cancel took $took s');
		Assert.isTrue(errors.exists("long") && errors.get("long").details().indexOf("interrupt") >= 0,
			"the running statement was not interrupted: " + (errors.exists("long") ? errors.get("long").details() : "no error"));
		Assert.isTrue(errors.exists("queued") && errors.get("queued").details().indexOf("Cancelled") >= 0,
			"the queued statement was not dropped: " + (errors.exists("queued") ? errors.get("queued").details() : "no error"));
		Assert.isFalse(long.executing);
		Assert.isFalse(queued.executing);

		// Still open, and answering.
		var after:SQLiteStatement = __watched(connection, "after", "SELECT 3 AS three", events, errors);
		after.execute();
		__pumpUntil(() -> events.indexOf("after") >= 0 || events.indexOf("after:error") >= 0);
		Assert.isTrue(events.indexOf("after") >= 0, "the connection did not answer after cancel()");

		connection.close();
		__pumpUntil(() -> events.indexOf(SQLEvent.CLOSE) >= 0);
		Assert.isTrue(events.indexOf(SQLEvent.CLOSE) >= 0, "close() never closed");

		// Nothing holds the file.
		var other:SQLiteConnection = new SQLiteConnection();
		other.open(path, SQLiteMode.UPDATE, false, 4096);
		other.request("BEGIN IMMEDIATE");
		other.request("ROLLBACK");
		other.close();
	}

	public function testCancelInterruptsAStatementRunningOnAnotherThread():Void {
		// A synchronous connection queues nothing, so cancel() has only the
		// statement running (on whichever thread called it) to stop.
		var connection:SQLiteConnection = new SQLiteConnection();
		connection.open(null, SQLiteMode.CREATE, false, 4096);
		var cancels:Int = 0;
		connection.addEventListener(SQLEvent.CANCEL, _ -> cancels++);
		var failure:String = null;
		var done:sys.thread.Lock = new sys.thread.Lock();

		sys.thread.Thread.create(function() {
			try {
				connection.request("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000000000) SELECT COUNT(*) AS c FROM n");
			} catch (e:Dynamic) {
				failure = Std.string(e);
			}

			done.release();
		});

		// Long enough for the statement to be stepping.
		crossbyte.sys.System.sleep(0.3);
		connection.cancel();
		var stopped:Bool = done.wait(10.0);

		if (!Assert.isTrue(stopped, "the statement was not interrupted")) {
			// Still running on the other thread: nothing more is safe to ask.
			return;
		}

		Assert.isTrue(failure != null && failure.indexOf("interrupt") >= 0, "it failed with " + failure);
		Assert.equals(1, cancels);

		// And the connection still answers.
		Assert.equals(1, __count(connection, "(SELECT 1)"));
		connection.close();
	}

	/** A statement whose result or failure is pushed to `events` as `name` or `name:error`. **/
	private static function __watched(connection:SQLiteConnection, name:String, sql:String, events:Array<String>, errors:Map<String, SQLError>):SQLiteStatement {
		var statement:SQLiteStatement = new SQLiteStatement();
		statement.sqlConnection = connection;
		statement.text = sql;
		statement.addEventListener(SQLEvent.RESULT, _ -> events.push(name));
		statement.addEventListener(SQLErrorEvent.ERROR, function(e:SQLErrorEvent) {
			errors.set(name, e.error);
			events.push(name + ":error");
		});
		return statement;
	}

	public function testAReadConnectionCannotWrite():Void {
		// SQLiteMode.READ opens read-only, as AIR's READ is, rather than
		// checking that the file exists and opening it read-write, where an
		// INSERT through it would succeed.
		var path:String = __path("read");
		var setup:SQLiteConnection = new SQLiteConnection();
		setup.open(path, SQLiteMode.CREATE, false, 4096);
		setup.request("CREATE TABLE t (x INTEGER)");
		setup.request("INSERT INTO t VALUES (1)");
		setup.close();

		var reader:SQLiteConnection = new SQLiteConnection();
		reader.open(path, SQLiteMode.READ, false, 4096);
		Assert.equals(1, __count(reader, "t"));
		Assert.raises(() -> reader.request("INSERT INTO t VALUES (2)"), SQLError);
		Assert.raises(() -> reader.request("CREATE TABLE u (y INTEGER)"), SQLError);
		reader.close();

		// Asynchronously the same.
		var events:Array<String> = [];
		var asynchronous:SQLiteConnection = new SQLiteConnection();
		asynchronous.addEventListener(SQLEvent.OPEN, _ -> events.push("open"));
		asynchronous.addEventListener(SQLEvent.CLOSE, _ -> events.push("close"));
		asynchronous.openAsync(path, SQLiteMode.READ, false, 4096);
		var insert:SQLiteStatement = __watched(asynchronous, "insert", "INSERT INTO t VALUES (3)", events, new Map());
		insert.execute();
		asynchronous.close();
		__pumpUntil(() -> events.indexOf("close") >= 0);
		Assert.same(["open", "insert:error", "close"], events);

		var check:SQLiteConnection = new SQLiteConnection();
		check.open(path, SQLiteMode.UPDATE, false, 4096);
		Assert.equals(1, __count(check, "t"), "a READ connection wrote");
		check.close();
	}

	public function testAutoCompactShrinksTheFileAsRowsGo():Void {
		// autoCompact is SQLite's FULL, as AIR's autoCompact gives the space
		// back at each commit, not INCREMENTAL, which gives nothing back until
		// PRAGMA incremental_vacuum runs: with nothing running it, after 200
		// rows of 8 KiB were deleted the file would stay 1.6 MB, its pages free.
		var path:String = __path("compact");
		var connection:SQLiteConnection = new SQLiteConnection();
		connection.open(path, SQLiteMode.CREATE, true, 4096);
		Assert.isTrue(connection.autoCompact);
		connection.request("CREATE TABLE blobs (b BLOB)");
		connection.begin();

		for (i in 0...200) {
			connection.request("INSERT INTO blobs VALUES (zeroblob(8192))");
		}

		connection.commit();
		var full:Float = FileSystem.stat(path).size;
		connection.request("DELETE FROM blobs");
		var after:Float = FileSystem.stat(path).size;
		Assert.isTrue(after < full / 4, 'the file stayed $after bytes of $full');
		Assert.equals(0.0, connection.stats().freeListCount);
		connection.close();

		// A database that gives nothing back by itself does not say it does,
		// an incremental one included.
		var incremental:String = __path("incremental");
		var plain:SQLiteConnection = new SQLiteConnection();
		plain.open(incremental, SQLiteMode.CREATE, false, 4096);
		Assert.isFalse(plain.autoCompact);
		plain.request("PRAGMA auto_vacuum = 2");
		plain.request("VACUUM");
		Assert.isFalse(plain.autoCompact, "an incremental database reported compacting by itself");
		plain.close();
	}

	public function testAForeignKeyViolationReportsItsWholeRowId():Void {
		// The rowid is read whole, not parsed into an Int: a violation at rowid
		// 3,000,000,000 would be reported at 2147483647, the row a repair script
		// would then touch.
		var connection:SQLiteConnection = new SQLiteConnection();
		connection.open(null, SQLiteMode.CREATE, false, 4096);
		connection.request("CREATE TABLE parent (id INTEGER PRIMARY KEY)");
		connection.request("CREATE TABLE child (pid INTEGER REFERENCES parent(id))");
		connection.request("INSERT INTO child (rowid, pid) VALUES (3000000000, 7)");

		var violations = connection.foreignKeyCheck();
		Assert.equals(1, violations.length);
		if (violations.length == 1) {
			Assert.equals(3000000000.0, violations[0].rowid);
			Assert.equals("child", violations[0].table);
			Assert.equals("parent", violations[0].parent);
		}

		// A WITHOUT ROWID table has none to report.
		connection.request("CREATE TABLE keyed (k TEXT PRIMARY KEY, pid INTEGER REFERENCES parent(id)) WITHOUT ROWID");
		connection.request("INSERT INTO keyed VALUES ('a', 9)");
		var keyed = [for (v in connection.foreignKeyCheck()) if (v.table == "keyed") v];
		Assert.equals(1, keyed.length);
		if (keyed.length == 1) {
			Assert.isNull(keyed[0].rowid);
		}
		connection.close();
	}

	public function testWorkQueuedBehindAFailedOpenIsToldItWillNotRun():Void {
		// An asynchronous open that fails leaves nothing for the work queued
		// behind it to run on: each is refused, rather than run against no
		// connection, and the connection can be opened again.
		var missing:String = Path.join([Sys.getCwd(), "export", "sqlite-native-absent-" + Std.random(0x7FFFFFFF), "db.sqlite"]);
		var connection:SQLiteConnection = new SQLiteConnection();
		var events:Array<String> = [];
		connection.addEventListener(SQLEvent.OPEN, _ -> events.push("open"));
		connection.addEventListener(SQLErrorEvent.ERROR, e -> events.push("error:" + e.error.operation));
		connection.openAsync(missing, SQLiteMode.CREATE, false, 4096);
		var queued:SQLiteStatement = __watched(connection, "queued", "SELECT 1", events, new Map());
		queued.execute();
		connection.begin();

		__pumpUntil(() -> events.length >= 3);
		Assert.same(["error:" + SQLEvent.OPEN, "queued:error", "error:" + SQLEvent.BEGIN], events);
		Assert.isFalse(queued.executing);

		// Closed by the failure: it opens again.
		connection.openAsync(null, SQLiteMode.CREATE, false, 4096);
		__pumpUntil(() -> events.indexOf("open") >= 0);
		Assert.isTrue(events.indexOf("open") >= 0, "the connection could not be opened again");
		connection.close();
		__pumpUntil(() -> false, 0.2);
	}

	/**
		Work asked for once a failed asynchronous open has stopped the worker,
		before the failure is heard of here, is refused as work queued in time
		is: by its error event, after the open's. It threw instead, so a call
		made just after a failed open threw or was refused by event as one
		thread or the other came first (macOS's worker, quicker, made
		`begin()` throw).
	**/
	public function testWorkAskedForOnceAFailedOpenStoppedTheWorkerIsRefusedByEvent():Void {
		var missing:String = Path.join([Sys.getCwd(), "export", "sqlite-native-absent-" + Std.random(0x7FFFFFFF), "db.sqlite"]);
		var connection:SQLiteConnection = new SQLiteConnection();
		var events:Array<String> = [];
		connection.addEventListener(SQLEvent.OPEN, _ -> events.push("open"));
		connection.addEventListener(SQLErrorEvent.ERROR, e -> events.push("error:" + e.error.operation));
		connection.openAsync(missing, SQLiteMode.CREATE, false, 4096);

		// Nothing pumped meanwhile, so the failure is not yet heard of here.
		var deadline:Float = haxe.Timer.stamp() + 10;
		while (!@:privateAccess connection.__sqlQueue.gone && haxe.Timer.stamp() < deadline) {
			crossbyte.sys.System.sleep(0.01);
		}
		Assert.isTrue(@:privateAccess connection.__sqlQueue.gone, "the worker did not stop");

		var queued:SQLiteStatement = __watched(connection, "queued", "SELECT 1", events, new Map());
		var thrown:Dynamic = null;
		try {
			queued.execute();
			connection.begin();
		} catch (e:Dynamic) {
			thrown = e;
		}
		Assert.isNull(thrown, "work asked for after the worker stopped threw rather than being refused by event");

		__pumpUntil(() -> events.length >= 3);
		Assert.same(["error:" + SQLEvent.OPEN, "queued:error", "error:" + SQLEvent.BEGIN], events);
		Assert.isFalse(queued.executing);

		connection.openAsync(null, SQLiteMode.CREATE, false, 4096);
		__pumpUntil(() -> events.indexOf("open") >= 0);
		Assert.isTrue(events.indexOf("open") >= 0, "the connection could not be opened again");
		connection.close();
		__pumpUntil(() -> false, 0.2);
	}

	public function testAPagedStatementKeepsItsRowsWhenAnotherRunsBetweenPages():Void {
		// hxcpp's glue keeps one live result per connection and finalizes it
		// as the next request starts. A statement read a page at a time while
		// others run on the same connection (a cursor whose rows are each written
		// elsewhere) must not stop after its first page, with the rest reported
		// as an empty page, complete.
		var connection:SQLiteConnection = new SQLiteConnection();
		connection.open(null, SQLiteMode.CREATE, false, 4096);
		connection.request("CREATE TABLE t AS WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100) SELECT i FROM n");
		connection.request("CREATE TABLE copied (i INTEGER)");

		var reader:SQLiteStatement = new SQLiteStatement();
		reader.sqlConnection = connection;
		reader.text = "SELECT i FROM t ORDER BY i";
		reader.execute(10);
		var read:Int = 0;

		while (true) {
			var page = reader.getResult();

			if (page != null) {
				for (row in page.data) {
					connection.request("INSERT INTO copied VALUES (" + Reflect.field(row, "i") + ")");
					read++;
				}
			}

			if (!reader.executing) {
				break;
			}

			reader.next(10);
		}

		Assert.equals(100, read, "the paged statement lost its rows to the statements run between its pages");
		Assert.equals(100, __count(connection, "copied"));
		connection.close();

		// And on the worker, where another statement queued between two
		// pages of the first runs between them.
		var asynchronous:SQLiteConnection = new SQLiteConnection();
		asynchronous.openAsync(null, SQLiteMode.CREATE, false, 4096);
		var setup:SQLiteStatement = new SQLiteStatement();
		setup.sqlConnection = asynchronous;
		setup.text = "CREATE TABLE t AS WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100) SELECT i FROM n";
		setup.execute();
		var paged:SQLiteStatement = new SQLiteStatement();
		paged.sqlConnection = asynchronous;
		paged.text = "SELECT i FROM t ORDER BY i";
		var other:SQLiteStatement = new SQLiteStatement();
		other.sqlConnection = asynchronous;
		other.text = "SELECT COUNT(*) AS n FROM t";
		var pagedRows:Int = 0;
		var done:Bool = false;
		paged.addEventListener(SQLEvent.RESULT, function(_) {
			var page = paged.getResult();
			pagedRows += page == null ? 0 : page.data.length;

			if (paged.executing) {
				other.execute();
				paged.next(10);
			} else {
				done = true;
			}
		});
		paged.execute(10);
		__pumpUntil(() -> done);
		asynchronous.close();
		__pumpUntil(() -> false, 0.2);
		Assert.equals(100, pagedRows, "the paged statement lost its rows to the one queued between its pages");
	}

	public function testWhatSQLiteRefusesIsAnSQLError():Void {
		// Against the engine itself: what hxcpp's glue throws is a String,
		// which arrives as an SQLError and is dispatched, not escaping as itself.
		var connection:SQLiteConnection = new SQLiteConnection();
		connection.open(null, SQLiteMode.CREATE, false, 4096);
		var heard:Array<SQLError> = [];
		connection.addEventListener(SQLErrorEvent.ERROR, event -> heard.push(event.error));
		connection.begin();

		var thrown:Dynamic = null;

		try {
			connection.begin();
		} catch (e:Dynamic) {
			thrown = e;
		}

		Assert.equals(1, heard.length);
		if (heard.length == 1) {
			Assert.equals(heard[0], thrown);
			Assert.equals(SQLEvent.BEGIN, heard[0].operation);
			Assert.isTrue(heard[0].details().indexOf("within a transaction") >= 0, heard[0].details());
		}

		connection.rollback();

		var refused:Dynamic = null;

		try {
			connection.request("SELECT * FROM nowhere");
		} catch (e:Dynamic) {
			refused = e;
		}

		Assert.isTrue(Std.isOfType(refused, SQLError), "request() threw " + Std.string(refused));

		var statement:SQLiteStatement = new SQLiteStatement();
		statement.sqlConnection = connection;
		statement.text = "SELECT * FROM nowhere";
		var failed:SQLError = null;
		statement.addEventListener(SQLErrorEvent.ERROR, event -> failed = event.error);
		Assert.raises(() -> statement.execute(), SQLError);
		Require.notNull(failed);
		Assert.isTrue(failed.details().indexOf("no such table") >= 0, failed.details());

		connection.close();
		// Closed already: a second close does nothing, as on the other drivers.
		connection.close();
	}

	public function testTheCallingThreadsReadsDoNotRaceTheWorker():Void {
		// On an asynchronous connection request(), and the properties that ask
		// SQLite, run on the worker, not on the calling thread while the worker
		// runs statements on the same connection: hxcpp's glue keeps one live
		// result per connection, finalized as the next request starts, so a read
		// on the calling thread would step and finalize the statement the worker
		// was reading.
		var connection:SQLiteConnection = new SQLiteConnection();
		var opened:Bool = false;
		var closed:Bool = false;
		connection.addEventListener(SQLEvent.OPEN, _ -> opened = true);
		connection.addEventListener(SQLEvent.CLOSE, _ -> closed = true);
		connection.openAsync(null, SQLiteMode.CREATE, false, 4096);
		// The open first, so what races below is the worker's statements.
		__pumpUntil(() -> opened);

		var setup:SQLiteStatement = new SQLiteStatement();
		setup.sqlConnection = connection;
		setup.text = "CREATE TABLE t AS WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20000) SELECT i FROM n";
		var made:Bool = false;
		setup.addEventListener(SQLEvent.RESULT, _ -> made = true);
		setup.execute();
		__pumpUntil(() -> made);

		var short:Array<Int> = [];
		var wrong:Array<String> = [];
		var failures:Array<String> = [];

		for (round in 0...20) {
			var select:SQLiteStatement = new SQLiteStatement();
			select.sqlConnection = connection;
			select.text = "SELECT i FROM t";
			var rows:Int = -1;
			var failed:Bool = false;
			select.addEventListener(SQLEvent.RESULT, _ -> rows = select.getResult().data.length);
			select.addEventListener(SQLErrorEvent.ERROR, function(e:SQLErrorEvent) {
				failed = true;
				failures.push("select: " + e.error.details());
			});
			select.execute();

			// Asked while the worker reads its 20000 rows.
			for (k in 0...20) {
				try {
					var count:Dynamic = Reflect.field(connection.request("SELECT COUNT(*) AS n FROM t").next(), "n");

					if (count != 20000) {
						wrong.push("count " + count);
					}

					if (connection.foreignKeys) {
						wrong.push("foreign keys on");
					}
				} catch (e:Dynamic) {
					failures.push("calling thread: " + Std.string(e));
				}
			}

			__pumpUntil(() -> rows >= 0 || failed);

			if (rows != 20000) {
				short.push(rows);
			}
		}

		connection.close();
		__pumpUntil(() -> closed);
		Assert.same([], short, "a statement on the worker lost rows to the calling thread's reads");
		Assert.same([], wrong);
		Assert.same([], failures);
	}

	public function testACallOnAnAsynchronousConnectionAnswersInTurn():Void {
		// What answers at once is run by the worker behind the work queued
		// before it, not on the calling thread at once, on the connection as the
		// worker has it then: right after openAsync() there would be none ("not
		// open"), and a statement queued just before would not have run.
		var path:String = __path("in-turn");
		var connection:SQLiteConnection = new SQLiteConnection();
		var events:Array<String> = [];
		connection.addEventListener(SQLEvent.OPEN, _ -> events.push("open"));
		connection.addEventListener(SQLEvent.CLOSE, _ -> events.push("close"));
		connection.openAsync(path, SQLiteMode.CREATE, false, 4096);

		// Before the worker has opened anything: these wait for the open.
		connection.foreignKeys = true;
		Assert.isTrue(connection.foreignKeys);
		connection.request("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)");

		var insert:SQLiteStatement = new SQLiteStatement();
		insert.sqlConnection = connection;
		insert.text = "INSERT INTO t (id, v) VALUES (3000000000, 'a')";
		insert.execute();
		// The insert queued just before has run when these answer.
		Assert.equals(3000000000.0, connection.lastInsertRowId);
		Assert.equals(1.0, connection.totalChanges);
		Assert.same(["t"], connection.tableList());
		Assert.equals(1, __count(connection, "t"));

		Assert.isFalse(connection.inTransaction);
		connection.begin();
		Assert.isTrue(connection.inTransaction, "the BEGIN queued before it had not run");
		connection.rollback();
		Assert.isFalse(connection.inTransaction);

		// connected answers from the events, and asks nothing.
		Assert.isFalse(connection.connected, "connected before OPEN was dispatched");
		__pumpUntil(() -> events.indexOf("open") >= 0);
		Assert.isTrue(connection.connected);
		connection.close();
		Assert.isFalse(connection.connected);
		Assert.raises(() -> connection.request("SELECT 1"), IllegalOperationError);
		__pumpUntil(() -> events.indexOf("close") >= 0);
		Assert.same(["open", "close"], events);
	}

	public function testACallTheWorkerDoesNotReachInTimeIsWithdrawn():Void {
		// Every wait ends: a call waits for its turn for queueTimeout, and one
		// not started by then is withdrawn and never runs.
		var connection:SQLiteConnection = new SQLiteConnection();
		var events:Array<String> = [];
		connection.addEventListener(SQLEvent.CANCEL, _ -> events.push("cancel"));
		connection.addEventListener(SQLEvent.CLOSE, _ -> events.push("close"));
		connection.openAsync(null, SQLiteMode.CREATE, false, 4096);
		connection.request("CREATE TABLE t (x INTEGER)");
		connection.queueTimeout = 0.3;

		// Hours of work, which only an interrupt ends.
		var long:SQLiteStatement = __watched(connection, "long",
			"WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000000000) SELECT COUNT(*) AS c FROM n", events, new Map());
		long.execute();

		var asked:Float = haxe.Timer.stamp();
		var refused:SQLError = null;

		try {
			connection.request("INSERT INTO t VALUES (1)");
		} catch (e:SQLError) {
			refused = e;
		}

		var took:Float = haxe.Timer.stamp() - asked;
		Require.notNull(refused);
		Assert.isTrue(took >= 0.25 && took < 5, 'the call waited $took s');
		Assert.isTrue(refused.details().indexOf("Timed out") >= 0, refused.details());

		connection.cancel();
		__pumpUntil(() -> events.indexOf("cancel") >= 0);
		connection.queueTimeout = 10;
		Assert.equals(0, __count(connection, "t"), "the withdrawn call ran after all");

		// 0 waits without limit; a negative is refused.
		connection.queueTimeout = 0;
		Assert.equals(1, __count(connection, "(SELECT 1)"));
		Assert.raises(() -> connection.queueTimeout = -1, crossbyte.errors.ArgumentError);
		Assert.raises(() -> connection.queueTimeout = Math.NaN, crossbyte.errors.ArgumentError);
		connection.close();
		__pumpUntil(() -> events.indexOf("close") >= 0);

		// A call queued behind an open that fails is told so at once, as a
		// call on a closed connection is.
		var missing:String = Path.join([Sys.getCwd(), "export", "sqlite-native-absent-" + Std.random(0x7FFFFFFF), "db.sqlite"]);
		var failed:SQLiteConnection = new SQLiteConnection();
		failed.addEventListener(SQLErrorEvent.ERROR, _ -> {});
		failed.openAsync(missing, SQLiteMode.CREATE, false, 4096);
		asked = haxe.Timer.stamp();
		Assert.raises(() -> failed.request("SELECT 1"), IllegalOperationError);
		Assert.isTrue(haxe.Timer.stamp() - asked < 5);
		__pumpUntil(() -> false, 0.2);
	}

	public function testCancellingAStatementStopsItsWorkAndNothingElse():Void {
		// SQLiteStatement.cancel() cancels the statement's work, not only its
		// own fields: an INSERT cancelled before its turn does not insert, and
		// a statement already running is interrupted rather than running on to
		// its end, holding up everything queued behind it.
		var connection:SQLiteConnection = new SQLiteConnection();
		var events:Array<String> = [];
		var errors:Map<String, SQLError> = new Map();
		connection.addEventListener(SQLEvent.CANCEL, _ -> events.push("connection:cancel"));
		connection.addEventListener(SQLErrorEvent.ERROR, e -> events.push("connection:error"));
		connection.addEventListener(SQLEvent.CLOSE, _ -> events.push("close"));
		connection.openAsync(null, SQLiteMode.CREATE, false, 4096);
		connection.request("CREATE TABLE t (x INTEGER)");

		// Running: interrupted, and the statement queued behind it runs.
		var hours:String = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000000000) SELECT COUNT(*) AS c FROM n";
		var long:SQLiteStatement = __watched(connection, "long", hours, events, errors);
		var after:SQLiteStatement = __watched(connection, "after", "SELECT 1 AS one", events, errors);
		long.execute();
		after.execute();
		__pumpUntil(() -> false, 0.3);
		var asked:Float = haxe.Timer.stamp();
		long.cancel();
		Assert.isFalse(long.executing);
		__pumpUntil(() -> events.indexOf("after") >= 0, 5.0);
		Assert.isTrue(haxe.Timer.stamp() - asked < 5, "the cancelled statement kept the worker");
		Assert.same(["after"], events, "the cancelled statement was heard from, or the connection was cancelled");

		// Queued: dropped, never run; the statement running is not touched.
		events.resize(0);
		var blocker:SQLiteStatement = __watched(connection, "blocker", hours, events, errors);
		var insert:SQLiteStatement = __watched(connection, "insert", "INSERT INTO t VALUES (1)", events, errors);
		blocker.execute();
		insert.execute();
		__pumpUntil(() -> false, 0.3);
		insert.cancel();
		Assert.isFalse(insert.executing);
		__pumpUntil(() -> false, 0.3);
		Assert.isTrue(blocker.executing, "cancelling another statement stopped this one");
		Assert.same([], events);
		blocker.cancel();
		var count:SQLiteStatement = __watched(connection, "count", "SELECT COUNT(*) AS n FROM t", events, errors);
		var rows:Dynamic = null;
		count.addEventListener(SQLEvent.RESULT, _ -> rows = Reflect.field(count.getResult().data[0], "n"));
		count.execute();
		__pumpUntil(() -> rows != null, 5.0);
		Assert.equals(0, rows, "the cancelled INSERT ran");
		Assert.same(["count"], events);

		// Whatever a cancel left running, the connection still closes.
		connection.cancel();
		connection.close();
		__pumpUntil(() -> events.indexOf("close") >= 0);
	}

	public function testACancelLandingAsTheStatementStartsStillStopsIt():Void {
		// SQLite clears an interrupt as a statement starts when no other is
		// running, so a cancel() landing while the worker prepares the statement
		// (execute() then cancel() on an idle connection) must not be lost,
		// leaving the statement to run its hours. Swept across the window.
		var connection:SQLiteConnection = new SQLiteConnection();
		var closed:Bool = false;
		connection.addEventListener(SQLEvent.CLOSE, _ -> closed = true);
		connection.openAsync(null, SQLiteMode.CREATE, false, 4096);
		connection.request("SELECT 1");
		var hours:String = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000000000) SELECT COUNT(*) AS c FROM n";
		var stuck:Int = -1;

		for (round in 0...150) {
			var long:SQLiteStatement = new SQLiteStatement();
			long.sqlConnection = connection;
			long.text = hours;
			long.execute();
			// 0 to 150 microseconds, round by round.
			var until:Float = haxe.Timer.stamp() + round * 0.000001;

			while (haxe.Timer.stamp() < until) {}

			long.cancel();

			var quick:SQLiteStatement = new SQLiteStatement();
			quick.sqlConnection = connection;
			quick.text = "SELECT 1 AS one";
			var answered:Bool = false;
			quick.addEventListener(SQLEvent.RESULT, _ -> answered = true);
			quick.execute();
			__pumpUntil(() -> answered, 5.0);

			if (!answered) {
				stuck = round;
				break;
			}
		}

		Assert.equals(-1, stuck, 'the cancel of round $stuck was lost, and the statement ran on');
		// Whatever is still running, end it.
		connection.cancel();
		connection.close();
		__pumpUntil(() -> closed);
	}

	public function testAConnectionsCancelLandingAsAStatementStartsStillStopsIt():Void {
		// The same window for the connection's own cancel(): its interrupt,
		// landing while the worker prepares the statement, must not be cleared
		// as the statement starts, leaving it to run its hours.
		var connection:SQLiteConnection = new SQLiteConnection();
		var cancels:Int = 0;
		var closed:Bool = false;
		connection.addEventListener(SQLEvent.CANCEL, _ -> cancels++);
		connection.addEventListener(SQLEvent.CLOSE, _ -> closed = true);
		connection.addEventListener(SQLErrorEvent.ERROR, _ -> {});
		connection.openAsync(null, SQLiteMode.CREATE, false, 4096);
		connection.request("SELECT 1");
		var hours:String = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000000000) SELECT COUNT(*) AS c FROM n";
		var stuck:Int = -1;

		for (round in 0...150) {
			var long:SQLiteStatement = new SQLiteStatement();
			long.sqlConnection = connection;
			long.text = hours;
			long.addEventListener(SQLErrorEvent.ERROR, _ -> {});
			long.execute();
			var until:Float = haxe.Timer.stamp() + round * 0.000001;

			while (haxe.Timer.stamp() < until) {}

			connection.cancel();
			var expected:Int = round + 1;
			__pumpUntil(() -> cancels >= expected, 5.0);

			if (cancels < expected) {
				stuck = round;
				break;
			}
		}

		Assert.equals(-1, stuck, 'the cancel of round $stuck was lost, and the statement ran on');
		connection.cancel();
		connection.close();
		__pumpUntil(() -> closed);
	}

	public function testCancellingAPagedStatementEndsItsRead():Void {
		// A statement read a page at a time keeps SQLite's read open until its
		// last row, and a writer elsewhere cannot commit past it. cancel() lets
		// it go on the worker too, not only on the calling thread: kept live
		// there, the read would hold, and the next statement there would read
		// every row it had left first.
		var path:String = __path("paged-cancel");
		var setup:SQLiteConnection = new SQLiteConnection();
		setup.open(path, SQLiteMode.CREATE, false, 4096);
		setup.request("CREATE TABLE t AS WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000) SELECT i FROM n");
		setup.close();

		var connection:SQLiteConnection = new SQLiteConnection();
		var closed:Bool = false;
		connection.addEventListener(SQLEvent.CLOSE, _ -> closed = true);
		connection.openAsync(path, SQLiteMode.UPDATE, false, 4096);
		var paged:SQLiteStatement = new SQLiteStatement();
		paged.sqlConnection = connection;
		paged.text = "SELECT i FROM t";
		var heard:Int = 0;
		paged.addEventListener(SQLEvent.RESULT, _ -> heard++);
		paged.addEventListener(SQLErrorEvent.ERROR, _ -> heard++);
		paged.execute(10);
		__pumpUntil(() -> heard > 0);
		Assert.equals(1, heard);
		Assert.isTrue(paged.executing);
		// Asked for and not yet read: dropped with the rest.
		paged.next(10);
		paged.cancel();
		Assert.isFalse(paged.executing);
		// A call runs behind the cancel, so its effect is in place when it
		// answers. inTransaction asks SQLite without a statement of its own.
		Assert.isFalse(connection.inTransaction);

		var writer:SQLiteConnection = new SQLiteConnection();
		writer.open(path, SQLiteMode.UPDATE, false, 4096);
		var wrote:Bool = false;
		var refusal:String = null;

		try {
			writer.request("BEGIN EXCLUSIVE");
			writer.request("INSERT INTO t VALUES (0)");
			writer.request("COMMIT");
			wrote = true;
		} catch (e:Dynamic) {
			refusal = Std.string(e);
		}

		writer.close();
		Assert.isTrue(wrote, "the cancelled statement still held its read: " + refusal);
		__pumpUntil(() -> false, 0.2);
		Assert.equals(1, heard, "a page of the cancelled statement was dispatched");
		connection.close();
		__pumpUntil(() -> closed);
	}

	public function testACancelLandingAsARequestStartsOnAnotherThreadStillStopsIt():Void {
		// On a synchronous connection a statement runs on the thread that asks
		// for it, and another thread's cancel() interrupts it. SQLite clears an
		// interrupt that lands as a statement starts, while no other is
		// running, so a cancel() landing while the request is being prepared
		// (up to about 12 microseconds after request() is called, here) must
		// not be lost: an aggregate would run its hours, a SELECT read row by row
		// give every row, and a statement's own cancel() be lost the same way.
		// Each is swept across the start, with work that never ends unless it is
		// stopped.
		var connection:SQLiteConnection = new SQLiteConnection();
		connection.open(null, SQLiteMode.CREATE, false, 4096);
		var hours:String = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000000000) SELECT COUNT(*) AS c FROM n";
		// Rows for ever, each a few steps of SQLite's.
		var endless:String = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT i FROM n";

		// Stopped within a thousand steps, by the progress handler.
		var lost:Array<String> = __sweepCancels(connection, () -> connection.request(hours), null, connection.cancel);
		Assert.same([], lost.slice(0, 3), '${lost.length} cancels of an aggregate were lost: ' + lost.join(" | "));

		// Its first step over before that: it fails at its next.
		lost = __sweepCancels(connection, function() {
			var rows:sys.db.ResultSet = connection.request(endless);

			while (rows.hasNext()) {
				rows.next();
			}
		}, null, connection.cancel);
		Assert.same([], lost.slice(0, 3), '${lost.length} cancels of a SELECT read row by row were lost: ' + lost.join(" | "));

		// A statement's own cancel(), once the statement says it is running.
		var statement:SQLiteStatement = new SQLiteStatement();
		statement.sqlConnection = connection;
		statement.text = hours;
		lost = __sweepCancels(connection, () -> statement.execute(), () -> @:privateAccess statement.__running, statement.cancel);
		Assert.same([], lost.slice(0, 3), '${lost.length} cancels of a running statement were lost: ' + lost.join(" | "));

		Assert.equals(1, __count(connection, "(SELECT 1)"));
		connection.close();
	}

	/**
		Runs `ask` on another thread 150 times and calls `cancel` a little
		later each time (up to about ten microseconds after the other thread
		has started its work: once `started` says so, or, without it, once its
		request has read the count of cancels and gone on, which it shows by
		numbering its run), and answers the rounds in which the work was not
		interrupted: the first three.

		The work never ends by itself, so a cancel that comes late still has
		it to stop; and one that comes before the work has read the count is
		not that work's to stop, so the sweep waits for it to have done so.
		Going by the time instead, both would read as lost cancels under load:
		a thread descheduled between saying it was asking and asking, and a
		cancel late enough to find the work done.
	**/
	private static function __sweepCancels(connection:SQLiteConnection, ask:Void->Void, started:Null<Void->Bool>, cancel:Void->Void):Array<String> {
		var lost:Array<String> = [];
		var native = @:privateAccess connection.__native;

		for (round in 0...150) {
			var done:sys.thread.Lock = new sys.thread.Lock();
			var failure:String = null;
			var run:Int = @:privateAccess native.__syncRun;
			var going:Void->Bool = started != null ? started : () -> @:privateAccess native.__syncRun != run;

			sys.thread.Thread.create(function() {
				try {
					ask();
				} catch (e:Dynamic) {
					failure = Std.string(e);
				}

				done.release();
			});

			// Spun for, not waited on: a thread woken from a wait can be run at
			// once in place of the one that woke it, and cancel before that
			// one has asked for anything.
			var limit:Float = haxe.Timer.stamp() + 5;

			while (!going() && haxe.Timer.stamp() < limit) {
				#if cpp
				cpp.vm.Gc.safePoint();
				#end
			}

			// A few nanoseconds each.
			var delay:Int = (round % 50) * 100;

			for (i in 0...delay) {
				#if cpp
				cpp.vm.Gc.safePoint();
				#end
			}

			cancel();

			if (!done.wait(5.0)) {
				// Running now, so this one lands.
				connection.cancel();
				done.wait(10.0);
				lost.push('round $round ran on');
			} else if (failure == null || failure.indexOf("interrupt") < 0) {
				lost.push('round $round ended with $failure');
			}

			if (lost.length >= 3) {
				// Enough to say so; each costs seconds.
				break;
			}
		}

		return lost;
	}

	public function testCancellingAStatementRunningOnAnotherThreadInterruptsIt():Void {
		// On a synchronous connection a statement runs on the thread that
		// executes it, so another thread is what cancels it.
		var connection:SQLiteConnection = new SQLiteConnection();
		connection.open(null, SQLiteMode.CREATE, false, 4096);
		var statement:SQLiteStatement = new SQLiteStatement();
		statement.sqlConnection = connection;
		statement.text = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000000000) SELECT COUNT(*) AS c FROM n";
		var failure:String = null;
		var done:sys.thread.Lock = new sys.thread.Lock();

		sys.thread.Thread.create(function() {
			try {
				statement.execute();
			} catch (e:Dynamic) {
				failure = Std.string(e);
			}

			done.release();
		});

		// Long enough for the statement to be stepping.
		crossbyte.sys.System.sleep(0.3);
		statement.cancel();
		var stopped:Bool = done.wait(10.0);

		if (!stopped) {
			// Still running on the other thread: stop it, then report.
			connection.cancel();
			done.wait(10.0);
			Assert.fail("cancel() did not interrupt the statement");
			connection.close();
			return;
		}

		Assert.isTrue(failure != null && failure.indexOf("interrupt") >= 0, "it failed with " + failure);
		Assert.isFalse(statement.executing);
		Assert.equals(1, __count(connection, "(SELECT 1)"));
		connection.close();
	}

	public function testCacheSizeSaysWhatSQLiteSays():Void {
		// cacheSize is not a UInt: SQLite gives a cache size in KiB as a
		// negative number (its own default is -2000, about 2 MB), so -4096 set
		// would be written as 4294963200, which SQLite reads as 0, and a
		// negative size would read back as four billion pages.
		var connection:SQLiteConnection = new SQLiteConnection();
		connection.open(null, SQLiteMode.CREATE, false, 4096);
		// As open() leaves it: 2000 pages, as AIR's does.
		var size:Float = connection.cacheSize;
		Assert.equals(2000.0, size);

		connection.cacheSize = -4096;
		size = connection.cacheSize;
		Assert.equals(-4096.0, size);
		Assert.equals(-4096, Std.int(Reflect.field(connection.request("PRAGMA cache_size").next(), "cache_size")));

		// Set as SQLite itself keeps it, and read back as such.
		connection.request("PRAGMA cache_size = -2000");
		size = connection.cacheSize;
		Assert.equals(-2000.0, size);

		connection.cacheSize = 500;
		size = connection.cacheSize;
		Assert.equals(500.0, size);
		connection.close();
	}

	public function testWorkAskedOfAWorkerThatHasStoppedIsRefusedWithoutWaiting():Void {
		// An asynchronous open that fails stops the worker, which tells what
		// was queued behind it that it will not run; but the calling thread
		// learns of the failure only when its event is dispatched. A call made
		// in between must not wait out queueTimeout for a worker that is gone,
		// nor a statement executed then go unanswered: it is refused by its
		// error event, as one executed before the worker stopped is.
		var missing:String = Path.join([Sys.getCwd(), "export", "sqlite-native-absent-" + Std.random(0x7FFFFFFF), "db.sqlite"]);
		var connection:SQLiteConnection = new SQLiteConnection();
		var failures:Int = 0;
		connection.addEventListener(SQLErrorEvent.ERROR, _ -> failures++);
		connection.queueTimeout = 3;
		connection.openAsync(missing, SQLiteMode.CREATE, false, 4096);
		// Time for the open to fail and the worker to stop, with nothing
		// pumped: the failure waits, undispatched.
		crossbyte.sys.System.sleep(0.3);

		var asked:Float = haxe.Timer.stamp();
		Assert.raises(() -> connection.foreignKeys, IllegalOperationError);
		var took:Float = haxe.Timer.stamp() - asked;
		Assert.isTrue(took < 1, 'the call waited $took s for a worker that had stopped');

		var statement:SQLiteStatement = new SQLiteStatement();
		statement.sqlConnection = connection;
		statement.text = "SELECT 1";
		var refused:Bool = false;
		statement.addEventListener(SQLErrorEvent.ERROR, _ -> refused = true);
		statement.execute();
		__pumpUntil(() -> refused);
		Assert.isTrue(refused, "a statement executed after the worker stopped was never answered");
		Assert.isFalse(statement.executing);

		// close() and cancel() have nothing to do, and the open's failure is
		// still heard; then it opens again.
		connection.cancel();
		connection.close();
		__pumpUntil(() -> failures > 0);
		Assert.equals(1, failures);
		var opened:Bool = false;
		connection.addEventListener(SQLEvent.OPEN, _ -> opened = true);
		connection.openAsync(null, SQLiteMode.CREATE, false, 4096);
		__pumpUntil(() -> opened);
		Assert.isTrue(opened);
		connection.close();
		__pumpUntil(() -> false, 0.2);
	}

	public function testWorkAskedAsTheWorkerStopsIsAnswered():Void {
		// Work asked for is refused by its error event once the worker has
		// marked its queue gone, and otherwise queued and refused by the
		// worker's last pass, the same event either way, never thrown; and
		// work that finds the queue not yet gone, and reaches it only after
		// the worker's last pass has found it empty, must not sit there with
		// nothing left to run it: a statement or a begin() neither refused nor
		// answered, ever, and a close() leaving the connection refusing every
		// open after it. Each round opens a
		// missing file, waits for the open to fail, and asks a moment later,
		// swept across the worker's last pass. Everything the worker sends comes
		// before its Complete, so once it has completed, work it took has been
		// answered.
		var missing:String = Path.join([Sys.getCwd(), "export", "sqlite-native-absent-" + Std.random(0x7FFFFFFF) + ".db"]);
		var runtime = crossbyte.core.CrossByte.current();
		var lost:Array<String> = [];
		var queuedCount:Int = 0;
		var refusedCount:Int = 0;
		var started:Float = haxe.Timer.stamp();
		var round:Int = 0;

		while (round < 6000 && haxe.Timer.stamp() - started < 10) {
			var connection:SQLiteConnection = new SQLiteConnection();
			var answered:Bool = false;
			var kind:Int = round % 3;
			connection.addEventListener(SQLErrorEvent.ERROR, function(e:SQLErrorEvent) {
				if (e.error.operation == SQLEvent.BEGIN) {
					answered = true;
				}
			});
			connection.addEventListener(SQLEvent.BEGIN, _ -> answered = true);
			// READ of a file that does not exist fails at once, on the worker.
			connection.openAsync(missing, SQLiteMode.READ, false, 4096);
			var queue:crossbyte.db.sql.sqlite._internal.SQLiteJob.SQLiteQueue = @:privateAccess connection.__sqlQueue;
			var worker:crossbyte.sys.Worker = @:privateAccess connection.__sqlWorker;
			var statement:SQLiteStatement = new SQLiteStatement();
			statement.sqlConnection = connection;
			statement.text = "SELECT 1";
			statement.addEventListener(SQLEvent.RESULT, _ -> answered = true);
			statement.addEventListener(SQLErrorEvent.ERROR, _ -> answered = true);

			// The open has failed and its error is on its way: the worker's
			// last pass follows, and the work is asked for a little later
			// each round.
			var limit:Float = haxe.Timer.stamp() + 2;

			// Letting the collector stop this thread as it spins: a
			// collection the worker starts waits for every thread.
			while (!queue.closing && haxe.Timer.stamp() < limit) {
				#if cpp
				cpp.vm.Gc.safePoint();
				#end
			}

			// A few nanoseconds each.
			var delay:Int = (Std.int(round / 3) % 100) * 20;

			for (i in 0...delay) {
				#if cpp
				cpp.vm.Gc.safePoint();
				#end
			}

			// Which side of the worker's last pass this asks on.
			var queued:Bool = !queue.gone;
			var thrown:Null<String> = null;

			try {
				switch (kind) {
					case 0:
						statement.execute();
					case 1:
						connection.begin();
					default:
						connection.close();
				}
			} catch (e:crossbyte.errors.IllegalOperationError) {
				thrown = e.message;
			}

			if (kind != 2) {
				if (queued) {
					queuedCount++;
				} else {
					refusedCount++;
				}
			}

			limit = haxe.Timer.stamp() + 5;

			while (worker.running && haxe.Timer.stamp() < limit) {
				runtime.pump(0, 0);
			}

			var what:String = ["a statement", "a begin()", "a close()"][kind] + ' asked $delay spins after the open failed';

			if (kind != 2 && thrown != null) {
				lost.push(what + " threw rather than being refused by its event: " + thrown);
			} else if (kind != 2 && !answered) {
				lost.push(what + " was never answered");
			}

			if (kind == 2) {
				// Closed one way or the other: it opens again.
				try {
					connection.openAsync(null, SQLiteMode.CREATE, false, 4096);
					var again:crossbyte.sys.Worker = @:privateAccess connection.__sqlWorker;
					connection.close();
					limit = haxe.Timer.stamp() + 5;

					while (again.running && haxe.Timer.stamp() < limit) {
						runtime.pump(0, 0);
					}
				} catch (e:crossbyte.errors.IllegalOperationError) {
					lost.push(what + " left the connection refusing to open: " + e.message);
				}
			}

			round++;
		}

		Assert.same([], lost.slice(0, 3), '${lost.length} of $round rounds lost what they asked for; $queuedCount statements and begin()s asked before the worker stopped, $refusedCount after');
		// Both sides of the worker's last pass were reached.
		Assert.isTrue(queuedCount > 0 && refusedCount > 0, '$queuedCount asked before the worker stopped, $refusedCount after');
	}

	public function testCodeTheWorkerRunsCanAskTheConnection():Void {
		// An itemClass is made on the worker, and its setters run there: one
		// that asks the connection is answered at once, rather than queued
		// behind the statement it is part of, waiting for itself.
		var connection:SQLiteConnection = new SQLiteConnection();
		connection.openAsync(null, SQLiteMode.CREATE, false, 4096);
		connection.queueTimeout = 1;
		AskingItem.connection = connection;
		AskingItem.asked = [];

		var select:SQLiteStatement = new SQLiteStatement();
		select.sqlConnection = connection;
		select.itemClass = AskingItem;
		select.text = "SELECT 7 AS i";
		var item:AskingItem = null;
		var failure:String = null;
		select.addEventListener(SQLEvent.RESULT, _ -> item = select.getResult().data[0]);
		select.addEventListener(SQLErrorEvent.ERROR, e -> failure = e.error.details());
		select.execute();
		__pumpUntil(() -> item != null || failure != null);

		Assert.isNull(failure);
		Require.notNull(item);
		Assert.equals(7, item.i);
		Assert.same(["MEMORY"], AskingItem.asked);
		AskingItem.connection = null;
		connection.close();
		__pumpUntil(() -> false, 0.2);
	}

	private static function __pumpUntil(done:Void->Bool, seconds:Float = 10.0):Void {
		var runtime = crossbyte.core.CrossByte.current();
		var deadline:Float = haxe.Timer.stamp() + seconds;

		while (!done() && haxe.Timer.stamp() < deadline) {
			runtime.pump(1 / 120, 0);
			crossbyte.sys.System.sleep(0.001);
		}
	}

	public function testAnOpenWaitsForALockAsItsStatementsDo():Void {
		// Another connection writing the file holds it locked. A connection
		// opening it waits, up to lockWaitTimeout, as its statements wait once
		// it is open: the open's own pragmas ran before the wait was set, so
		// an open beside a writer failed at once with "database is locked",
		// as a pool's connections opening together did.
		var path:String = __path("open-waits");
		var writer:SQLiteConnection = new SQLiteConnection();
		writer.open(path);
		writer.request("CREATE TABLE t (id INTEGER)");
		writer.begin("EXCLUSIVE");
		writer.request("INSERT INTO t VALUES (1)");

		var opened = new sys.thread.Lock();
		var failure:Dynamic = null;
		var rows:Int = -1;

		sys.thread.Thread.create(function():Void {
			try {
				var reader:SQLiteConnection = new SQLiteConnection();
				reader.open(path);
				rows = [for (row in reader.request("SELECT id FROM t")) row].length;
				reader.close();
			} catch (e:Dynamic) {
				failure = e;
			}

			opened.release();
		});

		crossbyte.sys.System.sleep(0.3);
		writer.commit();
		Assert.isTrue(opened.wait(10));
		writer.close();

		Assert.isNull(failure, Std.string(failure));
		Assert.equals(1, rows, "the open waited for the commit, and read what it wrote");
	}

	private function __path(name:String):String {
		var directory:String = Path.join([Sys.getCwd(), "export"]);

		if (!FileSystem.exists(directory)) {
			FileSystem.createDirectory(directory);
		}

		var path:String = Path.join([directory, "sqlite-native-" + name + "-" + Std.random(0x7FFFFFFF) + ".db"]);
		__paths.push(path);
		return path;
	}
}

/** A row type whose setter asks the connection, from the worker that makes it. **/
private class AskingItem {
	public static var connection:SQLiteConnection;
	public static var asked:Array<String> = [];

	public var i(default, set):Int;

	public function new() {}

	private function set_i(value:Int):Int {
		asked.push(Std.string(connection.journalMode));
		return i = value;
	}
}
#end
