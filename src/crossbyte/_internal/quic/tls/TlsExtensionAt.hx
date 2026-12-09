package crossbyte._internal.quic.tls;

/** Where one extension's data lies in its message. **/
typedef TlsExtensionAt = {
	var type:Int;
	var offset:Int;
	var length:Int;
}
