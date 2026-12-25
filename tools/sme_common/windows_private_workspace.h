#ifndef BUGU_WINDOWS_PRIVATE_WORKSPACE_H
#define BUGU_WINDOWS_PRIVATE_WORKSPACE_H
#include "windows_private_fs.h"
#include <stddef.h>
/* Fixed-volume acquired chains. Root and operation identities survive separate
 * supervisor invocations; path reuse is not authority. */
#define BUGU_CHAIN_MAX 256u
#define BUGU_ID_CHARS 49u
typedef struct {
    HANDLE handles[BUGU_CHAIN_MAX];
    BuguPrivateIdentity ids[BUGU_CHAIN_MAX];
    size_t count;
    wchar_t last_leaf[256];
} BuguWorkspaceChain;
BOOL bugu_workspace_chain(BuguWorkspaceChain *chain, const wchar_t *path);
BOOL bugu_workspace_parent(BuguWorkspaceChain *chain, const wchar_t *path, wchar_t leaf[256]);
BOOL bugu_workspace_close(BuguWorkspaceChain *chain);
BOOL bugu_workspace_check(const BuguWorkspaceChain *chain);
HANDLE bugu_workspace_leaf(const BuguWorkspaceChain *chain);
BOOL bugu_workspace_identity(const BuguPrivateIdentity *id, wchar_t out[BUGU_ID_CHARS]);
BOOL bugu_workspace_matches(const BuguWorkspaceChain *chain, const wchar_t *expected);
BOOL bugu_workspace_private_child(const BuguPrivatePolicy *policy, const BuguWorkspaceChain *root, const BuguWorkspaceChain *child);
typedef enum { BUGU_SCAN_OK, BUGU_SCAN_LIMIT, BUGU_SCAN_UNSAFE, BUGU_SCAN_RETRY } BuguWorkspaceScan;
/* Read-only transient shared handles never deny a native writer its rename.
 * Scan actual private regular entries; bound aggregate bytes/depth/inventory. */
typedef struct { const char *stage; DWORD error; unsigned depth; unsigned entries; unsigned long long bytes; } BuguWorkspaceScanInfo;
BuguWorkspaceScan bugu_workspace_scan(const BuguPrivatePolicy *policy, const BuguWorkspaceChain *root, unsigned long long cap, BuguWorkspaceScanInfo *info);
#endif
