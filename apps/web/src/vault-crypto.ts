// Version 1 wire format. All binary fields use unpadded base64url.
// Web Crypto appends the 16-byte authentication tag to each ciphertext.
export type Avk = Uint8Array<ArrayBuffer>;
export type WrappedVault = {
  vault_kdf_ver: 1;
  vault_salt: string;
  wrapped_avk: string;
  wrapped_avk_iv: string;
};
export type EncryptedPassword = { nonce: string; ciphertext: string };
type Envelope = EncryptedPassword & { v: 1; ephemeral_pubkey: string };

const utf8 = new TextEncoder();
const decode = new TextDecoder("utf-8", { fatal: true });
const random = (size: number) => crypto.getRandomValues(new Uint8Array(size));
const invalid = () => new Error("金库数据无效或版本不受支持。");

function encode(bytes: Uint8Array) {
  return btoa(String.fromCharCode(...bytes))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(/=+$/u, "");
}

function bytes(value: string, size?: number) {
  if (
    typeof value !== "string" ||
    value.length > 16384 ||
    !/^[\w-]+$/u.test(value)
  )
    throw invalid();
  const data = Uint8Array.from(
    atob(value.replaceAll("-", "+").replaceAll("_", "/")),
    (c) => c.charCodeAt(0),
  );
  if ((size !== undefined && data.length !== size) || encode(data) !== value)
    throw invalid();
  return data;
}

function verifyKey(avk: Avk) {
  if (avk.byteLength !== 32) throw invalid();
  return avk;
}

const aes = { name: "AES-GCM", length: 256 };
const usage: KeyUsage[] = ["encrypt", "decrypt"];

async function passwordKey(password: string, salt: Avk) {
  const base = await crypto.subtle.importKey(
    "raw",
    utf8.encode(password),
    "PBKDF2",
    false,
    ["deriveKey"],
  );
  return crypto.subtle.deriveKey(
    { name: "PBKDF2", salt, iterations: 600_000, hash: "SHA-256" },
    base,
    aes,
    false,
    usage,
  );
}

async function encrypt(key: CryptoKey, data: Avk, additionalData?: Avk) {
  const iv = random(12);
  const cipher = await crypto.subtle.encrypt(
    { name: "AES-GCM", iv, additionalData: additionalData ?? new Uint8Array() },
    key,
    data,
  );
  return { nonce: encode(iv), ciphertext: encode(new Uint8Array(cipher)) };
}

async function decrypt(
  key: CryptoKey,
  item: EncryptedPassword,
  additionalData?: Avk,
) {
  const result = await crypto.subtle.decrypt(
    {
      name: "AES-GCM",
      iv: bytes(item.nonce, 12),
      additionalData: additionalData ?? new Uint8Array(),
    },
    key,
    bytes(item.ciphertext),
  );
  return new Uint8Array(result);
}

export async function wrapAvk(
  avk: Avk,
  password: string,
): Promise<WrappedVault> {
  const salt = random(16);
  const wrapped = await encrypt(
    await passwordKey(password, salt),
    verifyKey(avk),
  );
  return {
    vault_kdf_ver: 1,
    vault_salt: encode(salt),
    wrapped_avk: wrapped.ciphertext,
    wrapped_avk_iv: wrapped.nonce,
  };
}

export async function createVault(password: string) {
  const avk = random(32);
  return { avk, vault: await wrapAvk(avk, password) };
}

export async function unwrapAvk(vault: WrappedVault, password: string) {
  if (vault.vault_kdf_ver !== 1) throw invalid();
  const key = await passwordKey(password, bytes(vault.vault_salt, 16));
  return verifyKey(
    await decrypt(key, {
      nonce: vault.wrapped_avk_iv,
      ciphertext: vault.wrapped_avk,
    }),
  );
}

function vaultKey(avk: Avk) {
  return crypto.subtle.importKey("raw", verifyKey(avk), aes, false, usage);
}
const aad = (device: string) => utf8.encode("twinsill-vault-v1:" + device);

export async function encryptDevicePassword(
  avk: Avk,
  device: string,
  password: string,
) {
  return encrypt(await vaultKey(avk), utf8.encode(password), aad(device));
}

export async function decryptDevicePassword(
  avk: Avk,
  device: string,
  item: EncryptedPassword,
) {
  const clear = await decrypt(await vaultKey(avk), item, aad(device));
  try {
    return decode.decode(clear);
  } finally {
    clear.fill(0);
  }
}

const curve = { name: "ECDH", namedCurve: "P-256" };

export async function createEphemeralKey() {
  const pair = await crypto.subtle.generateKey(curve, false, ["deriveBits"]);
  const raw = await crypto.subtle.exportKey("raw", pair.publicKey);
  return {
    privateKey: pair.privateKey,
    ephemeral_pubkey: encode(new Uint8Array(raw)),
  };
}

async function exchange(privateKey: CryptoKey, other: string) {
  const pub = bytes(other);
  const publicKey = await crypto.subtle.importKey(
    pub.length === 65 ? "raw" : "spki",
    pub,
    curve,
    false,
    [],
  );
  const secret = await crypto.subtle.deriveBits(
    { name: "ECDH", public: publicKey },
    privateKey,
    256,
  );
  try {
    const base = await crypto.subtle.importKey("raw", secret, "HKDF", false, [
      "deriveKey",
    ]);
    return await crypto.subtle.deriveKey(
      {
        name: "HKDF",
        hash: "SHA-256",
        salt: new Uint8Array(0),
        info: utf8.encode("twinsill-device-avk-v1"),
      },
      base,
      aes,
      false,
      usage,
    );
  } finally {
    new Uint8Array(secret).fill(0);
  }
}

export async function sealAvk(avk: Avk, ephemeralPubkey: string) {
  const pair = await createEphemeralKey();
  const key = await exchange(pair.privateKey, ephemeralPubkey);
  const envelope: Envelope = {
    v: 1,
    ephemeral_pubkey: pair.ephemeral_pubkey,
    ...(await encrypt(key, verifyKey(avk))),
  };
  return encode(utf8.encode(JSON.stringify(envelope)));
}

export async function unsealAvk(privateKey: CryptoKey, sealed: string) {
  const envelope = JSON.parse(decode.decode(bytes(sealed))) as Envelope;
  if (envelope?.v !== 1) throw invalid();
  const key = await exchange(privateKey, envelope.ephemeral_pubkey);
  return verifyKey(await decrypt(key, envelope));
}
