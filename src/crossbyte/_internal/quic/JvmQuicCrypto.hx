package crossbyte._internal.quic;

#if (java || jvm)
import java.NativeArray;
import java.types.Int8;

/**
	The JCE types QUIC's packet protection uses on the jvm.

	Declared here, as `JvmSslExterns` declares the TLS backend's, because Haxe
	ships no externs for `javax.*`. Two externs naming one Java class is
	allowed, and keeps each backend's set to what it calls.
**/
@:native("java.security.Key")
extern interface QuicJvmKey {}

@:native("java.security.spec.AlgorithmParameterSpec")
extern interface QuicJvmParameterSpec {}

@:native("javax.crypto.spec.SecretKeySpec")
extern class QuicJvmSecretKey implements QuicJvmKey {
	overload function new(key:NativeArray<Int8>, algorithm:String);
}

@:native("javax.crypto.spec.GCMParameterSpec")
extern class QuicJvmGcmSpec implements QuicJvmParameterSpec {
	overload function new(tagBits:Int, iv:NativeArray<Int8>);
}

@:native("javax.crypto.Cipher")
extern class QuicJvmCipher {
	static final ENCRYPT_MODE:Int;
	static final DECRYPT_MODE:Int;
	overload static function getInstance(transformation:String):QuicJvmCipher;
	overload function init(opmode:Int, key:QuicJvmKey):Void;
	overload function init(opmode:Int, key:QuicJvmKey, spec:QuicJvmParameterSpec):Void;
	overload function updateAAD(source:NativeArray<Int8>, offset:Int, length:Int):Void;
	overload function doFinal(input:NativeArray<Int8>, inputOffset:Int, inputLength:Int, output:NativeArray<Int8>, outputOffset:Int):Int;
}

@:native("javax.crypto.Mac")
extern class QuicJvmMac {
	overload static function getInstance(algorithm:String):QuicJvmMac;
	overload function init(key:QuicJvmKey):Void;
	overload function update(input:NativeArray<Int8>, offset:Int, length:Int):Void;
	overload function doFinal():NativeArray<Int8>;
}

@:native("java.security.MessageDigest")
extern class QuicJvmDigest {
	overload static function getInstance(algorithm:String):QuicJvmDigest;
	overload function update(input:NativeArray<Int8>, offset:Int, length:Int):Void;
	overload function digest():NativeArray<Int8>;
}
#end
