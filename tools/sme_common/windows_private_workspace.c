#define WIN32_LEAN_AND_MEAN
#include "windows_private_workspace.h"
#include <wchar.h>
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#define WORK_PATH_MAX 4096u
#define SCAN_BYTES 65536u
#define SCAN_ENTRIES 8192u
#define SCAN_DEPTH 24u

HANDLE bugu_workspace_leaf(const BuguWorkspaceChain *chain) {
    return chain->count?chain->handles[chain->count-1]:INVALID_HANDLE_VALUE;
}
BOOL bugu_workspace_close(BuguWorkspaceChain *chain) {
    BOOL ok=TRUE;
    while(chain->count){--chain->count;if(!CloseHandle(chain->handles[chain->count]))ok=FALSE;}
    return ok;
}
static BOOL append(BuguWorkspaceChain *chain,HANDLE h) {
    if(!h||h==INVALID_HANDLE_VALUE)return FALSE;
    if(chain->count==BUGU_CHAIN_MAX||!bugu_private_ordinary(h,TRUE,&chain->ids[chain->count])){
        CloseHandle(h);return FALSE;
    }
    chain->handles[chain->count++]=h;return TRUE;
}
BOOL bugu_workspace_chain(BuguWorkspaceChain *chain,const wchar_t *path) {
    memset(chain,0,sizeof(*chain));
    size_t n=wcslen(path);
    if(n<3||n>WORK_PATH_MAX||path[1]!=L':'||path[2]!=L'\\'||wcschr(path,L'/'))return FALSE;
    wchar_t drive[4]={path[0],L':',L'\\',0};
    if(!append(chain,bugu_private_open_volume_root(drive)))goto fail;
    if(n==3)return TRUE;
    size_t start=3;
    while(start<n){
        size_t end=start;
        while(end<n&&path[end]!=L'\\')++end;
        if(end==start||end-start>255)goto fail;
        wchar_t leaf[256];wmemcpy(leaf,path+start,end-start);leaf[end-start]=0;
        if(!append(chain,bugu_private_open_ordinary_child(bugu_workspace_leaf(chain),leaf)))goto fail;
        if(end==n){wcscpy(chain->last_leaf,leaf);return TRUE;}
        start=end+1;
    }
fail:
    bugu_workspace_close(chain);return FALSE;
}
BOOL bugu_workspace_parent(BuguWorkspaceChain *chain,const wchar_t *path,wchar_t leaf[256]) {
    memset(chain,0,sizeof(*chain));size_t n=wcslen(path);
    if(n<4||n>WORK_PATH_MAX)return FALSE;
    const wchar_t *split=wcsrchr(path,L'\\');
    if(!split||split<path+2||split[1]==0||wcslen(split+1)>255)return FALSE;
    wcscpy(leaf,split+1);
    if(!bugu_private_component(leaf))return FALSE;
    size_t len=(size_t)(split-path);
    if(len==2)++len;
    wchar_t parent[WORK_PATH_MAX+1];wmemcpy(parent,path,len);parent[len]=0;
    return bugu_workspace_chain(chain,parent);
}
BOOL bugu_workspace_check(const BuguWorkspaceChain *chain) {
    if(!chain->count)return FALSE;
    for(size_t i=0;i<chain->count;++i){
        BuguPrivateIdentity actual;
        if(!bugu_private_ordinary(chain->handles[i],TRUE,&actual)||!bugu_private_same_id(&actual,&chain->ids[i]))return FALSE;
    }
    return TRUE;
}
BOOL bugu_workspace_identity(const BuguPrivateIdentity *id,wchar_t out[BUGU_ID_CHARS]) {
    static const wchar_t digits[]=L"0123456789abcdef";
    ULONGLONG volume=id->id.VolumeSerialNumber;
    for(unsigned i=0;i<16;++i)out[15-i]=digits[(volume>>(4*i))&15u];
    for(unsigned i=0;i<16;++i){BYTE b=id->id.FileId.Identifier[i];out[16+i*2]=digits[b>>4];out[17+i*2]=digits[b&15];}
    out[48]=0;return TRUE;
}
BOOL bugu_workspace_matches(const BuguWorkspaceChain *chain,const wchar_t *expected) {
    wchar_t actual[BUGU_ID_CHARS];
    return bugu_workspace_check(chain)&&wcslen(expected)==48&&
           bugu_workspace_identity(&chain->ids[chain->count-1],actual)&&!wcscmp(actual,expected);
}
BOOL bugu_workspace_private_child(const BuguPrivatePolicy *policy,const BuguWorkspaceChain *root,const BuguWorkspaceChain *child) {
    if(!bugu_workspace_check(root)||!bugu_workspace_check(child)||!bugu_private_inspect(policy,bugu_workspace_leaf(root),TRUE,NULL))return FALSE;
    BOOL within=FALSE;
    for(size_t i=0;i<child->count;++i){
        if(bugu_private_same_id(&root->ids[root->count-1],&child->ids[i])){
            if(i+1==child->count)return FALSE;
            within=TRUE;
        }
        if(within&&!bugu_private_inspect(policy,child->handles[i],TRUE,NULL))return FALSE;
    }
    return within;
}
typedef struct { unsigned long long bytes,cap; unsigned entries; BuguWorkspaceScanInfo *info; } Scan;
static void evidence(Scan *s,const char *stage,DWORD error,unsigned depth) {
    if(s->info)*s->info=(BuguWorkspaceScanInfo){stage,error,depth,s->entries,s->bytes};
}
static BuguWorkspaceScan disappeared(void) {
    DWORD e=GetLastError();
    return e==ERROR_FILE_NOT_FOUND||e==ERROR_PATH_NOT_FOUND||e==ERROR_DELETE_PENDING?BUGU_SCAN_RETRY:BUGU_SCAN_UNSAFE;
}
static BuguWorkspaceScan walk(const BuguPrivatePolicy *policy,HANDLE dir,Scan *s,unsigned depth) {
    if(depth>SCAN_DEPTH){evidence(s,"depth",0,depth);return BUGU_SCAN_LIMIT;}
    unsigned char *buffer=HeapAlloc(GetProcessHeap(),0,SCAN_BYTES);
    if(!buffer){evidence(s,"allocation",GetLastError(),depth);return BUGU_SCAN_UNSAFE;}
    BuguWorkspaceScan state=BUGU_SCAN_OK;
    FILE_INFO_BY_HANDLE_CLASS cls=FileIdBothDirectoryRestartInfo;
    for(;;){
        if(!GetFileInformationByHandleEx(dir,cls,buffer,SCAN_BYTES)){
            if(GetLastError()!=ERROR_NO_MORE_FILES){DWORD err=GetLastError();state=disappeared();evidence(s,"enumeration",err,depth);}
            break;
        }
        cls=FileIdBothDirectoryInfo;
        size_t offset=0;
        for(;;){
            if(offset>SCAN_BYTES-sizeof(FILE_ID_BOTH_DIR_INFO)){state=BUGU_SCAN_UNSAFE;evidence(s,"entry_bounds",0,depth);goto done;}
            FILE_ID_BOTH_DIR_INFO *e=(FILE_ID_BOTH_DIR_INFO *)(buffer+offset);
            if(e->FileNameLength%sizeof(wchar_t)||e->FileNameLength>255*sizeof(wchar_t)||
               offsetof(FILE_ID_BOTH_DIR_INFO,FileName)+e->FileNameLength>SCAN_BYTES-offset){state=BUGU_SCAN_UNSAFE;evidence(s,"name_bounds",0,depth);goto done;}
            wchar_t name[256];size_t n=e->FileNameLength/sizeof(wchar_t);
            wmemcpy(name,e->FileName,n);name[n]=0;
            if(wcscmp(name,L".")&&wcscmp(name,L"..")){
                if(++s->entries>SCAN_ENTRIES){state=BUGU_SCAN_LIMIT;evidence(s,"entry_limit",0,depth);goto done;}
                if(e->FileAttributes&FILE_ATTRIBUTE_REPARSE_POINT){state=BUGU_SCAN_UNSAFE;evidence(s,"reparse",0,depth);goto done;}
                BOOL is_dir=!!(e->FileAttributes&FILE_ATTRIBUTE_DIRECTORY);
                HANDLE h=bugu_private_open_monitor_child(dir,name,is_dir);
                if(h==INVALID_HANDLE_VALUE){DWORD err=GetLastError();state=disappeared();evidence(s,"entry_open",err,depth);goto done;}
                if(!bugu_private_inspect(policy,h,is_dir,NULL)){state=BUGU_SCAN_UNSAFE;evidence(s,"entry_policy",GetLastError(),depth);}
                else if(is_dir)state=walk(policy,h,s,depth+1);
                else{
                    LARGE_INTEGER len;
                    if(!GetFileSizeEx(h,&len)||len.QuadPart<0){state=BUGU_SCAN_UNSAFE;evidence(s,"file_size",GetLastError(),depth);}
                    else if((unsigned long long)len.QuadPart>s->cap-s->bytes){state=BUGU_SCAN_LIMIT;evidence(s,"byte_limit",0,depth);}
                    else s->bytes+=(unsigned long long)len.QuadPart;
                }
                if(!CloseHandle(h)&&state==BUGU_SCAN_OK){state=BUGU_SCAN_UNSAFE;evidence(s,"entry_close",GetLastError(),depth);}
                if(state!=BUGU_SCAN_OK)goto done;
            }
            if(!e->NextEntryOffset)break;
            if(e->NextEntryOffset<offsetof(FILE_ID_BOTH_DIR_INFO,FileName)+e->FileNameLength||
               e->NextEntryOffset>SCAN_BYTES-offset){state=BUGU_SCAN_UNSAFE;evidence(s,"next_offset",0,depth);goto done;}
            offset+=e->NextEntryOffset;
        }
    }
done:
    HeapFree(GetProcessHeap(),0,buffer);return state;
}
BuguWorkspaceScan bugu_workspace_scan(const BuguPrivatePolicy *policy,const BuguWorkspaceChain *root,unsigned long long cap,BuguWorkspaceScanInfo *info) {
    if(info)*info=(BuguWorkspaceScanInfo){"root_check",0,0,0,0};
    if(!bugu_workspace_check(root)||!bugu_private_inspect(policy,bugu_workspace_leaf(root),TRUE,NULL)){if(info)info->error=GetLastError();return BUGU_SCAN_UNSAFE;}
    for(unsigned attempt=0;attempt<3;++attempt){
        // ReOpenFile on the minimally privileged directory returns
        // ERROR_ACCESS_DENIED on real NTFS (both CI modes). Acquire a
        // separate list/read handle relative to the held actual parent,
        // then compare its ID and private policy. Do not widen the held
        // ancestor, allow delete sharing on it, or fall back to an absolute
        // path reopening.
        if(root->count<2){if(info)*info=(BuguWorkspaceScanInfo){"root_parent",0,0,0,0};return BUGU_SCAN_UNSAFE;}
        HANDLE h=bugu_private_open_monitor_child(root->handles[root->count-2],root->last_leaf,TRUE);
        if(h==INVALID_HANDLE_VALUE){if(info)*info=(BuguWorkspaceScanInfo){"root_relative_open",GetLastError(),0,0,0};return BUGU_SCAN_UNSAFE;}
        BuguPrivateIdentity id;
        BuguWorkspaceScan result=BUGU_SCAN_UNSAFE;
        if(bugu_private_inspect(policy,h,TRUE,&id)&&bugu_private_same_id(&id,&root->ids[root->count-1])){
            Scan s={.bytes=0,.cap=cap,.entries=0,.info=info};result=walk(policy,h,&s,0);
            if(result==BUGU_SCAN_OK)evidence(&s,"complete",0,0);
        }else if(info)*info=(BuguWorkspaceScanInfo){"root_identity",GetLastError(),0,0,0};
        if(!CloseHandle(h)){if(info)*info=(BuguWorkspaceScanInfo){"root_close",GetLastError(),0,0,0};return BUGU_SCAN_UNSAFE;}
        if(result!=BUGU_SCAN_RETRY)return result;
        Sleep(5);
    }
    return BUGU_SCAN_UNSAFE;
}
