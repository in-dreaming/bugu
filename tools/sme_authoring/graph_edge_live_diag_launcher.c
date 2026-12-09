#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <openssl/evp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#ifndef DIAG_ELF_PATH
#error fixed diagnostic executable path required
#endif
#ifndef DIAG_ELF_SHA256
#error fixed diagnostic executable hash required
#endif
#ifndef DIAG_SIDECAR_PREFIX
#define DIAG_SIDECAR_PREFIX "graph-edge-diagnostic-"
#endif
extern char **environ;
static void die(const char *s) { fprintf(stderr, "diagnostic launcher rejected: %s\n", s); _exit(125); }
int main(int argc, char **argv) {
    (void)argc;
    int in = open(DIAG_ELF_PATH, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (in < 0) die("ELF open");
    struct stat st;
    if (fstat(in, &st) || !S_ISREG(st.st_mode) || !(st.st_mode & 0111)) die("ELF type or mode");
    int executable = fcntl(in, F_DUPFD_CLOEXEC, 10);
    if (executable < 0) die("ELF duplicate");
    close(in);
    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    if (!ctx || EVP_DigestInit_ex(ctx, EVP_sha256(), NULL) != 1) die("SHA initialize");
    unsigned char buffer[16384], digest[32];
    ssize_t n; unsigned length = 0;
    while ((n = read(executable, buffer, sizeof(buffer))) != 0) {
        if (n < 0) { if (errno == EINTR) continue; die("ELF read"); }
        if (EVP_DigestUpdate(ctx, buffer, (size_t)n) != 1) die("SHA update");
    }
    if (EVP_DigestFinal_ex(ctx, digest, &length) != 1 || length != 32) die("SHA final");
    EVP_MD_CTX_free(ctx);
    char hash[65]; for (unsigned i=0; i<32; i++) snprintf(hash+i*2, 3, "%02x", digest[i]);
    if (strcmp(hash, DIAG_ELF_SHA256)) die("ELF hash mismatch");
    if (lseek(executable, 0, SEEK_SET) != 0) die("ELF seek");
    char name[96];
    if (snprintf(name, sizeof(name), DIAG_SIDECAR_PREFIX "%ld.jsonl", (long)getpid()) >= (int)sizeof(name)) die("sidecar name");
    int sidecar = open(name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (sidecar < 0) die("sidecar exists or inaccessible");
    if (fstat(sidecar, &st) || !S_ISREG(st.st_mode) || st.st_uid != getuid() || st.st_nlink != 1 || fchmod(sidecar, 0600)) die("sidecar custody");
    if (dup2(sidecar, 3) != 3 || fcntl(3, F_SETFD, 0)) die("sidecar inherit");
    if (sidecar != 3) close(sidecar);
    argv[0] = DIAG_ELF_PATH;
    execveat(executable, "", argv, environ, AT_EMPTY_PATH);
    die("same-FD exec");
}
