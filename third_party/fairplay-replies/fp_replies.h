/* FairPlay v3 handshake replies (LGPL-2.1+, see fp_replies.c and COPYING). */
#ifndef IB_FP_REPLIES_H
#define IB_FP_REPLIES_H
#include <stddef.h>

/* Fills res with the reply to a POST /fp-setup body: 142 bytes for the 16-byte
   phase-1 request, 32 bytes for the 164-byte phase-2 request. Returns the reply
   length, or -1 for a request it doesn't know. */
int ib_fp_setup_reply(const unsigned char *req, size_t len, unsigned char *res, size_t cap);

#endif
