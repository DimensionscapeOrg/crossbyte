package crossbyte._internal.quic;

import haxe.io.Bytes;

/** Where a connection gets more connection IDs of its own: its endpoint, which routes packets by them. **/
interface QuicCidIssuer {
	/** A fresh connection ID that routes to `connection`, and its stateless reset token. **/
	function issueCid(connection:QuicConnection):{cid:Bytes, token:Bytes};

	/** The peer is done with `cid`: it no longer routes to `connection`. **/
	function retireCid(connection:QuicConnection, cid:Bytes):Void;
}
