package crossbyte._internal.quic;

#if cpp
import cpp.ConstPointer;
import cpp.RawPointer;
import cpp.UInt8;

/**
	The public-key half of QUIC's TLS 1.3 handshake, over the mbedTLS hxcpp
	links. See NativeQuicTls.h.
**/
@:buildXml('<include name="${haxelib:crossbyte}/src/crossbyte/_internal/quic/NativeQuicCryptoBuild.xml"/>')
@:include("./NativeQuicTls.h")
extern class NativeQuicTls {
	@:native("crossbyte_quic_tls_available")
	public static function isAvailable():Bool;

	@:native("crossbyte_quic_kx_create")
	public static function kxCreate(group:Int, privateKey:ConstPointer<UInt8>, privateLength:Int):Dynamic;

	@:native("crossbyte_quic_kx_public")
	public static function kxPublic(kx:Dynamic, out:RawPointer<UInt8>, capacity:Int):Int;

	@:native("crossbyte_quic_kx_shared")
	public static function kxShared(kx:Dynamic, peer:ConstPointer<UInt8>, peerLength:Int, out:RawPointer<UInt8>, capacity:Int):Int;

	@:native("crossbyte_quic_kx_dispose")
	public static function kxDispose(kx:Dynamic):Void;

	@:native("crossbyte_quic_key_kind")
	public static function keyKind(key:Dynamic):Int;

	@:native("crossbyte_quic_key_sign")
	public static function keySign(key:Dynamic, scheme:Int, data:ConstPointer<UInt8>, length:Int, out:RawPointer<UInt8>, capacity:Int):Int;

	@:native("crossbyte_quic_cert_verify_signature")
	public static function certVerifySignature(der:ConstPointer<UInt8>, derLength:Int, scheme:Int, data:ConstPointer<UInt8>, length:Int,
		signature:ConstPointer<UInt8>, signatureLength:Int):Int;

	@:native("crossbyte_quic_chain_verify")
	public static function chainVerify(chain:ConstPointer<UInt8>, chainLength:Int, roots:ConstPointer<UInt8>, rootsLength:Int, systemRoots:Dynamic,
		flags:RawPointer<Int>):Int;
}
#end
