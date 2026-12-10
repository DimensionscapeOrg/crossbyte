package crossbyte._internal.http.h3;

import crossbyte._internal.http.h2.H2FieldRules;
import crossbyte._internal.http.h2.hpack.HpackHeader;
import crossbyte._internal.quic.QuicStream;
import crossbyte.utils.IntParse;
import haxe.io.Bytes;
import haxe.io.BytesBuffer;

/**
	One request a client has sent over HTTP/3, and its response as it
	arrives. `onDone` is called once: the response has all come, or
	`failure` says why it will not.
**/
final class H3ClientStream extends H3Stream {
	/** The response's status, once its head has arrived; -1 until then. **/
	public var status(default, null):Int = -1;

	/** The response's fields, in the order they came. **/
	public var headers(default, null):Array<HpackHeader> = [];

	/** The size of the response's header section, interim responses' included, as RFC 9114 §4.2.2 counts it. **/
	public var sectionBytes(default, null):Int = 0;

	/** Whether the response has all arrived. **/
	public var complete(default, null):Bool = false;

	/** Why the response failed; null when it has not. **/
	public var failure(default, null):Null<String> = null;

	/**
		Whether it failed before the server acted on it, as the server said:
		the request may be sent again as it is (RFC 9114 §4.1.1).
	**/
	public var rejected(default, null):Bool = false;

	/** The most response body taken, in bytes; 0 or less for no limit. **/
	public var maxBodySize:Int = 0;

	/** When something last arrived for it. **/
	public var heardAt(default, null):Float;

	public var onDone:Null<H3ClientStream->Void> = null;

	private final __method:String;
	private var __body:Null<BytesBuffer> = null;
	private var __bodyLength:Int = 0;
	private var __declared:Int = -1;
	private var __settled:Bool = false;

	public function new(connection:H3Connection, quic:QuicStream, method:String) {
		super(connection, quic);
		__method = method;
		heardAt = haxe.Timer.stamp();
		connection.adopt(this);
	}

	/** Sends the request: its head, and its body if it has one. **/
	public function send(scheme:String, authority:String, path:String, fields:Array<HpackHeader>, body:Null<Bytes>):Void {
		var encoder = connection.encoder;
		encoder.begin();
		encoder.field(":method", __method);
		encoder.field(":scheme", scheme);
		encoder.field(":authority", authority);
		encoder.field(":path", path);
		for (field in fields) {
			encoder.field(field.name, field.value, field.sensitive);
		}
		connection.writeHeaders(quic);
		if (body != null && body.length > 0) {
			connection.writeData(quic, body, 0, body.length);
		}
		quic.finish();
	}

	/** The response body, taken: there is none after. **/
	public function takeBody():Bytes {
		var bytes:Bytes = __body == null ? Bytes.alloc(0) : __body.getBytes();
		__body = null;
		return bytes;
	}

	/** Gives the request up, for `reason`. **/
	public function abandon(reason:String):Void {
		if (!__settled) {
			cancel(H3ErrorCode.REQUEST_CANCELLED);
			__fail(reason);
		}
	}

	/** Gives the request up as one its server will never act on. **/
	public function reject():Void {
		if (!__settled) {
			rejected = true;
			cancel(H3ErrorCode.REQUEST_CANCELLED);
			__fail("The server is closing the connection");
		}
	}

	private function __fail(reason:String):Void {
		if (__settled) {
			return;
		}
		failure = reason;
		__body = null;
		__settle();
	}

	private function __settle():Void {
		__settled = true;
		connection.release(this);
		if (onDone != null) {
			onDone(this);
		}
	}

	private function onHead(fields:Array<HpackHeader>, truncated:Bool):Bool {
		heardAt = haxe.Timer.stamp();
		sectionBytes += connection.decoder.sectionSize;
		if (truncated || sectionBytes > connection.decoder.maxFieldSectionSize) {
			abandon('Response header section exceeded the ${connection.decoder.maxFieldSectionSize} byte limit');
			return true;
		}

		var found:Int = -1;
		var regular:Bool = false;
		for (field in fields) {
			var name:String = field.name;
			var problem:Null<String> = H2FieldRules.violation(name, field.value);
			if (problem != null) {
				throw new H3Error(MESSAGE_ERROR, problem, false);
			}
			if (StringTools.fastCodeAt(name, 0) == ":".code) {
				if (name != ":status" || found >= 0 || regular) {
					throw new H3Error(MESSAGE_ERROR, 'an unexpected $name', false);
				}
				// Three digits, read alike on every target.
				found = field.value.length == 3 ? IntParse.decimal(field.value) : -1;
				if (found < 100 || found == 101) {
					throw new H3Error(MESSAGE_ERROR, 'a status of "${field.value}"', false);
				}
				continue;
			}
			regular = true;
			switch (name) {
				case "connection" | "keep-alive" | "proxy-connection" | "transfer-encoding" | "upgrade":
					throw new H3Error(MESSAGE_ERROR, 'the field "$name"', false);
				case _:
			}
		}
		if (found < 0) {
			throw new H3Error(MESSAGE_ERROR, "a response with no :status", false);
		}
		if (found < 200) {
			// Ahead of the response, and not it.
			return false;
		}
		status = found;
		for (field in fields) {
			if (field.name != ":status") {
				headers.push(field);
				if (field.name == "content-length") {
					var declared:Int = IntParse.decimal(field.value);
					if (__declared >= 0 && declared != __declared) {
						throw new H3Error(MESSAGE_ERROR, "two content-lengths", false);
					}
					__declared = declared;
				}
			}
		}
		return true;
	}

	private function dataRoom(want:Int):Int {
		return want;
	}

	private function onData(bytes:Bytes, offset:Int, length:Int):Void {
		heardAt = haxe.Timer.stamp();
		if (maxBodySize > 0 && length > maxBodySize - __bodyLength) {
			abandon('Response body exceeded $maxBodySize bytes');
			return;
		}
		if (__body == null) {
			__body = new BytesBuffer();
		}
		__body.addBytes(bytes, offset, length);
		__bodyLength += length;
	}

	private function onEnd():Void {
		// A HEAD's says what its GET's would be, and a 304's its 200's.
		if (__declared >= 0 && __declared != __bodyLength && __method != "HEAD" && status != 304) {
			throw new H3Error(MESSAGE_ERROR, 'content-length $__declared, and $__bodyLength bytes of body', false);
		}
		complete = true;
		__settle();
	}

	private function onReset(code:Float):Void {
		quic.reset(H3ErrorCode.REQUEST_CANCELLED);
		rejected = code == H3ErrorCode.REQUEST_REJECTED && status < 0;
		__fail("Stream reset by peer: " + H3ErrorCode.nameOf(code));
	}

	private function onRefused(code:H3ErrorCode, reason:String):Void {
		__fail("Malformed response: " + reason);
	}

	public function onConnectionClosed():Void {
		if (__settled) {
			return;
		}
		var quic = connection.quic;
		var why:String = quic.closeReason;
		var code:String = quic.closeApplication ? H3ErrorCode.nameOf(quic.closeCode) : "";
		if (code != "" && code != "H3_NO_ERROR") {
			why = why == "" ? code : code + ": " + why;
		}
		__fail((status < 0 ? "Connection closed before the response headers arrived" : "Connection closed before the response body completed")
			+ (why == "" ? "" : " (" + why + ")"));
	}
}
