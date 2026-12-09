package crossbyte._internal.quic;

#if cpp
import cpp.ConstPointer;
import cpp.RawPointer;
import cpp.UInt8;

/**
	QUIC's packet protection over the mbedTLS hxcpp links. See
	NativeQuicCrypto.h.
**/
@:buildXml('<include name="${haxelib:crossbyte}/src/crossbyte/_internal/quic/NativeQuicCryptoBuild.xml"/>')
@:include("./NativeQuicCrypto.h")
extern class NativeQuicCrypto {
	@:native("crossbyte_quic_crypto_available")
	public static function isAvailable():Bool;

	@:native("crossbyte_quic_aead_create")
	public static function aeadCreate(algorithm:Int, key:ConstPointer<UInt8>, keyLength:Int):Dynamic;

	@:native("crossbyte_quic_aead_seal")
	public static function aeadSeal(aead:Dynamic, nonce:ConstPointer<UInt8>, aad:ConstPointer<UInt8>, aadLength:Int, source:ConstPointer<UInt8>,
		length:Int, target:RawPointer<UInt8>):Int;

	@:native("crossbyte_quic_aead_open")
	public static function aeadOpen(aead:Dynamic, nonce:ConstPointer<UInt8>, aad:ConstPointer<UInt8>, aadLength:Int, source:ConstPointer<UInt8>,
		length:Int, target:RawPointer<UInt8>):Int;

	@:native("crossbyte_quic_hp_create")
	public static function hpCreate(algorithm:Int, key:ConstPointer<UInt8>, keyLength:Int):Dynamic;

	@:native("crossbyte_quic_hp_mask")
	public static function hpMask(hp:Dynamic, sample:ConstPointer<UInt8>, mask:RawPointer<UInt8>):Int;

	@:native("crossbyte_quic_hash")
	public static function hash(hash:Int, data:ConstPointer<UInt8>, length:Int, out:RawPointer<UInt8>):Int;

	@:native("crossbyte_quic_hmac")
	public static function hmac(hash:Int, key:ConstPointer<UInt8>, keyLength:Int, data:ConstPointer<UInt8>, length:Int, out:RawPointer<UInt8>):Int;

	@:native("crossbyte_quic_dispose")
	public static function dispose(handle:Dynamic):Void;
}
#end
