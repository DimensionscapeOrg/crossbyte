package crossbyte._internal.quic.tls;

#if !(js && !nodejs)
import crossbyte._internal.net.CertificateDer;
import haxe.io.Bytes;
import haxe.io.Path;

/**
	Certificates for the QUIC TLS tests, made with the `openssl` CLI when the
	tests run, as `TLSTestFixture`'s are: two certificate authorities, and
	leaves under the first for `localhost` and 127.0.0.1, one on P-256, one
	on P-384 and one RSA. A chain that has to verify needs a real issuer, an
	extended key usage and the names, which a bare self-signed certificate
	does not test.

	Made fresh in a directory of each process's own, so two test runs never
	share files, and valid for a week from today. Null when there is no
	`openssl`.
**/
class QuicTlsFixture {
	@:noCompletion private static var __made:Null<QuicTlsFixture> = null;
	@:noCompletion private static var __tried:Bool = false;

	public var root:Bytes;
	public var otherRoot:Bytes;
	public var ecLeaf:Bytes;
	public var ecKey:crossbyte.net.Key;
	public var p384Leaf:Bytes;
	public var p384Key:crossbyte.net.Key;
	public var rsaLeaf:Bytes;
	public var rsaKey:crossbyte.net.Key;

	/** A leaf for a client, not a server: its extended key usage is clientAuth only. **/
	public var clientOnlyLeaf:Bytes;

	public var clientOnlyKey:crossbyte.net.Key;

	function new() {}

	public static function get():Null<QuicTlsFixture> {
		if (__tried) {
			return __made;
		}
		__tried = true;
		try {
			__made = __make();
		} catch (e:Dynamic) {
			trace('QuicTlsFixture: no certificates: $e');
			__made = null;
		}
		return __made;
	}

	static function __make():Null<QuicTlsFixture> {
		var temp:String = Sys.getEnv("TEMP");
		if (temp == null || temp == "") {
			temp = Sys.getEnv("TMPDIR");
		}
		if (temp == null || temp == "") {
			temp = "/tmp";
		}
		var dir:String = Path.join([temp, "crossbyte-quic-tls-" + Std.string(Std.random(0x3fffffff))]);
		sys.FileSystem.createDirectory(dir);
		inline function at(name:String):String {
			return Path.join([dir, name]);
		}

		sys.io.File.saveContent(at("leaf.cnf"),
			"subjectAltName=DNS:localhost,DNS:127.0.0.1,IP:127.0.0.1,IP:::1\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature\n");
		sys.io.File.saveContent(at("client.cnf"), "subjectAltName=DNS:localhost\nextendedKeyUsage=clientAuth\nbasicConstraints=CA:FALSE\n");

		for (ca in ["ca", "other"]) {
			if (!__openssl([
				"req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "7", "-subj", '/CN=CrossByte QUIC test $ca',
				"-addext", "basicConstraints=critical,CA:TRUE", "-addext", "keyUsage=critical,keyCertSign,cRLSign", "-keyout", at('$ca.key'), "-out",
				at('$ca.pem')
			])) {
				return null;
			}
		}
		var leaves:Array<Array<String>> = [
			["ec", "ec", "ec_paramgen_curve:prime256v1", "leaf.cnf"],
			["p384", "ec", "ec_paramgen_curve:secp384r1", "leaf.cnf"],
			["rsa", "rsa", "rsa_keygen_bits:2048", "leaf.cnf"],
			["client", "ec", "ec_paramgen_curve:prime256v1", "client.cnf"]
		];
		for (leaf in leaves) {
			var name:String = leaf[0];
			if (!__openssl([
				"req", "-newkey", leaf[1], "-pkeyopt", leaf[2], "-nodes", "-subj", "/CN=localhost", "-keyout", at('$name.key'), "-out", at('$name.csr')
			])) {
				return null;
			}
			if (!__openssl([
				"x509", "-req", "-in", at('$name.csr'), "-CA", at("ca.pem"), "-CAkey", at("ca.key"), "-CAcreateserial", "-days", "7", "-extfile",
				at(leaf[3]), "-out", at('$name.pem')
			])) {
				return null;
			}
		}

		var f:QuicTlsFixture = new QuicTlsFixture();
		f.root = __der(at("ca.pem"));
		f.otherRoot = __der(at("other.pem"));
		f.ecLeaf = __der(at("ec.pem"));
		f.ecKey = crossbyte.net.Key.fromFile(at("ec.key"));
		f.p384Leaf = __der(at("p384.pem"));
		f.p384Key = crossbyte.net.Key.fromFile(at("p384.key"));
		f.rsaLeaf = __der(at("rsa.pem"));
		f.rsaKey = crossbyte.net.Key.fromFile(at("rsa.key"));
		f.clientOnlyLeaf = __der(at("client.pem"));
		f.clientOnlyKey = crossbyte.net.Key.fromFile(at("client.key"));
		return f;
	}

	static function __der(path:String):Bytes {
		var der:Null<Bytes> = CertificateDer.firstOf(sys.io.File.getBytes(path));
		if (der == null) {
			throw 'no certificate in $path';
		}
		return der;
	}

	static function __openssl(args:Array<String>):Bool {
		// Sys.command, as TLSTestFixture runs it: it works on every target the
		// suite runs openssl from, Node included.
		try {
			return Sys.command("openssl", args) == 0;
		} catch (_:Dynamic) {
			return false;
		}
	}
}
#end
