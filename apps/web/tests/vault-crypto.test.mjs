import test from "node:test";
import assert from "node:assert/strict";
import {
  createDecipheriv,
  createECDH,
  generateKeyPairSync,
  hkdfSync,
  pbkdf2Sync,
  randomBytes,
} from "node:crypto";
import {
  createVault,
  wrapAvk,
  unwrapAvk,
  encryptDevicePassword,
  decryptDevicePassword,
  createEphemeralKey,
  sealAvk,
  unsealAvk,
} from "../src/vault-crypto.ts";

const decode = (value) => Buffer.from(value, "base64url");
const unseal = (key, iv, text, aad) => {
  const encrypted = decode(text);
  assert.equal(decode(iv).length, 12);
  const cipher = createDecipheriv("aes-256-gcm", key, decode(iv));
  if (aad) cipher.setAAD(Buffer.from(aad));
  cipher.setAuthTag(encrypted.subarray(-16));
  return Buffer.concat([
    cipher.update(encrypted.subarray(0, -16)),
    cipher.final(),
  ]);
};

test("v1 uses UTF-8 PBKDF2-SHA256/600000 and AES-256-GCM with a trailing tag", async () => {
  const password = "邻窗 Å-test-1";
  const { avk, vault } = await createVault(password);
  assert.equal(avk.length, 32);
  assert.equal(vault.vault_kdf_ver, 1);
  assert.equal(decode(vault.vault_salt).length, 16);
  assert.equal(decode(vault.wrapped_avk).length, 48);
  assert.match(vault.wrapped_avk, /^[\w-]+$/);
  const kek = pbkdf2Sync(
    password,
    decode(vault.vault_salt),
    600_000,
    32,
    "sha256",
  );
  assert.deepEqual(
    unseal(kek, vault.wrapped_avk_iv, vault.wrapped_avk),
    Buffer.from(avk),
  );
  assert.deepEqual(await unwrapAvk(vault, password), avk);
  await assert.rejects(unwrapAvk(vault, "wrong password"));
  await assert.rejects(unwrapAvk({ ...vault, vault_kdf_ver: 2 }, password));
});
test("rewrapping retains the device key, refreshes salt/IV and authenticates the exact device id", async () => {
  const first = await createVault("original password");
  const item = await encryptDevicePassword(
    first.avk,
    "123456789",
    "D3vice-key",
  );
  const again = await encryptDevicePassword(
    first.avk,
    "123456789",
    "D3vice-key",
  );
  assert.notEqual(item.nonce, again.nonce);
  assert.equal(
    unseal(
      first.avk,
      item.nonce,
      item.ciphertext,
      "twinsill-vault-v1:123456789",
    ).toString(),
    "D3vice-key",
  );
  const vault = await wrapAvk(first.avk, "changed password");
  assert.notEqual(first.vault.vault_salt, vault.vault_salt);
  assert.notEqual(first.vault.wrapped_avk_iv, vault.wrapped_avk_iv);
  const key = await unwrapAvk(vault, "changed password");
  assert.equal(
    await decryptDevicePassword(key, "123456789", item),
    "D3vice-key",
  );
  await assert.rejects(unwrapAvk(vault, "original password"));
  await assert.rejects(decryptDevicePassword(key, "123456780", item));
  await assert.rejects(
    decryptDevicePassword(key, "123456789", { ...item, nonce: again.nonce }),
  );
});
test("only the requesting ephemeral key can open a v1 AVK envelope", async () => {
  const avk = randomBytes(32);
  const alice = await createEphemeralKey(),
    bob = await createEphemeralKey();
  assert.equal(alice.privateKey.extractable, false);
  assert.equal(decode(alice.ephemeral_pubkey).length, 65);
  const sealed = await sealAvk(avk, alice.ephemeral_pubkey);
  assert.deepEqual(Buffer.from(await unsealAvk(alice.privateKey, sealed)), avk);
  await assert.rejects(unsealAvk(bob.privateKey, sealed));
  const payload = JSON.parse(decode(sealed));
  payload.ciphertext = randomBytes(48).toString("base64url");
  await assert.rejects(
    unsealAvk(
      alice.privateKey,
      Buffer.from(JSON.stringify(payload)).toString("base64url"),
    ),
  );
  await assert.rejects(sealAvk(avk, "missing"));
});
test("native P-256 / HKDF-SHA256 with empty salt reads Web envelopes, SPKI is accepted too", async () => {
  const avk = randomBytes(32);
  const ecdh = createECDH("prime256v1");
  const publicKey = ecdh.generateKeys().toString("base64url");
  const sealed = await sealAvk(avk, publicKey);
  const payload = JSON.parse(decode(sealed));
  assert.equal(payload.v, 1);
  const secret = ecdh.computeSecret(decode(payload.ephemeral_pubkey));
  const key = hkdfSync(
    "sha256",
    secret,
    Buffer.alloc(0),
    "twinsill-device-avk-v1",
    32,
  );
  assert.deepEqual(unseal(key, payload.nonce, payload.ciphertext), avk);
  const spki = generateKeyPairSync("ec", {
    namedCurve: "P-256",
  }).publicKey.export({ type: "spki", format: "der" });
  assert.ok(await sealAvk(avk, spki.toString("base64url")));
});
