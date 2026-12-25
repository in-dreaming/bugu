#ifndef BUGU_WINDOWS_PRIVATE_FS_H
#define BUGU_WINDOWS_PRIVATE_FS_H
/* Trusted local NTFS, single component relative to an acquired directory.
 * Not a hostile same-user/admin sandbox or an arbitrary-path ancestor walker. */
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include <windows.h>
#include <aclapi.h>

typedef struct {
    union { DWORD align; BYTE bytes[SECURITY_MAX_SID_SIZE]; } owner;
    union { DWORD align; BYTE bytes[256]; } acl;
    SECURITY_DESCRIPTOR descriptor;
} BuguPrivatePolicy;
typedef struct { FILE_ID_INFO id; DWORD attributes; DWORD links; } BuguPrivateIdentity;
typedef enum { BUGU_PRIVATE_REJECTED, BUGU_PRIVATE_PUBLISHED, BUGU_PRIVATE_UNKNOWN } BuguPrivatePublish;

BOOL bugu_private_policy_init(BuguPrivatePolicy *policy);
BOOL bugu_private_component(const wchar_t *leaf);
BOOL bugu_private_ordinary(HANDLE handle, BOOL directory, BuguPrivateIdentity *out);
BOOL bugu_private_inspect(const BuguPrivatePolicy *policy, HANDLE handle, BOOL directory, BuguPrivateIdentity *out);
BOOL bugu_private_same_id(const BuguPrivateIdentity *a, const BuguPrivateIdentity *b);
/* Acquire the real fixed NTFS volume root and descend ordinary directories
 * one component at a time, without DELETE sharing. Caller holds every handle. */
HANDLE bugu_private_open_volume_root(const wchar_t *root);
HANDLE bugu_private_open_ordinary_child(HANDLE parent, const wchar_t *leaf);
HANDLE bugu_private_open_ordinary_file(HANDLE parent, const wchar_t *leaf);
/* Read-only acquired regular single-link file, denies write/delete sharing. */
HANDLE bugu_private_open_held_read(HANDLE parent, const wchar_t *leaf);
/* Monitor only: read attributes/list without blocking a trusted rename. */
HANDLE bugu_private_open_monitor_child(HANDLE parent, const wchar_t *leaf, BOOL directory);
/* Atomic fresh create with an explicit protected current-user-only owner/DACL.
 * Caller establishes trusted parent custody; no chmod or name-based reopen. */
/* Bootstrap takes caller-trusted acquired ordinary parent; all subsequent
 * create/open operations require actual private parent policy. */
HANDLE bugu_private_bootstrap(const BuguPrivatePolicy *policy, HANDLE trusted_parent, const wchar_t *leaf);
HANDLE bugu_private_create(const BuguPrivatePolicy *policy, HANDLE parent, const wchar_t *leaf, BOOL directory);
/* Destination/ordinary directory is held with traverse/read-attr/READ_CONTROL,
 * no DELETE desired and no FILE_SHARE_DELETE. Movable payload alone holds
 * DELETE. This avoids IopOpenLinkOrRenameTarget sharing conflict. */
HANDLE bugu_private_create_payload(const BuguPrivatePolicy *policy, HANDLE parent, const wchar_t *leaf);
/* Open single component no-follow and check acquired ordinary type, exact policy,
 * and one hard link for a regular file. Returns INVALID_HANDLE_VALUE on failure. */
HANDLE bugu_private_open(const BuguPrivatePolicy *policy, HANDLE parent, const wchar_t *leaf, BOOL directory);
/* Same-volume rename of the actual acquired payload into a held private parent.
 * On success, re-open by relative leaf and match expected identity/privacy.
 * UNKNOWN means publication may have happened; do not retry or delete by name.
 * Caller must independently verify full prepared/final tree content/inventory. */
BuguPrivatePublish bugu_private_publish(const BuguPrivatePolicy *policy, HANDLE payload, const BuguPrivateIdentity *expected, HANDLE parent, const wchar_t *leaf, BuguPrivateIdentity *published);
#endif
