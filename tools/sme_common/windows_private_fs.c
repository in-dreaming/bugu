/* Scoped native Windows private filesystem primitive. Only local NTFS and
 * single relative leaf operations; production Graph save/build remains gated.
 * Microsoft NtCreateFile, NtSetInformationFile/FileRenameInformation, GetSecurityInfo, FILE_ID_INFO.
 */
#define WIN32_LEAN_AND_MEAN
#include "windows_private_fs.h"
#include <winternl.h>
#include <wchar.h>
#include <stddef.h>
#include <string.h>
#ifndef FILE_OPEN_REPARSE_POINT
#define FILE_OPEN_REPARSE_POINT 0x00200000u
#endif
#ifndef FILE_SYNCHRONOUS_IO_NONALERT
#define FILE_SYNCHRONOUS_IO_NONALERT 0x00000020u
#endif
#ifndef FILE_DIRECTORY_FILE
#define FILE_DIRECTORY_FILE 0x00000001u
#endif
#ifndef FILE_NON_DIRECTORY_FILE
#define FILE_NON_DIRECTORY_FILE 0x00000040u
#endif
#ifndef FILE_OPEN
#define FILE_OPEN 1u
#endif
#ifndef FILE_CREATE
#define FILE_CREATE 2u
#endif

BOOL bugu_private_policy_init(BuguPrivatePolicy *p) {
    memset(p,0,sizeof(*p));HANDLE token=NULL;DWORD need=0;BOOL ok=FALSE;
    union { DWORD align; BYTE bytes[4096]; } buffer;
    if(!OpenProcessToken(GetCurrentProcess(),TOKEN_QUERY,&token))return FALSE;
    if(!GetTokenInformation(token,TokenUser,buffer.bytes,sizeof(buffer.bytes),&need))goto done;
    TOKEN_USER *user=(TOKEN_USER *)buffer.bytes;
    if(!IsValidSid(user->User.Sid)||!CopySid(sizeof(p->owner.bytes),p->owner.bytes,user->User.Sid))goto done;
    ACL *acl=(ACL *)p->acl.bytes;
    ok=InitializeAcl(acl,sizeof(p->acl.bytes),ACL_REVISION)&&
       AddAccessAllowedAceEx(acl,ACL_REVISION,0,FILE_ALL_ACCESS,p->owner.bytes)&&
       InitializeSecurityDescriptor(&p->descriptor,SECURITY_DESCRIPTOR_REVISION)&&
       SetSecurityDescriptorOwner(&p->descriptor,p->owner.bytes,FALSE)&&
       SetSecurityDescriptorDacl(&p->descriptor,TRUE,acl,FALSE)&&
       SetSecurityDescriptorControl(&p->descriptor,SE_DACL_PROTECTED,SE_DACL_PROTECTED);
done: CloseHandle(token);return ok;
}
BOOL bugu_private_component(const wchar_t *s) {
    if(!s)return FALSE;size_t n=wcslen(s);if(!n||n>255||s[n-1]==L'.'||s[n-1]==L' '||s[0]==L' ')return FALSE;
    for(size_t i=0;i<n;++i)if(s[i]<32||wcschr(L"\\/:*?\"<>|",s[i]))return FALSE;
    wchar_t base[8]={0};size_t j=0;while(j<n&&s[j]!=L'.'&&j<7){wchar_t c=s[j];base[j]=(c>=L'a'&&c<=L'z')?c-32:c;++j;}
    if(j<7||j==n||s[j]==L'.'){while(j&&base[j-1]==L' ')base[--j]=0;if(!wcscmp(base,L"CON")||!wcscmp(base,L"PRN")||!wcscmp(base,L"AUX")||!wcscmp(base,L"NUL")||!wcscmp(base,L"CONIN$")||!wcscmp(base,L"CONOUT$"))return FALSE;
       if(j==4&&(!wcsncmp(base,L"COM",3)||!wcsncmp(base,L"LPT",3))&&((base[3]>=L'0'&&base[3]<=L'9')||base[3]==0xb9||base[3]==0xb2||base[3]==0xb3))return FALSE;}
    return TRUE;
}
BOOL bugu_private_ordinary(HANDLE h,BOOL directory,BuguPrivateIdentity *out) {
    FILE_ATTRIBUTE_TAG_INFO tag={0}; FILE_STANDARD_INFO standard={0}; FILE_ID_INFO id={0};wchar_t fs[16];
    if(h==NULL||h==INVALID_HANDLE_VALUE||GetFileType(h)!=FILE_TYPE_DISK||
       !GetVolumeInformationByHandleW(h,NULL,0,NULL,NULL,NULL,fs,16)||_wcsicmp(fs,L"NTFS")!=0||
       !GetFileInformationByHandleEx(h,FileAttributeTagInfo,&tag,sizeof(tag))||
       !GetFileInformationByHandleEx(h,FileStandardInfo,&standard,sizeof(standard))||
       !GetFileInformationByHandleEx(h,FileIdInfo,&id,sizeof(id))||
       (tag.FileAttributes&FILE_ATTRIBUTE_REPARSE_POINT)||!!standard.Directory!=!!directory||
       !!(tag.FileAttributes&FILE_ATTRIBUTE_DIRECTORY)!=!!directory||standard.DeletePending||(!directory&&standard.NumberOfLinks!=1)) {
        SetLastError(ERROR_ACCESS_DENIED);return FALSE;
    }
    if(out){out->id=id;out->attributes=tag.FileAttributes;out->links=standard.NumberOfLinks;}return TRUE;
}
BOOL bugu_private_same_id(const BuguPrivateIdentity *a,const BuguPrivateIdentity *b) {
    return a->id.VolumeSerialNumber==b->id.VolumeSerialNumber&&!memcmp(a->id.FileId.Identifier,b->id.FileId.Identifier,sizeof(a->id.FileId.Identifier));
}
BOOL bugu_private_inspect(const BuguPrivatePolicy *p,HANDLE h,BOOL directory,BuguPrivateIdentity *out) {
    BuguPrivateIdentity id; if(!bugu_private_ordinary(h,directory,&id))return FALSE;
    PSID owner=NULL;PACL dacl=NULL;PSECURITY_DESCRIPTOR sd=NULL;
    DWORD error=GetSecurityInfo(h,SE_FILE_OBJECT,OWNER_SECURITY_INFORMATION|DACL_SECURITY_INFORMATION,&owner,NULL,&dacl,NULL,&sd);
    if(error!=ERROR_SUCCESS){SetLastError(error);return FALSE;}
    SECURITY_DESCRIPTOR_CONTROL control=0;DWORD revision=0;void *ace=NULL;BOOL present=FALSE,defaulted=FALSE;PACL actual=NULL;
    BOOL ok=owner&&IsValidSid(owner)&&EqualSid(owner,(PSID)p->owner.bytes)&&dacl&&IsValidAcl(dacl)&&
       GetSecurityDescriptorControl(sd,&control,&revision)&&(control&SE_DACL_PROTECTED)&&
       GetSecurityDescriptorDacl(sd,&present,&actual,&defaulted)&&present&&actual==dacl&&!defaulted&&
       dacl->AceCount==1&&GetAce(dacl,0,&ace);
    if(ok){ACCESS_ALLOWED_ACE *a=ace;ok=a->Header.AceType==ACCESS_ALLOWED_ACE_TYPE&&a->Header.AceFlags==0&&a->Mask==FILE_ALL_ACCESS&&
      a->Header.AceSize>=offsetof(ACCESS_ALLOWED_ACE,SidStart)+GetLengthSid((PSID)p->owner.bytes)&&IsValidSid(&a->SidStart)&&EqualSid(&a->SidStart,(PSID)p->owner.bytes);}
    LocalFree(sd);if(!ok){SetLastError(ERROR_ACCESS_DENIED);return FALSE;}if(out)*out=id;return TRUE;
}
static HANDLE relative(HANDLE parent,const wchar_t *leaf,BOOL create,BOOL directory,BOOL movable,PSECURITY_DESCRIPTOR sd) {
    if(!bugu_private_component(leaf)||!bugu_private_ordinary(parent,TRUE,NULL)){SetLastError(ERROR_INVALID_NAME);return INVALID_HANDLE_VALUE;}
    UNICODE_STRING name;name.Buffer=(PWSTR)leaf;name.Length=(USHORT)(wcslen(leaf)*sizeof(wchar_t));name.MaximumLength=name.Length;
    OBJECT_ATTRIBUTES oa={.Length=sizeof(oa),.RootDirectory=parent,.ObjectName=&name,.Attributes=OBJ_CASE_INSENSITIVE,.SecurityDescriptor=sd,.SecurityQualityOfService=NULL};IO_STATUS_BLOCK io={0};HANDLE h=NULL;
    /* Type-neutral no-follow open; inspect actual acquired attributes before use.
     * Fresh DIRECTORY_FILE/NON_DIRECTORY_FILE create only (no replace). */
    ULONG opts=FILE_OPEN_REPARSE_POINT|FILE_SYNCHRONOUS_IO_NONALERT|(create?(directory?FILE_DIRECTORY_FILE:FILE_NON_DIRECTORY_FILE):0);
    /* The native rename target opens root relatively for FILE_WRITE_DATA.
     * Do not hold a generic FILE_ALL_ACCESS/DELETE-capable parent, which
     * conflicts with that open. Keep denial of delete sharing independent. */
    ACCESS_MASK access=create?(directory?(FILE_TRAVERSE|FILE_READ_ATTRIBUTES|READ_CONTROL|SYNCHRONIZE|(movable?(DELETE|FILE_LIST_DIRECTORY):0)):(FILE_GENERIC_READ|FILE_GENERIC_WRITE|READ_CONTROL)):(FILE_GENERIC_READ|READ_CONTROL|SYNCHRONIZE);
    ULONG share=create?(directory?(FILE_SHARE_READ|FILE_SHARE_WRITE):FILE_SHARE_READ):(FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE);
    NTSTATUS status=NtCreateFile(&h,access,&oa,&io,NULL,FILE_ATTRIBUTE_NORMAL,share,create?FILE_CREATE:FILE_OPEN,opts,NULL,0);
    if(status<0){SetLastError(RtlNtStatusToDosError(status));return INVALID_HANDLE_VALUE;}
    return h;
}
/* Absolute entry is exactly X:\\, not a drive-relative/UNC/device path.
 * A SUBST/alias rooted inside a source directory would hide an ancestor;
 * require the actual volume-GUID root name, not just drive-letter syntax. */
HANDLE bugu_private_open_volume_root(const wchar_t *root) {
    if(!root||wcslen(root)!=3||!((root[0]>=L'A'&&root[0]<=L'Z')||(root[0]>=L'a'&&root[0]<=L'z'))||
       root[1]!=L':'||root[2]!=L'\\'||GetDriveTypeW(root)!=DRIVE_FIXED){SetLastError(ERROR_INVALID_NAME);return INVALID_HANDLE_VALUE;}
    HANDLE h=CreateFileW(root,FILE_TRAVERSE|FILE_READ_ATTRIBUTES|READ_CONTROL|SYNCHRONIZE,
       FILE_SHARE_READ|FILE_SHARE_WRITE,NULL,OPEN_EXISTING,FILE_FLAG_BACKUP_SEMANTICS|FILE_FLAG_OPEN_REPARSE_POINT,NULL);
    if(h==INVALID_HANDLE_VALUE)return h;
    wchar_t name[128];DWORD n=GetFinalPathNameByHandleW(h,name,128,FILE_NAME_NORMALIZED|VOLUME_NAME_GUID);
    const wchar_t prefix[]=L"\\\\?\\Volume{";
    const wchar_t *end=n>0&&n<128?wcsrchr(name,L'}'):NULL;
    if(!bugu_private_ordinary(h,TRUE,NULL)||!end||wcsncmp(name,prefix,wcslen(prefix))||
       n!=wcslen(prefix)+36+2||end!=name+wcslen(prefix)+36||end[1]!=L'\\'||end[2]!=0){CloseHandle(h);SetLastError(ERROR_ACCESS_DENIED);return INVALID_HANDLE_VALUE;}
    return h;
}
static HANDLE open_ordinary_child(HANDLE parent,const wchar_t *leaf,BOOL directory,BOOL immutable_read) {
    if(!bugu_private_component(leaf)||!bugu_private_ordinary(parent,TRUE,NULL))return INVALID_HANDLE_VALUE;
    UNICODE_STRING name;name.Buffer=(PWSTR)leaf;name.Length=(USHORT)(wcslen(leaf)*sizeof(wchar_t));name.MaximumLength=name.Length;
    OBJECT_ATTRIBUTES oa={.Length=sizeof(oa),.RootDirectory=parent,.ObjectName=&name,.Attributes=OBJ_CASE_INSENSITIVE,.SecurityDescriptor=NULL,.SecurityQualityOfService=NULL};
    IO_STATUS_BLOCK io={0};HANDLE h=NULL;
    ACCESS_MASK access=directory?(FILE_TRAVERSE|FILE_READ_ATTRIBUTES|READ_CONTROL|SYNCHRONIZE):FILE_GENERIC_READ;
    NTSTATUS status=NtCreateFile(&h,access,&oa,&io,NULL,FILE_ATTRIBUTE_NORMAL,
       immutable_read?FILE_SHARE_READ:FILE_SHARE_READ|FILE_SHARE_WRITE,FILE_OPEN,FILE_OPEN_REPARSE_POINT|FILE_SYNCHRONOUS_IO_NONALERT,NULL,0);
    if(status<0){SetLastError(RtlNtStatusToDosError(status));return INVALID_HANDLE_VALUE;}
    if(!bugu_private_ordinary(h,directory,NULL)){CloseHandle(h);return INVALID_HANDLE_VALUE;}return h;
}
HANDLE bugu_private_open_ordinary_child(HANDLE parent,const wchar_t *leaf){return open_ordinary_child(parent,leaf,TRUE,FALSE);}
HANDLE bugu_private_open_ordinary_file(HANDLE parent,const wchar_t *leaf){return open_ordinary_child(parent,leaf,FALSE,FALSE);}
HANDLE bugu_private_open_held_read(HANDLE parent,const wchar_t *leaf){return open_ordinary_child(parent,leaf,FALSE,TRUE);}
HANDLE bugu_private_open_monitor_child(HANDLE parent,const wchar_t *leaf,BOOL directory) {
    if(!bugu_private_component(leaf)||!bugu_private_ordinary(parent,TRUE,NULL)){SetLastError(ERROR_ACCESS_DENIED);return INVALID_HANDLE_VALUE;}
    UNICODE_STRING name;name.Buffer=(PWSTR)leaf;name.Length=(USHORT)(wcslen(leaf)*sizeof(wchar_t));name.MaximumLength=name.Length;
    OBJECT_ATTRIBUTES oa={.Length=sizeof(oa),.RootDirectory=parent,.ObjectName=&name,.Attributes=OBJ_CASE_INSENSITIVE,.SecurityDescriptor=NULL,.SecurityQualityOfService=NULL};
    IO_STATUS_BLOCK io={0};HANDLE h=NULL;
    ACCESS_MASK access=FILE_READ_ATTRIBUTES|READ_CONTROL|SYNCHRONIZE|(directory?(FILE_TRAVERSE|FILE_LIST_DIRECTORY):0);
    NTSTATUS status=NtCreateFile(&h,access,&oa,&io,NULL,FILE_ATTRIBUTE_NORMAL,
       FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE,FILE_OPEN,FILE_OPEN_REPARSE_POINT|FILE_SYNCHRONOUS_IO_NONALERT,NULL,0);
    if(status<0){SetLastError(RtlNtStatusToDosError(status));return INVALID_HANDLE_VALUE;}
    if(!bugu_private_ordinary(h,directory,NULL)){CloseHandle(h);SetLastError(ERROR_ACCESS_DENIED);return INVALID_HANDLE_VALUE;}
    return h;
}
static HANDLE private_create_unchecked_parent(const BuguPrivatePolicy *p,HANDLE parent,const wchar_t *leaf,BOOL directory,BOOL movable) {
    HANDLE h=relative(parent,leaf,TRUE,directory,movable,(PSECURITY_DESCRIPTOR)&p->descriptor);
    if(h!=INVALID_HANDLE_VALUE&&!bugu_private_inspect(p,h,directory,NULL)){CloseHandle(h);SetLastError(ERROR_ACCESS_DENIED);return INVALID_HANDLE_VALUE;}return h;
}
HANDLE bugu_private_bootstrap(const BuguPrivatePolicy *p,HANDLE trusted_parent,const wchar_t *leaf) {
    return private_create_unchecked_parent(p,trusted_parent,leaf,TRUE,FALSE);
}
HANDLE bugu_private_create(const BuguPrivatePolicy *p,HANDLE parent,const wchar_t *leaf,BOOL directory) {
    if(!bugu_private_inspect(p,parent,TRUE,NULL))return INVALID_HANDLE_VALUE;
    return private_create_unchecked_parent(p,parent,leaf,directory,FALSE);
}
HANDLE bugu_private_create_payload(const BuguPrivatePolicy *p,HANDLE parent,const wchar_t *leaf) {
    if(!bugu_private_inspect(p,parent,TRUE,NULL))return INVALID_HANDLE_VALUE;
    return private_create_unchecked_parent(p,parent,leaf,TRUE,TRUE);
}
HANDLE bugu_private_open(const BuguPrivatePolicy *p,HANDLE parent,const wchar_t *leaf,BOOL directory) {
    if(!bugu_private_inspect(p,parent,TRUE,NULL))return INVALID_HANDLE_VALUE;
    HANDLE h=relative(parent,leaf,FALSE,directory,FALSE,NULL);
    if(h!=INVALID_HANDLE_VALUE&&!bugu_private_inspect(p,h,directory,NULL)){CloseHandle(h);SetLastError(ERROR_ACCESS_DENIED);return INVALID_HANDLE_VALUE;}return h;
}
BuguPrivatePublish bugu_private_publish(const BuguPrivatePolicy *p,HANDLE payload,const BuguPrivateIdentity *expected,HANDLE parent,const wchar_t *leaf,BuguPrivateIdentity *published) {
    BuguPrivateIdentity src,dst,observed;
    if(!expected||!published||!bugu_private_component(leaf)||!bugu_private_inspect(p,payload,TRUE,&src)||!bugu_private_same_id(&src,expected)||
       !bugu_private_inspect(p,parent,TRUE,&dst)||src.id.VolumeSerialNumber!=dst.id.VolumeSerialNumber||bugu_private_same_id(&src,&dst)) {
        SetLastError(ERROR_ACCESS_DENIED);return BUGU_PRIVATE_REJECTED;
    }
    /* Native RootDirectory contract, rather than Win32 wrapper validation
     * of FILE_RENAME_INFO on this Windows build. Include the full struct
     * plus filename bytes per FILE_RENAME_INFORMATION documentation. */
    union { FILE_RENAME_INFORMATION info; BYTE bytes[sizeof(FILE_RENAME_INFORMATION)+512*sizeof(wchar_t)]; } data={0};
    size_t n=wcslen(leaf)*sizeof(wchar_t); data.info.ReplaceIfExists=FALSE;data.info.RootDirectory=parent;data.info.FileNameLength=(ULONG)n;memcpy(data.info.FileName,leaf,n);
    IO_STATUS_BLOCK io={0};NTSTATUS status=NtSetInformationFile(payload,&io,&data.info,(ULONG)(sizeof(FILE_RENAME_INFORMATION)+n),FileRenameInformation);
    if(status<0){DWORD e=RtlNtStatusToDosError(status);SetLastError(e);return (e==ERROR_ALREADY_EXISTS||e==ERROR_FILE_EXISTS)?BUGU_PRIVATE_REJECTED:BUGU_PRIVATE_UNKNOWN;}
    HANDLE final=bugu_private_open(p,parent,leaf,TRUE);
    if(final==INVALID_HANDLE_VALUE)return BUGU_PRIVATE_UNKNOWN;
    BOOL match=bugu_private_inspect(p,final,TRUE,&observed)&&bugu_private_same_id(&src,&observed);BOOL closed=CloseHandle(final);
    if(!match||!closed)return BUGU_PRIVATE_UNKNOWN;
    *published=observed;return BUGU_PRIVATE_PUBLISHED;
}
