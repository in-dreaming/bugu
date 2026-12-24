/* Native fixture-only Windows private publication witness. No user data.
 * The trusted runner creates only the outer harness parent; all private
 * objects are born with explicit descriptors and acquired relative handles. */
#define WIN32_LEAN_AND_MEAN
#include "windows_private_fs.h"
#include <winternl.h>
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <wchar.h>
#include <stdlib.h>
#include <stddef.h>
#ifndef SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE
#define SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE 2
#endif
#define CHECK(x) do{if(!(x)){fprintf(stderr,"%s:%d %s win32=%lu\n",__FILE__,__LINE__,#x,(unsigned long)GetLastError());ExitProcess(1);}}while(0)
static const BYTE bytes[]={0,1,2,0xff,0x7f,0x80,0x41,0x00,0x7a,0x9e,0x5a};
static const BYTE old_bytes[]={0x51,0,0x52,0xff};
static BuguPrivatePolicy policy;
static void close_h(HANDLE h){CHECK(h!=INVALID_HANDLE_VALUE&&h&&CloseHandle(h));}
static HANDLE create(HANDLE parent,const wchar_t *leaf,BOOL dir){HANDLE h=bugu_private_create(&policy,parent,leaf,dir);CHECK(h!=INVALID_HANDLE_VALUE);return h;}
static HANDLE movable(HANDLE parent,const wchar_t *leaf){HANDLE h=bugu_private_create_payload(&policy,parent,leaf);CHECK(h!=INVALID_HANDLE_VALUE);return h;}
static HANDLE open_private(HANDLE parent,const wchar_t *leaf,BOOL dir){HANDLE h=bugu_private_open(&policy,parent,leaf,dir);CHECK(h!=INVALID_HANDLE_VALUE);return h;}
static BuguPrivateIdentity inspect(HANDLE h,BOOL dir){BuguPrivateIdentity i;CHECK(bugu_private_inspect(&policy,h,dir,&i));return i;}
static void record_id(const char *label,BuguPrivateIdentity id){char hex[33];for(unsigned i=0;i<16;++i)snprintf(hex+i*2,3,"%02x",id.id.FileId.Identifier[i]);printf("ID %s volume=%016llx file=%s links=%lu\n",label,(unsigned long long)id.id.VolumeSerialNumber,hex,(unsigned long)id.links);fflush(stdout);}
static void pass(const char *s){printf("PASS %s\n",s);fflush(stdout);}
static void write_bytes(HANDLE h,const BYTE *src,DWORD n){DWORD written=0;CHECK(WriteFile(h,src,n,&written,NULL)&&written==n&&FlushFileBuffers(h));}
static BOOL exact(HANDLE h,const BYTE *src,DWORD n){BYTE data[64];DWORD read;LARGE_INTEGER len;return n<=sizeof(data)&&GetFileSizeEx(h,&len)&&len.QuadPart==n&&ReadFile(h,data,n,&read,NULL)&&read==n&&!memcmp(src,data,n);}
static BOOL exact_tree(HANDLE h,const wchar_t *expected,BOOL directory){
    union{FILE_ID_BOTH_DIR_INFO info;BYTE bytes[8192];} buffer;BOOL first=TRUE;unsigned count=0;
    for(;;){if(!GetFileInformationByHandleEx(h,first?FileIdBothDirectoryRestartInfo:FileIdBothDirectoryInfo,buffer.bytes,sizeof(buffer.bytes))){return GetLastError()==ERROR_NO_MORE_FILES&&count==1;}
        first=FALSE;size_t off=0;for(;;){FILE_ID_BOTH_DIR_INFO *i=(FILE_ID_BOTH_DIR_INFO *)(buffer.bytes+off);size_t chars=i->FileNameLength/sizeof(wchar_t);if(i->FileNameLength%sizeof(wchar_t)||off+offsetof(FILE_ID_BOTH_DIR_INFO,FileName)+i->FileNameLength>sizeof(buffer.bytes))return FALSE;
            BOOL dot=(chars==1&&i->FileName[0]==L'.')||(chars==2&&i->FileName[0]==L'.'&&i->FileName[1]==L'.');
            if(!dot){if(++count>1||chars!=wcslen(expected)||wmemcmp(i->FileName,expected,chars)||(i->FileAttributes&FILE_ATTRIBUTE_REPARSE_POINT)||!!(i->FileAttributes&FILE_ATTRIBUTE_DIRECTORY)!=!!directory)return FALSE;}
            if(!i->NextEntryOffset)break;if(i->NextEntryOffset<offsetof(FILE_ID_BOTH_DIR_INFO,FileName)||off+i->NextEntryOffset>=sizeof(buffer.bytes))return FALSE;off+=i->NextEntryOffset;
        }
    }
}
static void ensure_leaf_missing(HANDLE parent,const wchar_t *name,BOOL directory){HANDLE h=bugu_private_open(&policy,parent,name,directory);CHECK(h==INVALID_HANDLE_VALUE);DWORD e=GetLastError();CHECK(e==ERROR_FILE_NOT_FOUND||e==ERROR_PATH_NOT_FOUND);}
static void join(wchar_t *out,size_t cap,const wchar_t *a,const wchar_t *b){CHECK(swprintf(out,cap,L"%ls\\%ls",a,b)>0);}
static HANDLE plain_open(const wchar_t *p,BOOL dir){HANDLE h=CreateFileW(p,GENERIC_READ|READ_CONTROL,FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE,NULL,OPEN_EXISTING,FILE_FLAG_OPEN_REPARSE_POINT|(dir?FILE_FLAG_BACKUP_SEMANTICS:0),NULL);CHECK(h!=INVALID_HANDLE_VALUE);return h;}
/* Independent name observer: sees absent before held-handle rename and then
 * full final tree/identity, never an exposed incomplete payload. */
typedef struct {HANDLE parent,before,after;BuguPrivateIdentity payload,nested,file;BOOL ok;unsigned absent,present;} Observation;
static DWORD WINAPI observe(void *arg){Observation *o=arg; ULONGLONG end=GetTickCount64()+15000;
    for(;;){HANDLE h=bugu_private_open(&policy,o->parent,L"published",TRUE);
        if(h==INVALID_HANDLE_VALUE){DWORD e=GetLastError();if(e!=ERROR_FILE_NOT_FOUND&&e!=ERROR_PATH_NOT_FOUND)return 1;++o->absent;SetEvent(o->before);}
        else {BuguPrivateIdentity pi,ni,fi;BOOL good=bugu_private_inspect(&policy,h,TRUE,&pi)&&bugu_private_same_id(&o->payload,&pi)&&exact_tree(h,L"nested",TRUE);HANDLE nested=bugu_private_open(&policy,h,L"nested",TRUE);if(nested==INVALID_HANDLE_VALUE){CloseHandle(h);return 2;}good=good&&bugu_private_inspect(&policy,nested,TRUE,&ni)&&bugu_private_same_id(&ni,&o->nested)&&exact_tree(nested,L"bytes.bin",FALSE);HANDLE file=bugu_private_open(&policy,nested,L"bytes.bin",FALSE);if(file==INVALID_HANDLE_VALUE){CloseHandle(nested);CloseHandle(h);return 3;}good=good&&bugu_private_inspect(&policy,file,FALSE,&fi)&&bugu_private_same_id(&fi,&o->file)&&exact(file,bytes,sizeof(bytes));CloseHandle(file);CloseHandle(nested);CloseHandle(h);if(!good)return 4;++o->present;o->ok=TRUE;SetEvent(o->after);return 0;}
        if(GetTickCount64()>=end)return 5;Sleep(2);
    }
}
static void make_weak(const wchar_t *path){
    /* Synthetic fixture only: intentionally wider DACL for rejection. No
     * pre-existing or user objects are modified. */
    union{DWORD align;BYTE bytes[256];} buf;ACL *acl=(ACL *)buf.bytes;BYTE world[SECURITY_MAX_SID_SIZE];DWORD n=sizeof(world);SECURITY_DESCRIPTOR sd;SECURITY_ATTRIBUTES sa={sizeof(sa),&sd,FALSE};
    CHECK(CreateWellKnownSid(WinWorldSid,NULL,world,&n)&&InitializeAcl(acl,sizeof(buf.bytes),ACL_REVISION));
    CHECK(AddAccessAllowedAceEx(acl,ACL_REVISION,0,FILE_ALL_ACCESS,policy.owner.bytes)&&AddAccessAllowedAceEx(acl,ACL_REVISION,0,FILE_GENERIC_READ,world));
    CHECK(InitializeSecurityDescriptor(&sd,SECURITY_DESCRIPTOR_REVISION)&&SetSecurityDescriptorOwner(&sd,policy.owner.bytes,FALSE)&&SetSecurityDescriptorDacl(&sd,TRUE,acl,FALSE)&&SetSecurityDescriptorControl(&sd,SE_DACL_PROTECTED,SE_DACL_PROTECTED));
    CHECK(CreateDirectoryW(path,&sa));
}
int wmain(int argc,wchar_t **argv){
    CHECK(argc==2&&bugu_private_policy_init(&policy));
    /* Runner-owned empty test parent, no arbitrary source or destination. */
    HANDLE base=CreateFileW(argv[1],FILE_GENERIC_READ|FILE_GENERIC_WRITE|READ_CONTROL,FILE_SHARE_READ|FILE_SHARE_WRITE,NULL,OPEN_EXISTING,FILE_FLAG_BACKUP_SEMANTICS|FILE_FLAG_OPEN_REPARSE_POINT,NULL);CHECK(base!=INVALID_HANDLE_VALUE&&bugu_private_ordinary(base,TRUE,NULL));
    HANDLE root=bugu_private_bootstrap(&policy,base,L"private fixture");CHECK(root!=INVALID_HANDLE_VALUE);BuguPrivateIdentity root_id=inspect(root,TRUE);record_id("private-root",root_id);pass("private-create-owner-dacl");
    wchar_t held_path[32768];join(held_path,32768,argv[1],L"private fixture");
    HANDLE cannot_delete=CreateFileW(held_path,DELETE,FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE,NULL,OPEN_EXISTING,FILE_FLAG_BACKUP_SEMANTICS|FILE_FLAG_OPEN_REPARSE_POINT,NULL);
    CHECK(cannot_delete==INVALID_HANDLE_VALUE&&GetLastError()==ERROR_SHARING_VIOLATION);pass("held-parent-denies-delete-open");
    HANDLE outer=create(root,L"staging container",TRUE),payload=movable(outer,L"payload"),nested=create(payload,L"nested",TRUE),file=create(nested,L"bytes.bin",FALSE);
    BuguPrivateIdentity outer_id=inspect(outer,TRUE),payload_id=inspect(payload,TRUE),nested_id=inspect(nested,TRUE),file_id=inspect(file,FALSE);
    CHECK(!bugu_private_same_id(&outer_id,&payload_id));write_bytes(file,bytes,sizeof(bytes));close_h(file);close_h(nested);
    file=open_private(payload,L"nested",TRUE);CHECK(exact_tree(file,L"bytes.bin",FALSE));HANDLE sample=open_private(file,L"bytes.bin",FALSE);CHECK(exact(sample,bytes,sizeof(bytes)));close_h(sample);close_h(file);CHECK(exact_tree(payload,L"nested",TRUE));
    record_id("outer-before",outer_id);record_id("payload-before",payload_id);record_id("nested-before",nested_id);record_id("file-before",file_id);pass("staged-payload-and-nested-policy-bytes");
    Observation ob={.parent=root,.payload=payload_id,.nested=nested_id,.file=file_id};ob.before=CreateEventW(NULL,TRUE,FALSE,NULL);ob.after=CreateEventW(NULL,TRUE,FALSE,NULL);CHECK(ob.before&&ob.after);HANDLE thread=CreateThread(NULL,0,observe,&ob,0,NULL);CHECK(thread);CHECK(WaitForSingleObject(ob.before,10000)==WAIT_OBJECT_0);
    BuguPrivateIdentity published;CHECK(bugu_private_publish(&policy,payload,&payload_id,root,L"published",&published)==BUGU_PRIVATE_PUBLISHED);CHECK(bugu_private_same_id(&published,&payload_id));
    CHECK(WaitForSingleObject(ob.after,10000)==WAIT_OBJECT_0&&WaitForSingleObject(thread,10000)==WAIT_OBJECT_0&&ob.ok&&ob.absent&&ob.present);DWORD thread_code;CHECK(GetExitCodeThread(thread,&thread_code)&&thread_code==0);close_h(thread);close_h(ob.before);close_h(ob.after);
    HANDLE final=open_private(root,L"published",TRUE);BuguPrivateIdentity final_id=inspect(final,TRUE);CHECK(bugu_private_same_id(&final_id,&payload_id)&&!bugu_private_same_id(&final_id,&outer_id));CHECK(exact_tree(final,L"nested",TRUE));HANDLE fn=open_private(final,L"nested",TRUE);BuguPrivateIdentity fn_id=inspect(fn,TRUE);CHECK(bugu_private_same_id(&fn_id,&nested_id)&&exact_tree(fn,L"bytes.bin",FALSE));HANDLE ff=open_private(fn,L"bytes.bin",FALSE);BuguPrivateIdentity ff_id=inspect(ff,FALSE);CHECK(bugu_private_same_id(&ff_id,&file_id)&&exact(ff,bytes,sizeof(bytes)));record_id("payload-final",final_id);record_id("nested-final",fn_id);record_id("file-final",ff_id);printf("OBSERVE absent=%u present=%u exact_bytes=%zu\n",ob.absent,ob.present,sizeof(bytes));pass("same-volume-payload-identity-private-atomic-visibility");close_h(ff);close_h(fn);close_h(final);ensure_leaf_missing(outer,L"payload",TRUE);BuguPrivateIdentity outer_after=inspect(outer,TRUE);CHECK(bugu_private_same_id(&outer_id,&outer_after));record_id("outer-after",outer_after);close_h(payload);
    HANDLE existing=create(root,L"existing",TRUE),old=create(existing,L"old.bin",FALSE);BuguPrivateIdentity ex_id=inspect(existing,TRUE),old_id=inspect(old,FALSE);write_bytes(old,old_bytes,sizeof(old_bytes));close_h(old);close_h(existing);
    HANDLE second=movable(outer,L"payload-second"),second_file=create(second,L"new.bin",FALSE);BuguPrivateIdentity second_id=inspect(second,TRUE);write_bytes(second_file,bytes,sizeof(bytes));close_h(second_file);
    CHECK(bugu_private_publish(&policy,second,&second_id,root,L"existing",&published)==BUGU_PRIVATE_REJECTED);DWORD collision=GetLastError();CHECK(collision==ERROR_ALREADY_EXISTS||collision==ERROR_FILE_EXISTS);printf("COLLISION win32=%lu\n",(unsigned long)collision);
    existing=open_private(root,L"existing",TRUE);BuguPrivateIdentity after_ex=inspect(existing,TRUE);CHECK(bugu_private_same_id(&ex_id,&after_ex)&&exact_tree(existing,L"old.bin",FALSE));old=open_private(existing,L"old.bin",FALSE);BuguPrivateIdentity after_old=inspect(old,FALSE);CHECK(bugu_private_same_id(&old_id,&after_old)&&exact(old,old_bytes,sizeof(old_bytes)));record_id("existing-before",ex_id);record_id("existing-after",after_ex);record_id("existing-file-before",old_id);record_id("existing-file-after",after_old);close_h(old);close_h(existing);HANDLE still=open_private(outer,L"payload-second",TRUE);BuguPrivateIdentity still_id=inspect(still,TRUE);CHECK(bugu_private_same_id(&second_id,&still_id));sample=open_private(still,L"new.bin",FALSE);CHECK(exact(sample,bytes,sizeof(bytes)));close_h(sample);close_h(still);pass("no-clobber-existing-identity-and-bytes");
    HANDLE existing_file=create(root,L"existing-file.bin",FALSE);BuguPrivateIdentity ef_id=inspect(existing_file,FALSE);write_bytes(existing_file,old_bytes,sizeof(old_bytes));close_h(existing_file);
    CHECK(bugu_private_publish(&policy,second,&second_id,root,L"existing-file.bin",&published)==BUGU_PRIVATE_REJECTED);
    existing_file=open_private(root,L"existing-file.bin",FALSE);BuguPrivateIdentity ef_after=inspect(existing_file,FALSE);CHECK(bugu_private_same_id(&ef_id,&ef_after)&&exact(existing_file,old_bytes,sizeof(old_bytes)));record_id("existing-leaf-file-before",ef_id);record_id("existing-leaf-file-after",ef_after);close_h(existing_file);pass("no-clobber-file-destination");
    BuguPrivateIdentity wrong=second_id;wrong.id.FileId.Identifier[0]^=1;CHECK(bugu_private_publish(&policy,second,&wrong,root,L"identity-mismatch",&published)==BUGU_PRIVATE_REJECTED);ensure_leaf_missing(root,L"identity-mismatch",TRUE);pass("wrong-payload-id-rejected-before-rename");close_h(second);
    const wchar_t *invalid[]={L"",L".",L"..",L"a\\b",L"a/b",L"a:stream",L"C:\\escape",L"NUL.txt",L"CONOUT$.txt",L"CON .txt",L"trailing.",L"trailing ",L"LPT1"};
    for(unsigned i=0;i<sizeof(invalid)/sizeof(invalid[0]);++i){CHECK(!bugu_private_component(invalid[i]));CHECK(bugu_private_create(&policy,root,invalid[i],TRUE)==INVALID_HANDLE_VALUE);}pass("invalid-components-traversal-ads-device");
    wchar_t rootpath[32768],weak[32768],link[32768],target[32768],hard[32768],missing[32768];join(rootpath,32768,argv[1],L"private fixture");join(weak,32768,rootpath,L"weak");make_weak(weak);HANDLE weakh=plain_open(weak,TRUE);CHECK(bugu_private_ordinary(weakh,TRUE,NULL)&&!bugu_private_inspect(&policy,weakh,TRUE,NULL));CHECK(bugu_private_create(&policy,weakh,L"must-not-create",TRUE)==INVALID_HANDLE_VALUE);close_h(weakh);CHECK(bugu_private_open(&policy,root,L"weak",TRUE)==INVALID_HANDLE_VALUE);pass("wider-dacl-rejected");
    BuguPrivatePolicy wrong_owner=policy;DWORD size=sizeof(wrong_owner.owner.bytes);CHECK(CreateWellKnownSid(WinLocalSystemSid,NULL,wrong_owner.owner.bytes,&size));CHECK(!EqualSid(policy.owner.bytes,wrong_owner.owner.bytes));CHECK(!bugu_private_inspect(&wrong_owner,root,TRUE,NULL));pass("owner-mismatch-rejected");
    join(link,32768,rootpath,L"linked directory");join(target,32768,rootpath,L"published");CHECK(CreateSymbolicLinkW(link,target,SYMBOLIC_LINK_FLAG_DIRECTORY|SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE));CHECK(bugu_private_open(&policy,root,L"linked directory",TRUE)==INVALID_HANDLE_VALUE);CHECK(bugu_private_create(&policy,root,L"linked directory",TRUE)==INVALID_HANDLE_VALUE);pass("directory-reparse-rejected");
    join(link,32768,rootpath,L"dangling directory");join(missing,32768,rootpath,L"must-not-create");CHECK(CreateSymbolicLinkW(link,missing,SYMBOLIC_LINK_FLAG_DIRECTORY|SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE));CHECK(bugu_private_create(&policy,root,L"dangling directory",TRUE)==INVALID_HANDLE_VALUE);ensure_leaf_missing(root,L"must-not-create",TRUE);CHECK(bugu_private_open(&policy,root,L"dangling directory",TRUE)==INVALID_HANDLE_VALUE);pass("dangling-link-no-create-through");
    HANDLE ordinary=create(root,L"ordinary.bin",FALSE);write_bytes(ordinary,bytes,sizeof(bytes));close_h(ordinary);join(target,32768,rootpath,L"ordinary.bin");join(link,32768,rootpath,L"linked file");CHECK(CreateSymbolicLinkW(link,target,SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE));CHECK(bugu_private_open(&policy,root,L"linked file",FALSE)==INVALID_HANDLE_VALUE);CHECK(bugu_private_open(&policy,root,L"ordinary.bin",TRUE)==INVALID_HANDLE_VALUE);pass("file-reparse-wrong-type-rejected");
    join(hard,32768,rootpath,L"hard alias.bin");CHECK(CreateHardLinkW(hard,target,NULL));CHECK(bugu_private_open(&policy,root,L"hard alias.bin",FALSE)==INVALID_HANDLE_VALUE&&bugu_private_open(&policy,root,L"ordinary.bin",FALSE)==INVALID_HANDLE_VALUE);HANDLE raw=plain_open(target,FALSE);FILE_STANDARD_INFO si;CHECK(GetFileInformationByHandleEx(raw,FileStandardInfo,&si,sizeof(si))&&si.NumberOfLinks==2&&exact(raw,bytes,sizeof(bytes)));close_h(raw);pass("hardlink-alias-rejected");
    close_h(outer);close_h(root);close_h(base);return 0;
}
