package crossbyte.db;

#if jvm
import crossbyte.db.sql.sqlite.SQLiteConnection;
import crossbyte.db.sql.sqlite.SQLiteMode;
import crossbyte.db.sql.sqlite._internal.JvmSQLiteConnection.JvmSQLiteText;
import crossbyte.errors.SQLError;
import utest.Assert;

/**
	What the jvm's SQLite driver does for itself, where JDBC and sqlite-jdbc
	answer other than SQLite's C API: where a text's first statement ends,
	and the wording of SQLite's failures. The rest of what it does is the
	native driver's, and the SQLite suites run on both.
**/
class SQLiteJvmTest extends utest.Test {
	public function testTheFirstStatementEndsWhereSQLitesPrepareEndsIt():Void {
		// No semicolon, or one at the very end: nothing follows.
		for (text in ["SELECT 1", "SELECT 1;", "SELECT 1 -- note", "SELECT ';'", "SELECT \";\" FROM [a;b]", "SELECT 1 /* ; */", ";;SELECT 1"]) {
			Assert.equals(text.length, JvmSQLiteText.firstEnd(text), text);
		}

		// Something after the first statement's semicolon, whitespace too, as
		// SQLite's tail holds it.
		Assert.equals(9, JvmSQLiteText.firstEnd("SELECT 1; SELECT 2"));
		Assert.equals(9, JvmSQLiteText.firstEnd("SELECT 1; "));
		Assert.equals(14, JvmSQLiteText.firstEnd("SELECT 'a''b'; x"));

		// A trigger's body runs to END and its semicolon, whatever is inside.
		var trigger:String = "CREATE TEMP TRIGGER t AFTER INSERT ON v BEGIN SELECT 1; SELECT 'end;'; END;";
		Assert.equals(trigger.length, JvmSQLiteText.firstEnd(trigger));
		Assert.equals(trigger.length, JvmSQLiteText.firstEnd(trigger + " SELECT 2"));
		Assert.equals(10, JvmSQLiteText.firstEnd("EXPLAIN x; CREATE TRIGGER"));
		// END alone, outside a trigger, is an ordinary word.
		Assert.equals(4, JvmSQLiteText.firstEnd("END; SELECT 1"));
	}

	public function testSQLitesFailuresAreWordedAsTheNativeDriverWordsThem():Void {
		var connection:SQLiteConnection = new SQLiteConnection();
		connection.open(null, SQLiteMode.CREATE, false, 4096);
		connection.request("CREATE TABLE v (x UNIQUE)");
		connection.request("INSERT INTO v VALUES (1)");
		Assert.equals("Sqlite error : UNIQUE constraint failed: v.x", __failure(() -> connection.request("INSERT INTO v VALUES (1)")));
		Assert.equals("Sqlite error in SELEC 1 : near \"SELEC\": syntax error", __failure(() -> connection.request("SELEC 1")));
		Assert.equals("Error, same field is two times in the request SELECT 1 AS a, 2 AS a",
			__failure(() -> connection.request("SELECT 1 AS a, 2 AS a")));
		connection.close();
	}

	public function testABusyDatabaseIsToldApart():Void {
		var path:String = haxe.io.Path.join([Sys.getCwd(), "export", "sqlite-jvm-busy-" + Std.random(0x7FFFFFFF) + ".db"]);
		var writer:SQLiteConnection = new SQLiteConnection();
		writer.open(path, SQLiteMode.CREATE, false, 4096);
		writer.request("CREATE TABLE v (x)");
		writer.request("BEGIN IMMEDIATE");
		var other:SQLiteConnection = new SQLiteConnection();
		other.open(path, SQLiteMode.UPDATE, false, 4096);
		other.lockWaitTimeout = 0;
		var failure:String = __failure(() -> other.request("INSERT INTO v VALUES (1)"));
		Assert.isTrue(StringTools.startsWith(failure, "Database is busy : "), failure);
		writer.request("ROLLBACK");
		other.close();
		writer.close();

		try {
			sys.FileSystem.deleteFile(path);
		} catch (_:Dynamic) {}
	}

	/** What `run` threw, as the driver worded it: an `SQLError`'s details, after "Execution failed: ". **/
	private static function __failure(run:Void->Void):String {
		try {
			run();
		} catch (e:SQLError) {
			var details:String = e.details();
			var prefix:String = "Execution failed: ";
			return StringTools.startsWith(details, prefix) ? details.substr(prefix.length) : details;
		} catch (e:Dynamic) {
			return "not an SQLError: " + Std.string(e);
		}

		return "nothing was thrown";
	}
}
#end
