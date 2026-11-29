#include "IBAirPlayPairing.h"

#include <string.h>

#include "bearssl.h"
#include "monocypher.h"
#include "monocypher-ed25519.h"

typedef char ctr_keys_fit[sizeof(br_aes_ct_ctr_keys) <= sizeof(((ib_ap_ctr *)0)->round_keys) ? 1 : -1];

void ib_ap_identity_init(ib_ap_identity *id, const uint8_t seed[32]) {
    uint8_t copy[32];
    memcpy(copy, seed, 32);  // Monocypher wipes the seed it is given
    crypto_ed25519_key_pair(id->secret, id->public_key, copy);
}

/* ---------- AES-128-CTR ---------- */

void ib_ap_ctr_init(ib_ap_ctr *c, const uint8_t key[16], const uint8_t iv[16]) {
    memset(c, 0, sizeof *c);
    br_aes_ct_ctr_init((br_aes_ct_ctr_keys *)c->round_keys, key, 16);
    memcpy(c->counter, iv, 16);
    c->used = 16;
}

// BearSSL's CTR takes a 96-bit IV and a 32-bit block counter, so a carry out of the
// low 32 bits would be lost. Produce one block at a time from our own 128-bit counter
// instead: keystream = AES(counter), counter += 1 over all 16 bytes.
static void ctr_next_block(ib_ap_ctr *c) {
    const uint8_t *ctr = c->counter;
    uint32_t low = (uint32_t)ctr[12] << 24 | (uint32_t)ctr[13] << 16 | (uint32_t)ctr[14] << 8 | ctr[15];
    memset(c->stream, 0, 16);
    br_aes_ct_ctr_run((const br_aes_ct_ctr_keys *)c->round_keys, ctr, low, c->stream, 16);
    for (int i = 15; i >= 0; i--) {
        if (++c->counter[i] != 0) break;
    }
    c->used = 0;
}

void ib_ap_ctr_xor(ib_ap_ctr *c, uint8_t *data, size_t len) {
    for (size_t i = 0; i < len; i++) {
        if (c->used == 16) ctr_next_block(c);
        data[i] ^= c->stream[c->used++];
    }
}

/* ---------- pairing ---------- */

int ib_ap_pair_setup(ib_ap_pair *p, const ib_ap_identity *id,
                     const uint8_t *body, size_t len, uint8_t reply[32]) {
    if (len != 32) return -1;
    memcpy(p->client_ed, body, 32);
    p->state = IB_AP_PAIR_SETUP;
    memcpy(reply, id->public_key, 32);
    return 0;
}

// key/iv = first 16 bytes of SHA-512(label || shared secret).
static void derive(const ib_ap_pair *p, const char *label, uint8_t out[16]) {
    crypto_sha512_ctx ctx;
    uint8_t hash[64];
    crypto_sha512_init(&ctx);
    crypto_sha512_update(&ctx, (const uint8_t *)label, strlen(label));
    crypto_sha512_update(&ctx, p->shared, 32);
    crypto_sha512_final(&ctx, hash);
    memcpy(out, hash, 16);
    crypto_wipe(hash, sizeof hash);
}

static void start_cipher(const ib_ap_pair *p, ib_ap_ctr *ctr) {
    uint8_t key[16], iv[16];
    derive(p, "Pair-Verify-AES-Key", key);
    derive(p, "Pair-Verify-AES-IV", iv);
    ib_ap_ctr_init(ctr, key, iv);
    crypto_wipe(key, sizeof key);
}

ib_ap_verify_result ib_ap_pair_verify(ib_ap_pair *p, const ib_ap_identity *id,
                                      const uint8_t *body, size_t len,
                                      const uint8_t ephemeral[32],
                                      uint8_t reply[96], size_t *reply_len) {
    *reply_len = 0;
    if (len < 4) return IB_AP_VERIFY_BAD_BODY;
    // iOS opens each socket with a pair-verify before any pair-setup; UxPlay answers
    // it with an empty 200 and iOS goes on with pair-setup + pair-verify.
    if (p->state != IB_AP_PAIR_SETUP && p->state != IB_AP_PAIR_HANDSHAKE) return IB_AP_VERIFY_SKIPPED;

    if (body[0] == 1) {
        // 01 00 00 00 | client X25519 public key | client Ed25519 public key
        if (len != 4 + 32 + 32) return IB_AP_VERIFY_BAD_BODY;
        memcpy(p->client_x, body + 4, 32);
        memcpy(p->client_ed, body + 36, 32);
        memcpy(p->server_x_secret, ephemeral, 32);
        crypto_x25519_public_key(p->server_x, p->server_x_secret);
        crypto_x25519(p->shared, p->server_x_secret, p->client_x);

        // We sign serverX || clientX with the long-term key and send it encrypted.
        uint8_t msg[64], sig[64];
        memcpy(msg, p->server_x, 32);
        memcpy(msg + 32, p->client_x, 32);
        crypto_ed25519_sign(sig, id->secret, msg, sizeof msg);
        ib_ap_ctr ctr;
        start_cipher(p, &ctr);
        ib_ap_ctr_xor(&ctr, sig, sizeof sig);
        memcpy(reply, p->server_x, 32);
        memcpy(reply + 32, sig, 64);
        *reply_len = 96;
        p->state = IB_AP_PAIR_HANDSHAKE;
        return IB_AP_VERIFY_REPLY;
    }

    if (body[0] == 0) {
        // 00 00 00 00 | the client's signature of clientX || serverX, encrypted with
        // the same key stream continued after the 64 bytes step 1 used.
        if (len != 4 + 64 || p->state != IB_AP_PAIR_HANDSHAKE) return IB_AP_VERIFY_BAD_BODY;
        uint8_t sig[64], msg[64], skip[64] = { 0 };
        memcpy(sig, body + 4, 64);
        ib_ap_ctr ctr;
        start_cipher(p, &ctr);
        ib_ap_ctr_xor(&ctr, skip, sizeof skip);
        ib_ap_ctr_xor(&ctr, sig, sizeof sig);
        memcpy(msg, p->client_x, 32);
        memcpy(msg + 32, p->server_x, 32);
        if (crypto_ed25519_check(sig, p->client_ed, msg, sizeof msg) != 0) {
            p->state = IB_AP_PAIR_NONE;
            return IB_AP_VERIFY_BAD_SIG;
        }
        p->state = IB_AP_PAIR_VERIFIED;
        return IB_AP_VERIFY_DONE;
    }
    return IB_AP_VERIFY_BAD_BODY;
}
