package crossbyte._internal.quic.tls;

/** One key_share entry: a group and the public key for it. **/
typedef TlsKeyShareEntry = {
	var group:Int;
	var key:haxe.io.Bytes;
}
