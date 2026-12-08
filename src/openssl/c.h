/* SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception */
/* What pdf_openssl uses of OpenSSL, translated by the build. */
#include <openssl/opensslv.h>

/* The oldest release supported, and the one it is written against: nothing
   newer than 3.5 may be used. */
#if OPENSSL_VERSION_NUMBER < 0x30500000L
#error "pdf_openssl needs OpenSSL 3.5 or later"
#endif

#include <openssl/asn1.h>
#include <openssl/bio.h>
#include <openssl/bn.h>
#include <openssl/cms.h>
#include <openssl/cmserr.h>
#include <openssl/err.h>
#include <openssl/ess.h>
#include <openssl/evp.h>
#include <openssl/objects.h>
#include <openssl/ocsp.h>
#include <openssl/pem.h>
#include <openssl/pkcs12.h>
#include <openssl/rand.h>
#include <openssl/rsa.h>
#include <openssl/stack.h>
#include <openssl/ts.h>
#include <openssl/x509.h>
#include <openssl/x509_vfy.h>
#include <openssl/x509v3.h>
