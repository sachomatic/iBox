// Native unit test for src/airplay/IBAirPlayPairing.c (runs on the build PC, not the
// iPhone). Checks the crypto primitives against published vectors, then plays a full
// legacy pair-setup / pair-verify as the iOS sender would.
//
//   docker run --rm -v "$PWD:/src" ibox-tc bash /src/tools/airplay_pairing_test.sh
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "IBAirPlayPairing.h"
#include "monocypher.h"
#include "monocypher-ed25519.h"

static int failures;

static void unhex(const char *hex, uint8_t *out, size_t len) {
    for (size_t i = 0; i < len; i++) sscanf(hex + 2 * i, "%2hhx", &out[i]);
}

static void check(const char *what, const uint8_t *got, const char *want_hex, size_t len) {
    uint8_t want[256];
    unhex(want_hex, want, len);
    int ok = memcmp(got, want, len) == 0;
    printf("%-48s %s\n", what, ok ? "ok" : "FAIL");
    if (!ok) {
        failures++;
        printf("   got  ");
        for (size_t i = 0; i < len; i++) printf("%02x", got[i]);
        printf("\n   want %s\n", want_hex);
    }
}

static void expect(const char *what, int cond) {
    printf("%-48s %s\n", what, cond ? "ok" : "FAIL");
    if (!cond) failures++;
}

static void sha512_key(const char *label, const uint8_t shared[32], uint8_t out[16]) {
    crypto_sha512_ctx ctx;
    uint8_t h[64];
    crypto_sha512_init(&ctx);
    crypto_sha512_update(&ctx, (const uint8_t *)label, strlen(label));
    crypto_sha512_update(&ctx, shared, 32);
    crypto_sha512_final(&ctx, h);
    memcpy(out, h, 16);
}

int main(void) {
    /* RFC 8032 section 7.1, TEST 1 (empty message). */
    uint8_t seed[32], sig[64];
    unhex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60", seed, 32);
    ib_ap_identity id;
    ib_ap_identity_init(&id, seed);
    check("RFC 8032 test 1: public key", id.public_key,
          "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a", 32);
    crypto_ed25519_sign(sig, id.secret, (const uint8_t *)"", 0);
    check("RFC 8032 test 1: signature", sig,
          "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b", 64);
    expect("RFC 8032 test 1: verify", crypto_ed25519_check(sig, id.public_key, (const uint8_t *)"", 0) == 0);
    uint8_t seed_again[32];
    unhex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60", seed_again, 32);
    expect("identity init leaves the caller's seed intact", memcmp(seed, seed_again, 32) == 0);

    /* RFC 7748 section 6.1. */
    uint8_t a[32], b[32], apub[32], shared[32];
    unhex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a", a, 32);
    unhex("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f", b, 32);
    crypto_x25519_public_key(apub, a);
    check("RFC 7748 X25519: Alice public key", apub,
          "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a", 32);
    crypto_x25519(shared, a, b);
    check("RFC 7748 X25519: shared secret", shared,
          "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742", 32);

    /* NIST SP 800-38A F.5.1 CTR-AES128, fed in odd-sized pieces to exercise the
       leftover keystream. */
    uint8_t key[16], iv[16], data[64];
    unhex("2b7e151628aed2a6abf7158809cf4f3c", key, 16);
    unhex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff", iv, 16);
    unhex("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51"
          "30c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710", data, 64);
    ib_ap_ctr ctr;
    ib_ap_ctr_init(&ctr, key, iv);
    ib_ap_ctr_xor(&ctr, data, 7);
    ib_ap_ctr_xor(&ctr, data + 7, 30);
    ib_ap_ctr_xor(&ctr, data + 37, 27);
    check("NIST SP 800-38A CTR-AES128 (7+30+27 bytes)", data,
          "874d6191b620e3261bef6864990db6ce9806f66b7970fdff8617187bb9fffdff"
          "5ae4df3edbd5d35e5b4f09020db03eab1e031dda2fbe03d1792170a0f3009cee", 64);

    /* Counter carry past the low 32 bits (reference: Python cryptography, CTR mode,
       key 00..0f, IV 00000000ffffffffffffffffffffffff, 48 zero bytes). */
    uint8_t zeros[48] = { 0 };
    for (int i = 0; i < 16; i++) key[i] = (uint8_t)i;
    memset(iv, 0xff, 16);
    memset(iv, 0, 4);
    ib_ap_ctr_init(&ctr, key, iv);
    ib_ap_ctr_xor(&ctr, zeros, 20);
    ib_ap_ctr_xor(&ctr, zeros + 20, 28);
    check("CTR 128-bit counter carry", zeros,
          "5a4b94a855cc2139e3aeb72acc8dc79f9503e3a2245a2be43c9874edfe1bed9e"
          "fe1a92ed86f1066af979485cd25a9847", 48);

    /* Full exchange, client side written from the protocol description. */
    uint8_t server_seed[32], client_seed[32], client_ed_sk[64], client_ed_pk[32];
    for (int i = 0; i < 32; i++) { server_seed[i] = (uint8_t)(0x40 + i); client_seed[i] = (uint8_t)(0x80 + i); }
    ib_ap_identity_init(&id, server_seed);
    crypto_ed25519_key_pair(client_ed_sk, client_ed_pk, client_seed);

    uint8_t client_x_sk[32], client_x_pk[32], eph[32], reply[96], body[68];
    size_t reply_len;
    for (int i = 0; i < 32; i++) { client_x_sk[i] = (uint8_t)(0xc0 ^ i); eph[i] = (uint8_t)(0x11 * i); }
    crypto_x25519_public_key(client_x_pk, client_x_sk);

    for (int round = 0; round < 2; round++) {
        ib_ap_pair p;
        memset(&p, 0, sizeof p);
        body[0] = 1; body[1] = body[2] = body[3] = 0;
        memcpy(body + 4, client_x_pk, 32);
        memcpy(body + 36, client_ed_pk, 32);
        expect("pair-verify before pair-setup is skipped",
               ib_ap_pair_verify(&p, &id, body, 68, eph, reply, &reply_len) == IB_AP_VERIFY_SKIPPED && reply_len == 0);

        uint8_t setup_reply[32];
        expect("pair-setup rejects a 31-byte body", ib_ap_pair_setup(&p, &id, client_ed_pk, 31, setup_reply) == -1);
        expect("pair-setup returns our public key",
               ib_ap_pair_setup(&p, &id, client_ed_pk, 32, setup_reply) == 0 && memcmp(setup_reply, id.public_key, 32) == 0);

        expect("pair-verify step 1 replies 96 bytes",
               ib_ap_pair_verify(&p, &id, body, 68, eph, reply, &reply_len) == IB_AP_VERIFY_REPLY && reply_len == 96);

        // Client: shared secret, decrypt and check the server's signature of serverX || clientX.
        uint8_t cshared[32], ckey[16], civ[16], ssig[64], msg[64];
        crypto_x25519(cshared, client_x_sk, reply);
        sha512_key("Pair-Verify-AES-Key", cshared, ckey);
        sha512_key("Pair-Verify-AES-IV", cshared, civ);
        ib_ap_ctr cctr;
        ib_ap_ctr_init(&cctr, ckey, civ);
        memcpy(ssig, reply + 32, 64);
        ib_ap_ctr_xor(&cctr, ssig, 64);
        memcpy(msg, reply, 32);
        memcpy(msg + 32, client_x_pk, 32);
        expect("client verifies the server signature", crypto_ed25519_check(ssig, id.public_key, msg, 64) == 0);

        // Client signature of clientX || serverX, encrypted with the continued stream.
        uint8_t csig[64];
        memcpy(msg, client_x_pk, 32);
        memcpy(msg + 32, reply, 32);
        crypto_ed25519_sign(csig, client_ed_sk, msg, 64);
        if (round == 1) csig[5] ^= 0x01;  // second round: a forged signature
        ib_ap_ctr_xor(&cctr, csig, 64);
        body[0] = 0;
        memcpy(body + 4, csig, 64);
        ib_ap_verify_result r = ib_ap_pair_verify(&p, &id, body, 68, eph, reply, &reply_len);
        if (round == 0) {
            expect("pair-verify step 2 accepts the client", r == IB_AP_VERIFY_DONE && p.state == IB_AP_PAIR_VERIFIED);
        } else {
            expect("pair-verify step 2 rejects a bad signature", r == IB_AP_VERIFY_BAD_SIG);
        }
    }

    printf("%s (%d failure%s)\n", failures ? "FAILED" : "ALL PASSED", failures, failures == 1 ? "" : "s");
    return failures ? 1 : 0;
}
