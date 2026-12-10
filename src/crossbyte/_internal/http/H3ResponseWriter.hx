package crossbyte._internal.http;

// Not built for the browser, for the same reason as the rest of the server.
#if !(js && !nodejs)
import crossbyte._internal.http.h3.H3Connection;
import crossbyte._internal.http.h3.H3ErrorCode;
import crossbyte._internal.http.h3.qpack.QpackEncoder;
import crossbyte._internal.quic.QuicStream;
import crossbyte.io.ByteArray;
import crossbyte.io.ByteArray.ByteArrayData;

/**
	Writes a decided response onto one HTTP/3 request stream: its head as a
	HEADERS frame, its body as DATA frames, and its end as the stream's
	(RFC 9114 §4.1).

	The rules on fields are HTTP/2's: names lowercase, and nothing about the
	connection.
**/
final class H3ResponseWriter implements HTTPResponseWriter {
	public var connected(get, never):Bool;
	public var ownsConnection(get, never):Bool;
	public var bufferedBytes(get, never):Int;
	public var maxBufferedBytes(get, never):Int;
	public var onDrain(get, set):Null<Void->Void>;
	public var onAbandoned(get, set):Null<Void->Void>;

	private final __owner:H3ConnectionHandler;

	// The stream answered: this writer's for its life, and another's once
	// its connection gives the writer, with its handler, to a later one.
	private var __stream:H3ServerStream;

	private var __headSent:Bool = false;
	private var __ended:Bool = false;
	private var __swept:Bool = false;
	private var __onDrain:Null<Void->Void> = null;
	private var __onAbandoned:Null<Void->Void> = null;

	public function new(owner:H3ConnectionHandler, stream:H3ServerStream) {
		__owner = owner;
		__stream = stream;
		stream.writer = this;
	}

	/** Whether this writer has finished with its stream and holds nothing for it: what it must be before `reuse`. **/
	public var idle(get, never):Bool;

	private inline function get_idle():Bool {
		return __ended && __onDrain == null && __onAbandoned == null && !__swept;
	}

	/** Takes this writer, `idle`, to answer `stream` from its start. **/
	public function reuse(stream:H3ServerStream):Void {
		__stream.writer = null;
		__stream = stream;
		stream.writer = this;
		__headSent = false;
		__ended = false;
	}

	/** The client has given the stream up: whoever listens hears so. **/
	public function abandoned():Void {
		__ended = true;
		var told:Null<Void->Void> = __onAbandoned;
		if (told != null) {
			told();
		}
	}

	private inline function get_connected():Bool {
		return !__owner.connection.closed && !__stream.gone;
	}

	private inline function get_ownsConnection():Bool {
		return true;
	}

	// What has not gone out: held by flow control or congestion control.
	// What has gone and is not yet acknowledged is the network's, and
	// counting it would hold a body to a watermark a round trip.
	private inline function get_bufferedBytes():Int {
		return __stream.quic.unsent;
	}

	private inline function get_maxBufferedBytes():Int {
		return __owner.config.maxOutputBufferSize;
	}

	private inline function get_onDrain():Null<Void->Void> {
		return __onDrain;
	}

	private function set_onDrain(value:Null<Void->Void>):Null<Void->Void> {
		__onDrain = value;
		__stream.quic.onWritable = value == null ? null : _ -> value();
		return value;
	}

	private inline function get_onAbandoned():Null<Void->Void> {
		return __onAbandoned;
	}

	private inline function set_onAbandoned(value:Null<Void->Void>):Null<Void->Void> {
		return __onAbandoned = value;
	}

	public function sweepWith(check:Null<Float->Void>):Bool {
		if (__owner.sweepWith == null) {
			return false;
		}
		__owner.sweepWith(this, check);
		__swept = check != null;
		return true;
	}

	/** An interim response (RFC 9114 §4.1). **/
	public function writeContinue():Void {
		if (__headSent || !__writable()) {
			return;
		}
		var connection:H3Connection = __owner.connection;
		connection.encoder.begin();
		connection.encoder.status(100);
		connection.writeHeaders(__stream.quic);
	}

	public function writeHead(head:HTTPResponseHead):Void {
		if (__headSent) {
			return;
		}
		__headSent = true;
		if (!__writable()) {
			return;
		}
		var connection:H3Connection = __owner.connection;
		var encoder:QpackEncoder = connection.encoder;
		var chunked:Bool = head.chunked == true;
		encoder.begin();
		encoder.status(head.statusCode);
		for (header in head.headers) {
			if (header == null) {
				continue;
			}
			var name:String = HttpSyntax.fieldNameForH2(HttpSyntax.sanitizeHeaderName(header.name));
			switch (name) {
				case "" | "connection" | "keep-alive" | "proxy-connection" | "transfer-encoding" | "upgrade":
				case _:
					encoder.field(name, HttpSyntax.sanitizeHeaderValue(header.value), __isCredential(name));
			}
		}
		if (head.contentLength != null && !chunked) {
			encoder.field("content-length", Std.string(head.contentLength));
		}
		connection.writeHeaders(__stream.quic);

		// A head with no body ends the stream now; otherwise endResponse does.
		if (!chunked && (head.contentLength == null || head.contentLength == 0)) {
			__end();
		}
	}

	/** Whether a field carries a credential, and so is marked for no one that passes it on to keep in a table. **/
	private static inline function __isCredential(name:String):Bool {
		return switch (name) {
			case "set-cookie" | "cookie" | "authorization" | "proxy-authorization" | "www-authenticate" | "proxy-authenticate": true;
			case _: false;
		}
	}

	public function writeBody(data:ByteArray, offset:Int, length:Int):Void {
		if (__ended || length <= 0 || !__writable()) {
			return;
		}
		var bytes:ByteArrayData = data;
		__owner.connection.writeData(__stream.quic, bytes, offset, length);
	}

	public function writeBodyTaken(data:ByteArray, offset:Int, length:Int):Void {
		writeBody(data, offset, length);
	}

	private inline function __writable():Bool {
		return get_connected() && !__stream.quic.isReset;
	}

	// What is written wakes the connection, which sends it once what is
	// being read is done with, or on the runtime's next turn.
	public function flush():Void {}

	public function endResponse():Void {
		if (!__ended) {
			__end();
		}
	}

	private function __end():Void {
		__ended = true;
		__stream.quic.finish();
		__stream.responseEnded();
	}

	public function abort():Void {
		if (__ended) {
			return;
		}
		__ended = true;
		__stream.cancel(H3ErrorCode.INTERNAL_ERROR);
		__stream.giveUp(false);
	}

	public function holdRequestBody(hold:Bool):Void {
		__stream.holdBody(hold);
	}

	public function stopRequestBody():Void {
		__stream.stopReading(H3ErrorCode.NO_ERROR);
	}
}
#end
