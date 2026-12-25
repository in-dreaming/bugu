#define WIN32_LEAN_AND_MEAN
#include "windows_private_writer_io.h"
#include <string.h>
#include <stdlib.h>
#include <stddef.h>
#include <stdint.h>
_Static_assert(sizeof(BuguPrivateIdentity)==32,"identity ABI");
_Static_assert(offsetof(BuguPrivateIdentity,attributes)==24,"identity attributes ABI");
_Static_assert(offsetof(BuguPrivateIdentity,links)==28,"identity links ABI");
_Static_assert(sizeof(BuguPrivatePublish)==4,"publication ABI");
_Static_assert(BUGU_PRIVATE_REJECTED==0&&BUGU_PRIVATE_PUBLISHED==1&&BUGU_PRIVATE_UNKNOWN==2,"publication values");
BuguPrivatePolicy *bugu_writer_policy_new(void) {
    BuguPrivatePolicy *p=malloc(sizeof(*p));
    if(p&&!bugu_private_policy_init(p)){free(p);return NULL;}
    return p;
}
void bugu_writer_policy_free(BuguPrivatePolicy *p){free(p);}
BOOL bugu_writer_close(HANDLE h){return CloseHandle(h);}
HANDLE bugu_writer_open_trusted_parent(const wchar_t *path) {
    HANDLE h=CreateFileW(path,FILE_TRAVERSE|FILE_READ_ATTRIBUTES|READ_CONTROL|SYNCHRONIZE,
        FILE_SHARE_READ|FILE_SHARE_WRITE,NULL,OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS|FILE_FLAG_OPEN_REPARSE_POINT,NULL);
    if(h!=INVALID_HANDLE_VALUE&&!bugu_private_ordinary(h,TRUE,NULL)){CloseHandle(h);return INVALID_HANDLE_VALUE;}
    return h;
}
BOOL bugu_private_write_bytes(HANDLE file,const unsigned char *bytes,size_t len) {
    while(len){DWORD n=(DWORD)(len>65536?65536:len),actual=0;
        if(!WriteFile(file,bytes,n,&actual,NULL)||actual!=n)return FALSE;
        bytes+=n;len-=n;
    }
    return FlushFileBuffers(file);
}
BOOL bugu_private_match_bytes(HANDLE file,const unsigned char *bytes,size_t len) {
    LARGE_INTEGER zero={0},size;
    if(!GetFileSizeEx(file,&size)||size.QuadPart<0||(ULONGLONG)size.QuadPart!=len||
       !SetFilePointerEx(file,zero,NULL,FILE_BEGIN))return FALSE;
    unsigned char buffer[16384];
    while(len){DWORD n=(DWORD)(len>sizeof(buffer)?sizeof(buffer):len),actual=0;
        if(!ReadFile(file,buffer,n,&actual,NULL)||actual!=n||memcmp(buffer,bytes,n))return FALSE;
        bytes+=n;len-=n;
    }
    return TRUE;
}

BOOL bugu_private_file_length(HANDLE file,size_t *len) {
    LARGE_INTEGER size;
    if(!bugu_private_ordinary(file,FALSE,NULL)||!GetFileSizeEx(file,&size)||size.QuadPart<0||
       (ULONGLONG)size.QuadPart>SIZE_MAX)return FALSE;
    *len=(size_t)size.QuadPart;return TRUE;
}
BOOL bugu_private_read_exact(HANDLE file,unsigned char *bytes,size_t len) {
    LARGE_INTEGER zero={0};size_t size=0,remaining=len;
    if(!bugu_private_file_length(file,&size)||size!=len||!SetFilePointerEx(file,zero,NULL,FILE_BEGIN))return FALSE;
    while(remaining){DWORD n=(DWORD)(remaining>65536?65536:remaining),actual=0;
        if(!ReadFile(file,bytes,n,&actual,NULL)||actual!=n)return FALSE;
        bytes+=n;remaining-=n;
    }
    return bugu_private_file_length(file,&size)&&size==len;
}
