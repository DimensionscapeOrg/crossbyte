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

// The TLS handshake's: key exchange, signatures, certificates and trust.

@:native("java.security.PublicKey")
extern interface QuicJvmPublicKey extends QuicJvmKey {
	function getEncoded():NativeArray<Int8>;
	function getAlgorithm():String;
}

@:native("java.security.PrivateKey")
extern interface QuicJvmPrivateKey extends QuicJvmKey {
	function getEncoded():NativeArray<Int8>;
	function getAlgorithm():String;
}

@:native("java.security.KeyPair")
extern class QuicJvmKeyPair {
	function getPublic():QuicJvmPublicKey;
	function getPrivate():QuicJvmPrivateKey;
}

@:native("java.security.KeyPairGenerator")
extern class QuicJvmKeyPairGenerator {
	overload static function getInstance(algorithm:String):QuicJvmKeyPairGenerator;
	overload function initialize(spec:QuicJvmParameterSpec):Void;
	function generateKeyPair():QuicJvmKeyPair;
}

@:native("java.security.spec.ECGenParameterSpec")
extern class QuicJvmEcGenSpec implements QuicJvmParameterSpec {
	overload function new(name:String);
}

@:native("java.security.spec.KeySpec")
extern interface QuicJvmKeySpec {}

@:native("java.security.spec.X509EncodedKeySpec")
extern class QuicJvmX509KeySpec implements QuicJvmKeySpec {
	overload function new(encoded:NativeArray<Int8>);
}

@:native("java.security.spec.PKCS8EncodedKeySpec")
extern class QuicJvmPkcs8KeySpec implements QuicJvmKeySpec {
	overload function new(encoded:NativeArray<Int8>);
}

@:native("java.security.KeyFactory")
extern class QuicJvmKeyFactory {
	overload static function getInstance(algorithm:String):QuicJvmKeyFactory;
	function generatePublic(spec:QuicJvmKeySpec):QuicJvmPublicKey;
	function generatePrivate(spec:QuicJvmKeySpec):QuicJvmPrivateKey;
}

@:native("javax.crypto.KeyAgreement")
extern class QuicJvmKeyAgreement {
	overload static function getInstance(algorithm:String):QuicJvmKeyAgreement;
	overload function init(key:QuicJvmKey):Void;
	function doPhase(key:QuicJvmKey, lastPhase:Bool):QuicJvmKey;
	overload function generateSecret():NativeArray<Int8>;
}

@:native("java.security.Signature")
extern class QuicJvmSignature {
	overload static function getInstance(algorithm:String):QuicJvmSignature;
	overload function initVerify(key:QuicJvmPublicKey):Void;
	overload function initSign(key:QuicJvmPrivateKey):Void;
	overload function update(data:NativeArray<Int8>, offset:Int, length:Int):Void;
	overload function verify(signature:NativeArray<Int8>):Bool;
	overload function sign():NativeArray<Int8>;
	overload function setParameter(spec:QuicJvmParameterSpec):Void;
}

@:native("java.security.spec.MGF1ParameterSpec")
extern class QuicJvmMgf1Spec implements QuicJvmParameterSpec {
	static final SHA256:QuicJvmMgf1Spec;
	static final SHA384:QuicJvmMgf1Spec;
	static final SHA512:QuicJvmMgf1Spec;
}

@:native("java.security.spec.PSSParameterSpec")
extern class QuicJvmPssSpec implements QuicJvmParameterSpec {
	overload function new(mdName:String, mgfName:String, mgfSpec:QuicJvmParameterSpec, saltLength:Int, trailerField:Int);
}

@:native("java.io.InputStream")
extern class QuicJvmInputStream {}

@:native("java.io.ByteArrayInputStream")
extern class QuicJvmByteInput extends QuicJvmInputStream {
	overload function new(bytes:NativeArray<Int8>);
}

@:native("java.security.cert.Certificate")
extern class QuicJvmCertificate {
	function getEncoded():NativeArray<Int8>;
	function getPublicKey():QuicJvmPublicKey;
}

@:native("java.security.cert.X509Certificate")
extern class QuicJvmX509Certificate extends QuicJvmCertificate {}

@:native("java.security.cert.CertificateFactory")
extern class QuicJvmCertificateFactory {
	overload static function getInstance(type:String):QuicJvmCertificateFactory;
	function generateCertificate(input:QuicJvmInputStream):QuicJvmCertificate;
}

@:native("java.security.KeyStore")
extern class QuicJvmKeyStore {
	overload static function getInstance(type:String):QuicJvmKeyStore;
	static function getDefaultType():String;
	overload function load(stream:QuicJvmInputStream, password:NativeArray<java.types.Char16>):Void;
	function setCertificateEntry(alias:String, certificate:QuicJvmCertificate):Void;
}

@:native("javax.net.ssl.TrustManager")
extern interface QuicJvmTrustManager {}

@:native("javax.net.ssl.X509TrustManager")
extern interface QuicJvmX509TrustManager extends QuicJvmTrustManager {
	function checkServerTrusted(chain:NativeArray<QuicJvmX509Certificate>, authType:String):Void;
}

@:native("javax.net.ssl.TrustManagerFactory")
extern class QuicJvmTrustManagerFactory {
	static function getDefaultAlgorithm():String;
	overload static function getInstance(algorithm:String):QuicJvmTrustManagerFactory;
	overload function init(keyStore:QuicJvmKeyStore):Void;
	function getTrustManagers():NativeArray<QuicJvmTrustManager>;
}

@:native("java.security.cert.CertificateExpiredException")
extern class QuicJvmCertificateExpired {}

@:native("java.security.cert.CertificateNotYetValidException")
extern class QuicJvmCertificateNotYetValid {}

@:native("java.math.BigInteger")
extern class QuicJvmBigInteger {
	overload function new(signum:Int, magnitude:NativeArray<Int8>);
	overload function new(value:String, radix:Int);
	function multiply(value:QuicJvmBigInteger):QuicJvmBigInteger;
	function add(value:QuicJvmBigInteger):QuicJvmBigInteger;
	function subtract(value:QuicJvmBigInteger):QuicJvmBigInteger;
	function mod(modulus:QuicJvmBigInteger):QuicJvmBigInteger;
	function compareTo(value:QuicJvmBigInteger):Int;
}
#end
