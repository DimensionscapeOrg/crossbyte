package crossbyte._internal.http.h3;

import crossbyte._internal.http.h2.hpack.HpackHeader;
import haxe.io.Bytes;

/** One request for an `H3ClientSession` to send. **/
final class H3ClientRequest {
	public final method:String;
	public final scheme:String;
	public final authority:String;
	public final path:String;
	public final fields:Array<HpackHeader>;
	public final body:Null<Bytes>;

	/** The most response body taken, in bytes; 0 or less for no limit. **/
	public var maxBodySize:Int = 0;

	/** Called once: the response has all come, or `failure` says why it will not. **/
	public var onDone:Null<H3ClientRequest->Void> = null;

	/** Its stream, once it has been sent. **/
	public var stream:Null<H3ClientStream> = null;

	/** When it was sent; 0 until then. **/
	public var sentAt:Float = 0.0;

	/** Why it failed; null when it has not. **/
	public var failure(get, never):Null<String>;

	private var __failure:Null<String> = null;

	private function get_failure():Null<String> {
		return __failure != null ? __failure : (stream == null ? null : stream.failure);
	}

	/** Whether it may be sent again as it is: no server has acted on it. **/
	public var retryable(get, never):Bool;

	private var __retryable:Bool = false;

	private function get_retryable():Bool {
		return __retryable || (stream != null && stream.rejected);
	}

	public function new(method:String, scheme:String, authority:String, path:String, fields:Array<HpackHeader>, body:Null<Bytes>) {
		this.method = method;
		this.scheme = scheme;
		this.authority = authority;
		this.path = path;
		this.fields = fields;
		this.body = body;
	}

	/** Ends it unsent, for `reason`. **/
	public function fail(reason:String, retry:Bool):Void {
		__failure = reason;
		__retryable = retry;
		if (onDone != null) {
			onDone(this);
		}
	}
}
