// AirPlay "legacy" pairing as iOS senders still use it with receivers that do not
// advertise HomeKit pairing (features bits 38/46/48 off): a 32-byte pair-setup that
// only exchanges Ed25519 public keys, then a two-step pair-verify that proves both
// sides own their keys over an X25519 exchange. Nothing is encrypted afterwards.
//
// Plain C so it can be unit-tested on the PC (tools/airplay_pairing_test.c).
// Ed25519, X25519 and SHA-512 come from Monocypher, AES-128 from BearSSL.
#ifndef IB_AIRPLAY_PAIRING_H
#define IB_AIRPLAY_PAIRING_H

#include <stddef.h>
#include <stdint.h>

// The receiver's long-term identity. iOS caches it (TXT "pk"), so the seed must
// survive restarts.
typedef struct {
    uint8_t secret[64];  // Monocypher layout: seed || public key
    uint8_t public_key[32];
} ib_ap_identity;

void ib_ap_identity_init(ib_ap_identity *id, const uint8_t seed[32]);

// AES-128-CTR with a full 128-bit big-endian counter (OpenSSL semantics, which is
// what Apple's side uses) that keeps leftover keystream between calls: pair-verify
// step 2 continues the stream step 1 started (the first 64 bytes are skipped).
typedef struct {
    uint64_t round_keys[64];  // a br_aes_ct_ctr_keys (aligned storage), opaque to keep BearSSL out of this header
    uint8_t counter[16];
    uint8_t stream[16];
    unsigned used;  // bytes of `stream` already consumed (16 = none left)
} ib_ap_ctr;

void ib_ap_ctr_init(ib_ap_ctr *c, const uint8_t key[16], const uint8_t iv[16]);
void ib_ap_ctr_xor(ib_ap_ctr *c, uint8_t *data, size_t len);  // encrypt == decrypt

// Per-connection pairing state (UxPlay keeps it per socket too).
typedef enum {
    IB_AP_PAIR_NONE = 0,   // nothing yet
    IB_AP_PAIR_SETUP,      // pair-setup received
    IB_AP_PAIR_HANDSHAKE,  // pair-verify step 1 answered
    IB_AP_PAIR_VERIFIED,   // pair-verify step 2 checked the client's signature
} ib_ap_pair_state;

typedef struct {
    ib_ap_pair_state state;
    uint8_t client_ed[32];        // from pair-setup (logged) and pair-verify step 1 (used)
    uint8_t client_x[32];
    uint8_t server_x[32];
    uint8_t server_x_secret[32];
    uint8_t shared[32];
} ib_ap_pair;

// POST /pair-setup: body = the client's 32-byte Ed25519 public key; the reply is ours.
// Returns 0, or -1 for a malformed body.
int ib_ap_pair_setup(ib_ap_pair *p, const ib_ap_identity *id,
                     const uint8_t *body, size_t len, uint8_t reply[32]);

typedef enum {
    IB_AP_VERIFY_REPLY = 0,  // step 1: send `reply` (96 bytes: server X25519 key || encrypted signature)
    IB_AP_VERIFY_DONE,       // step 2: the client's signature is valid, send an empty 200
    IB_AP_VERIFY_SKIPPED,    // no pair-setup on this connection yet: empty 200 (iOS then pair-setups)
    IB_AP_VERIFY_BAD_BODY,   // malformed request
    IB_AP_VERIFY_BAD_SIG,    // step 2 signature mismatch: drop the connection
} ib_ap_verify_result;

// POST /pair-verify. `ephemeral` is 32 random bytes, used only by step 1 (as our
// X25519 secret); passing it in keeps this file free of an RNG and testable.
ib_ap_verify_result ib_ap_pair_verify(ib_ap_pair *p, const ib_ap_identity *id,
                                      const uint8_t *body, size_t len,
                                      const uint8_t ephemeral[32],
                                      uint8_t reply[96], size_t *reply_len);

#endif
