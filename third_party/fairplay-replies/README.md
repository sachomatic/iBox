# fairplay-replies

The fixed replies an AirPlay receiver sends to the FairPlay v3 handshake
(`POST /fp-setup`). Recent iOS versions send it before anything else, even to
cast a video. Taken unchanged from `fairplay_playfair.c` of
[shairplay](https://github.com/juhovh/shairplay) / [UxPlay](https://github.com/FDH2/UxPlay)
(Copyright (C) 2018 Juho Vähä-Herttua, (C) 2026 Omar Roth).

Licence: GNU Lesser General Public License 2.1 or later (`COPYING`). It is the
only LGPL file in iBox; it is compiled on its own and iBox's source is public,
so it can be replaced or relinked. It only answers the handshake: iBox has no
FairPlay decryption (screen mirroring and AirPlay audio need it and stay off).
