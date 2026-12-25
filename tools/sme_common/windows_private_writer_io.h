#ifndef BUGU_WINDOWS_PRIVATE_WRITER_IO_H
#define BUGU_WINDOWS_PRIVATE_WRITER_IO_H
#include "windows_private_fs.h"
/* Opaque policy lifetime prevents an accidental Zig-side copy of the
 * descriptor's internal pointers. Identity layout is checked in the C unit. */
BuguPrivatePolicy *bugu_writer_policy_new(void);
void bugu_writer_policy_free(BuguPrivatePolicy *policy);
BOOL bugu_writer_close(HANDLE handle);
/* Trusted test/bootstrap caller only; no general ancestor walk. */
HANDLE bugu_writer_open_trusted_parent(const wchar_t *path);
/* Only for acquired ordinary private file handles. Data is flushed and exact
 * reread uses a bounded buffer. No name-based writes. */
BOOL bugu_private_write_bytes(HANDLE file, const unsigned char *bytes, size_t len);
BOOL bugu_private_match_bytes(HANDLE file, const unsigned char *bytes, size_t len);
/* Synchronous bounded reads using the already held immutable ordinary file. */
BOOL bugu_private_file_length(HANDLE file, size_t *len);
BOOL bugu_private_read_exact(HANDLE file, unsigned char *bytes, size_t len);
#endif
