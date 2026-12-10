package crossbyte._internal.http.h3;

/** HTTP/3's frame types (RFC 9114 §7.2, §11.2.1). **/
final class H3FrameType {
	public static inline var DATA:Float = 0x00;
	public static inline var HEADERS:Float = 0x01;
	public static inline var CANCEL_PUSH:Float = 0x03;
	public static inline var SETTINGS:Float = 0x04;
	public static inline var PUSH_PROMISE:Float = 0x05;
	public static inline var GOAWAY:Float = 0x07;
	public static inline var MAX_PUSH_ID:Float = 0x0d;

	/** Whether `type` is one of HTTP/2's that HTTP/3 gives no meaning, and refuses (RFC 9114 §7.2.8). **/
	public static inline function isReserved(type:Float):Bool {
		return type == 0x02 || type == 0x06 || type == 0x08 || type == 0x09;
	}
}
