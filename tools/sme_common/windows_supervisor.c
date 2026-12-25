/* Bounded native Win32 process supervisor for an explicitly pinned trusted SME
 * tool. Separate control/terminal pipes; child stdout/stderr never share them.
 * This standalone entry is not yet a Windows Web/publication admission gate.
 * Caller must supply private fresh log paths and trusted absolute executable,
 * cwd and argv. Intermediate directory/DACL TOCTOU qualification remains open.
 */
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <bcrypt.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <wchar.h>
#ifdef BUGU_PRIVATE_SUPERVISOR_V1
#include "windows_private_workspace.h"
#endif
#ifndef PROC_THREAD_ATTRIBUTE_JOB_LIST
#define PROC_THREAD_ATTRIBUTE_JOB_LIST ProcThreadAttributeValue(13, FALSE, TRUE, FALSE)
#endif
#define MAX_CMD 32767u
#define MAX_EXE (128u*1024u*1024u)
#define CLEANUP_MS 5000u
#define TERMINATE_CODE 0xB00u

typedef struct { HANDLE read, write, file; unsigned long long bytes; BOOL eof; } Output;
static BOOL close_ok=TRUE;
static void close_one(HANDLE *p) { if (*p && *p != INVALID_HANDLE_VALUE && !CloseHandle(*p)) close_ok=FALSE; *p=NULL; }
static BOOL drive_absolute(const wchar_t *p) { return p && wcslen(p)>=3 && ((p[0]>=L'A'&&p[0]<=L'Z')||(p[0]>=L'a'&&p[0]<=L'z')) && p[1]==L':' && p[2]==L'\\' && !wcschr(p+2,L':') && !wcschr(p,L'/'); }
static BOOL number(const wchar_t *s, DWORD min, DWORD max, DWORD *out) {
    unsigned long long n=0; if (!*s) return FALSE;
    for (;*s;++s) { if (*s<L'0'||*s>L'9') return FALSE; n=n*10+(unsigned)(*s-L'0'); if (n>max) return FALSE; }
    if (n<min) return FALSE; *out=(DWORD)n; return TRUE;
}
/* Windows CRT quoting rules: double backslashes before quotes and closing quote. */
static BOOL put(wchar_t *cmd, size_t *n, wchar_t c) { if (*n>=MAX_CMD-1) return FALSE; cmd[(*n)++]=c; return TRUE; }
static BOOL argument(wchar_t *cmd, size_t *n, const wchar_t *s) {
    if (*n && !put(cmd,n,L' ')) return FALSE;
    if (!put(cmd,n,L'"')) return FALSE;
    for (;;) {
        size_t slashes=0; while (*s==L'\\') { ++slashes; ++s; }
        size_t count=slashes; if (*s==L'"'||!*s) count*=2;
        for (size_t i=0;i<count;++i) if (!put(cmd,n,L'\\')) return FALSE;
        if (!*s) break;
        if (*s==L'"'&&!put(cmd,n,L'\\')) return FALSE;
        if (!put(cmd,n,*s++)) return FALSE;
    }
    return put(cmd,n,L'"');
}
static BOOL sha_pin(HANDLE file, const wchar_t *expected) {
    if (wcslen(expected)!=64) return FALSE;
    BCRYPT_ALG_HANDLE alg=NULL; BCRYPT_HASH_HANDLE hash=NULL; BOOL good=FALSE;
    unsigned char digest[32], buf[65536]; DWORD read; unsigned long long total=0;
    wchar_t hex[65]; static const wchar_t digits[]=L"0123456789abcdef";
    LARGE_INTEGER size; if (!GetFileSizeEx(file,&size)||size.QuadPart<2||size.QuadPart>MAX_EXE) return FALSE;
    if (BCryptOpenAlgorithmProvider(&alg,BCRYPT_SHA256_ALGORITHM,NULL,0)<0) goto done;
    if (BCryptCreateHash(alg,&hash,NULL,0,NULL,0,0)<0) goto done;
    for (;;) {
        if (!ReadFile(file,buf,sizeof(buf),&read,NULL)) goto done;
        if (!read) break;
        if (!total && (read<2||buf[0]!='M'||buf[1]!='Z')) goto done;
        total+=read; if (total>MAX_EXE||BCryptHashData(hash,buf,read,0)<0) goto done;
    }
    if (total!=(unsigned long long)size.QuadPart||BCryptFinishHash(hash,digest,sizeof(digest),0)<0) goto done;
    for (unsigned i=0;i<32;++i) { hex[i*2]=digits[digest[i]>>4]; hex[i*2+1]=digits[digest[i]&15]; } hex[64]=0;
    good=wcscmp(hex,expected)==0;
done:
    if (hash) BCryptDestroyHash(hash); if (alg) BCryptCloseAlgorithmProvider(alg,0); return good;
}
#ifndef BUGU_PRIVATE_SUPERVISOR_V1
static BOOL ordinary_file(HANDLE h) {
    FILE_ATTRIBUTE_TAG_INFO tag;
    return GetFileType(h)==FILE_TYPE_DISK && GetFileInformationByHandleEx(h,FileAttributeTagInfo,&tag,sizeof(tag)) && !(tag.FileAttributes&(FILE_ATTRIBUTE_DIRECTORY|FILE_ATTRIBUTE_REPARSE_POINT));
}
static BOOL create_output(Output *o,const wchar_t *path,SECURITY_ATTRIBUTES *sa) {
    o->file=CreateFileW(path,GENERIC_WRITE,FILE_SHARE_READ,NULL,CREATE_NEW,FILE_ATTRIBUTE_NORMAL|FILE_FLAG_OPEN_REPARSE_POINT,NULL);
    if (o->file==INVALID_HANDLE_VALUE||!ordinary_file(o->file)) return FALSE;
    return CreatePipe(&o->read,&o->write,sa,0)&&SetHandleInformation(o->read,HANDLE_FLAG_INHERIT,0);
}
#else
static BOOL create_private_output(Output *o,const BuguPrivatePolicy *policy,HANDLE cwd,const wchar_t *name,SECURITY_ATTRIBUTES *sa) {
    o->file=bugu_private_create(policy,cwd,name,FALSE);
    if(o->file==INVALID_HANDLE_VALUE)return FALSE;
    return CreatePipe(&o->read,&o->write,sa,0)&&SetHandleInformation(o->read,HANDLE_FLAG_INHERIT,0);
}
static BOOL label_valid(const wchar_t *s) {
    size_t n=wcslen(s);
    if(n==0||n>64)return FALSE;
    for(size_t i=0;i<n;++i){wchar_t c=s[i];if(!((c>=L'A'&&c<=L'Z')||(c>=L'a'&&c<=L'z')||(c>=L'0'&&c<=L'9')||c==L'-'||c==L'_'))return FALSE;}
    return TRUE;
}
static int provision(int argc,wchar_t **argv) {
    BuguPrivatePolicy policy;
    BuguWorkspaceChain parent={0};
    BuguPrivateIdentity id;
    HANDLE h=INVALID_HANDLE_VALUE;
    wchar_t leaf[256],identity[BUGU_ID_CHARS];
    BOOL ok=FALSE;
    if(!bugu_private_policy_init(&policy))goto done;
    if(argc==3&&!wcscmp(argv[1],L"--provision-root")){
        if(!bugu_workspace_parent(&parent,argv[2],leaf))goto done;
        h=bugu_private_bootstrap(&policy,bugu_workspace_leaf(&parent),leaf);
    }else if(argc==5&&!wcscmp(argv[1],L"--provision-child")){
        if(!bugu_workspace_chain(&parent,argv[2])||!bugu_workspace_matches(&parent,argv[3])||
           !bugu_private_inspect(&policy,bugu_workspace_leaf(&parent),TRUE,NULL)||!bugu_private_component(argv[4]))goto done;
        h=bugu_private_create(&policy,bugu_workspace_leaf(&parent),argv[4],TRUE);
    }else goto done;
    if(h==INVALID_HANDLE_VALUE||!bugu_private_inspect(&policy,h,TRUE,&id)||!bugu_workspace_check(&parent))goto done;
    ok=bugu_workspace_identity(&id,identity);
done:
    if(h!=INVALID_HANDLE_VALUE&&!CloseHandle(h))ok=FALSE;
    if(!bugu_workspace_close(&parent))ok=FALSE;
    if(!ok)return 2; // reservation may exist; never adopt or retry by name
    printf("{\"schema\":\"bugu.sme.windows-private-workspace/v1\",\"status\":\"created\",\"identity\":\"%ls\"}\n",identity);
    return fflush(stdout)==0?0:2;
}
static int workspace_probe(int argc,wchar_t **argv) {
    BuguPrivatePolicy policy;
    BuguWorkspaceChain root={0};
    BuguWorkspaceScanInfo info={"admission",0,0,0,0};
    BuguWorkspaceScan result=BUGU_SCAN_UNSAFE;DWORD cap=0;
    if(argc==5&&number(argv[4],1,256u*1024u*1024u,&cap)&&bugu_private_policy_init(&policy)&&
       bugu_workspace_chain(&root,argv[2])&&bugu_workspace_matches(&root,argv[3]))
        result=bugu_workspace_scan(&policy,&root,cap,&info);
    if(!bugu_workspace_close(&root)){result=BUGU_SCAN_UNSAFE;info.stage="chain_close";}
    printf("{\"schema\":\"bugu.sme.windows-private-workspace-probe/v1\",\"result\":%u,\"stage\":\"%s\",\"error\":%lu,\"depth\":%u,\"entries\":%u,\"bytes\":%llu}\n",(unsigned)result,info.stage,(unsigned long)info.error,info.depth,info.entries,info.bytes);
    return fflush(stdout)==0&&result==BUGU_SCAN_OK?0:2;
}
static BOOL environment(wchar_t *block,size_t cap,const wchar_t *cwd) {
    wchar_t system[4096];UINT n=GetWindowsDirectoryW(system,4096);
    if(!n||n>=4096||system[1]!=L':')return FALSE;
    size_t pos=0;
#define ENV_PAIR(...) do { int used=swprintf(block+pos,cap-pos,__VA_ARGS__);if(used<0||(size_t)used>=cap-pos)return FALSE;pos+=(size_t)used+1; } while(0)
    // Sorted local-only environment. No inherited API credentials, shell or
    // caller-provided PATH; all native binaries are explicit pinned paths.
    ENV_PAIR(L"HOME=%ls",cwd);ENV_PAIR(L"LANG=C");ENV_PAIR(L"LC_ALL=C");
    ENV_PAIR(L"PATH=%ls\\System32;%ls",system,system);
    ENV_PAIR(L"SystemDrive=%lc:",system[0]);ENV_PAIR(L"SystemRoot=%ls",system);
    ENV_PAIR(L"TEMP=%ls",cwd);ENV_PAIR(L"TMP=%ls",cwd);ENV_PAIR(L"TMPDIR=%ls",cwd);
    ENV_PAIR(L"TZ=UTC");ENV_PAIR(L"USERPROFILE=%ls",cwd);ENV_PAIR(L"WINDIR=%ls",system);
#undef ENV_PAIR
    if(pos>=cap)return FALSE;
    block[pos]=0;return TRUE;
}
static const char *scan_reason(BuguWorkspaceScan scan) {
    return scan==BUGU_SCAN_OK?NULL:scan==BUGU_SCAN_LIMIT?"work_limit":"workspace_changed";
}
#endif
static BOOL active(HANDLE job,DWORD *n) { JOBOBJECT_BASIC_ACCOUNTING_INFORMATION a={0}; if (!QueryInformationJobObject(job,JobObjectBasicAccountingInformation,&a,sizeof(a),NULL)) return FALSE; *n=a.ActiveProcesses; return TRUE; }
static const char *control_reason(HANDLE control) {
    DWORD available=0, got=0; char c;
    if (!PeekNamedPipe(control,NULL,0,NULL,&available,NULL)) return GetLastError()==ERROR_BROKEN_PIPE?"control_eof":"control_error";
    if (!available) return NULL;
    if (!ReadFile(control,&c,1,&got,NULL)||got!=1) return "control_error";
    return c=='C'?"cancelled":"invalid_control";
}
/* One nonblocking pipe chunk per pass per stream, shared exact disk cap.
 * Drain/discard excess only during cleanup. No child bytes enter receipt pipe. */
static const char *drain(Output *o,unsigned long long *total,DWORD cap) {
    DWORD available=0,got=0; unsigned char b[8192];
    if (o->eof) return NULL;
    if (!PeekNamedPipe(o->read,NULL,0,NULL,&available,NULL)) {
        if (GetLastError()==ERROR_BROKEN_PIPE) { o->eof=TRUE; return NULL; } return "pipe_error";
    }
    if (!available) return NULL;
    if (!ReadFile(o->read,b,available<sizeof(b)?available:(DWORD)sizeof(b),&got,NULL)||!got) return "pipe_error";
    DWORD keep=(DWORD)((unsigned long long)got<cap-*total?got:cap-*total),written=0;
    if (keep && (!WriteFile(o->file,b,keep,&written,NULL)||written!=keep)) return "log_write_failed";
    o->bytes+=keep; *total+=keep;
    return keep!=got?"log_limit":NULL;
}
static BOOL report(const char *status,const char *reason,DWORD pid,DWORD code,DWORD count,unsigned long long out,unsigned long long err) {
    char msg[512]; int n=snprintf(msg,sizeof(msg),"{\"schema\":\"bugu.sme.windows-supervisor/v1\",\"status\":\"%s\",\"reason\":\"%s\",\"pid\":%lu,\"exitCode\":%lu,\"active\":%lu,\"stdoutBytes\":%llu,\"stderrBytes\":%llu}\n",status,reason,(unsigned long)pid,(unsigned long)code,(unsigned long)count,out,err);
    DWORD written=0; return n>0&&n<(int)sizeof(msg)&&WriteFile(GetStdHandle(STD_OUTPUT_HANDLE),msg,(DWORD)n,&written,NULL)&&written==(DWORD)n;
}
int wmain(int argc,wchar_t **argv) {
    /* timeout, cap, stdout, stderr, cwd, expected SHA256, exe, args... */
    DWORD timeout=0,cap=0,count=0,code=STILL_ACTIVE,pid=0;
    const char *reason="preflight",*status="unknown"; BOOL terminal=FALSE,assigned=FALSE;
    HANDLE control=GetStdHandle(STD_INPUT_HANDLE),pin=NULL,job=NULL,nul=NULL;
    Output out={0},err={0}; PROCESS_INFORMATION pi={0}; STARTUPINFOEXW startup={0};
    SIZE_T attrs_size=0; BOOL attrs_initialized=FALSE; unsigned long long total=0;
    SECURITY_ATTRIBUTES sa={sizeof(sa),NULL,TRUE}; wchar_t cmd[MAX_CMD]; size_t length=0;
    ULONGLONG deadline=0,cleanup_end=0,reaped_at=0; BOOL terminating=FALSE;
#ifdef BUGU_PRIVATE_SUPERVISOR_V1
    BuguWorkspaceChain self_chain={0};
    HANDLE self_pin=INVALID_HANDLE_VALUE;wchar_t self_path[4097],self_leaf[256];
    DWORD self_len=GetModuleFileNameW(NULL,self_path,4097);
    if(argc<4||wcscmp(argv[1],L"--self-sha")||self_len==0||self_len>4096||
       !bugu_workspace_parent(&self_chain,self_path,self_leaf))return 2;
    self_pin=bugu_private_open_held_read(bugu_workspace_leaf(&self_chain),self_leaf);
    if(self_pin==INVALID_HANDLE_VALUE||!sha_pin(self_pin,argv[2])){
        close_one(&self_pin);bugu_workspace_close(&self_chain);return 2;
    }
    argc-=2;argv+=2;
    if(argc>1&&(!wcscmp(argv[1],L"--provision-root")||!wcscmp(argv[1],L"--provision-child")||!wcscmp(argv[1],L"--probe-workspace"))){
        int result=!wcscmp(argv[1],L"--probe-workspace")?workspace_probe(argc,argv):provision(argc,argv);
        close_one(&self_pin);if(!bugu_workspace_close(&self_chain)||!close_ok)return 2;return result;
    }
    BuguPrivatePolicy policy;
    BuguWorkspaceChain root={0},cwd_chain={0},exe_chain={0};
    DWORD work_cap=0;
    wchar_t exe_leaf[256],stdout_name[80],stderr_name[80],env_block[32767];
    ULONGLONG next_scan=0;
    const wchar_t *cwd=NULL,*exe=NULL,*sha=NULL;
    int exe_index=11;
    /* Private build admits no legacy supervisor invocation. Local trusted
     * Node caller only; workRoot/cwd identities are independent capabilities. */
    if(argc<12||wcscmp(argv[1],L"--run-private-v1")||
       !number(argv[2],1,300000,&timeout)||!number(argv[3],1,8u*1024u*1024u,&cap)||
       !number(argv[4],1,256u*1024u*1024u,&work_cap)||!drive_absolute(argv[5])||
       !drive_absolute(argv[7])||!drive_absolute(argv[11])||!label_valid(argv[9])||
       GetFileType(control)!=FILE_TYPE_PIPE||GetFileType(GetStdHandle(STD_OUTPUT_HANDLE))!=FILE_TYPE_PIPE)goto done;
    cwd=argv[7];sha=argv[10];exe=argv[11];
    status="rejected";terminal=TRUE;code=0;
    if(!bugu_private_policy_init(&policy)||!bugu_workspace_chain(&root,argv[5])||
       !bugu_workspace_matches(&root,argv[6])||!bugu_workspace_chain(&cwd_chain,cwd)||
       !bugu_workspace_matches(&cwd_chain,argv[8])||!bugu_workspace_private_child(&policy,&root,&cwd_chain)){
        reason="workspace_rejected";goto done;
    }
    if(!bugu_workspace_parent(&exe_chain,exe,exe_leaf)){reason="pin_rejected";goto done;}
    pin=bugu_private_open_held_read(bugu_workspace_leaf(&exe_chain),exe_leaf);
    if(pin==INVALID_HANDLE_VALUE||!sha_pin(pin,sha)){reason="pin_rejected";goto done;}
    for(int i=exe_index;i<argc;++i)if(!argument(cmd,&length,argv[i])){reason="argv_limit";goto done;}
    cmd[length]=0;
    const char *preflight_scan=scan_reason(bugu_workspace_scan(&policy,&root,work_cap,NULL));
    if(preflight_scan){reason=preflight_scan;goto done;}
    if(!environment(env_block,32767,cwd)){reason="workspace_rejected";goto done;}
    if(swprintf(stdout_name,80,L"%ls.stdout.log",argv[9])<0||swprintf(stderr_name,80,L"%ls.stderr.log",argv[9])<0){reason="argv_limit";goto done;}
    /* From this point failure involving log reservation/spawn is conservative
     * unknown, not a no-child admission receipt. */
    status="unknown";terminal=FALSE;code=STILL_ACTIVE;
    if(!create_private_output(&out,&policy,bugu_workspace_leaf(&cwd_chain),stdout_name,&sa)||
       !create_private_output(&err,&policy,bugu_workspace_leaf(&cwd_chain),stderr_name,&sa)){reason="log_open_failed";goto done;}
#else
    const wchar_t *cwd=NULL,*exe=NULL;
    if (argc<8||!number(argv[1],1,300000,&timeout)||!number(argv[2],1,8u*1024u*1024u,&cap)||
        !drive_absolute(argv[3])||!drive_absolute(argv[4])||!drive_absolute(argv[5])||!drive_absolute(argv[7])||
        GetFileType(control)!=FILE_TYPE_PIPE||GetFileType(GetStdHandle(STD_OUTPUT_HANDLE))!=FILE_TYPE_PIPE) goto done;
    cwd=argv[5];exe=argv[7];
    /* Hold exact leaf across launch, reject final reparse and writes/deletes.
     * Does not establish secure ancestor custody; caller still private-gated. */
    pin=CreateFileW(exe,GENERIC_READ,FILE_SHARE_READ,NULL,OPEN_EXISTING,FILE_FLAG_OPEN_REPARSE_POINT,NULL);
    if (pin==INVALID_HANDLE_VALUE||!ordinary_file(pin)||!sha_pin(pin,argv[6])) { reason="pin_rejected"; goto done; }
    for (int i=7;i<argc;++i) if (!argument(cmd,&length,argv[i])) { reason="argv_limit"; goto done; } cmd[length]=0;
    if (!create_output(&out,argv[3],&sa)||!create_output(&err,argv[4],&sa)) { reason="log_open_failed"; goto done; }
#endif
    nul=CreateFileW(L"NUL",GENERIC_READ,FILE_SHARE_READ|FILE_SHARE_WRITE,&sa,OPEN_EXISTING,0,NULL); if (nul==INVALID_HANDLE_VALUE) goto done;
    job=CreateJobObjectW(NULL,NULL); if (!job) goto done;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits={0}; limits.BasicLimitInformation.LimitFlags=JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!SetInformationJobObject(job,JobObjectExtendedLimitInformation,&limits,sizeof(limits))) goto done;
    startup.StartupInfo.cb=sizeof(startup); startup.StartupInfo.dwFlags=STARTF_USESTDHANDLES;
    startup.StartupInfo.hStdInput=nul; startup.StartupInfo.hStdOutput=out.write; startup.StartupInfo.hStdError=err.write;
    HANDLE inherited[3]={nul,out.write,err.write};
    if (InitializeProcThreadAttributeList(NULL,2,0,&attrs_size)||GetLastError()!=ERROR_INSUFFICIENT_BUFFER||!attrs_size) goto done;
    startup.lpAttributeList=HeapAlloc(GetProcessHeap(),0,attrs_size); if (!startup.lpAttributeList) goto done;
    if (!InitializeProcThreadAttributeList(startup.lpAttributeList,2,0,&attrs_size)) goto done; attrs_initialized=TRUE;
    if (!UpdateProcThreadAttribute(startup.lpAttributeList,0,PROC_THREAD_ATTRIBUTE_JOB_LIST,&job,sizeof(job),NULL,NULL)||
        !UpdateProcThreadAttribute(startup.lpAttributeList,0,PROC_THREAD_ATTRIBUTE_HANDLE_LIST,inherited,sizeof(inherited),NULL,NULL)) goto done;
    const char *ctrl=control_reason(control);
    if (ctrl) { status="interrupted";reason=ctrl;terminal=TRUE;code=0;goto done; }
#ifdef BUGU_PRIVATE_SUPERVISOR_V1
    if (!CreateProcessW(exe,cmd,NULL,NULL,TRUE,CREATE_SUSPENDED|EXTENDED_STARTUPINFO_PRESENT|CREATE_NO_WINDOW|CREATE_UNICODE_ENVIRONMENT,env_block,cwd,&startup.StartupInfo,&pi)) { reason="spawn_failed"; goto done; }
#else
    if (!CreateProcessW(exe,cmd,NULL,NULL,TRUE,CREATE_SUSPENDED|EXTENDED_STARTUPINFO_PRESENT|CREATE_NO_WINDOW,NULL,cwd,&startup.StartupInfo,&pi)) { reason="spawn_failed"; goto done; }
#endif
    pid=pi.dwProcessId; BOOL yes=FALSE;
    if (!IsProcessInJob(pi.hProcess,job,&yes)||!yes) { reason="membership_failed"; TerminateProcess(pi.hProcess,TERMINATE_CODE); WaitForSingleObject(pi.hProcess,CLEANUP_MS); goto done; }
    assigned=TRUE; close_one(&out.write);close_one(&err.write);close_one(&nul);
    if (ResumeThread(pi.hThread)!=1) { reason="resume_failed"; goto done; }
    close_one(&pi.hThread);
#ifndef BUGU_PRIVATE_SUPERVISOR_V1
    close_one(&pin);
#endif
    deadline=GetTickCount64()+timeout;
    for (;;) {
        ctrl=control_reason(control);
        const char *oerr=drain(&out,&total,cap),*eerr=drain(&err,&total,cap);
        ULONGLONG now=GetTickCount64(); DWORD wait=WaitForSingleObject(pi.hProcess,0);
        if (!active(job,&count)||wait==WAIT_FAILED||!close_ok) { reason="observe_failed"; goto done; }
        if (!terminating) {
            const char *cause=ctrl?ctrl:oerr?oerr:eerr?eerr:now>=deadline?"timeout":NULL;
#ifdef BUGU_PRIVATE_SUPERVISOR_V1
            if(!cause&&now>=next_scan) {
                cause=scan_reason(bugu_workspace_scan(&policy,&root,work_cap,NULL));
                next_scan=GetTickCount64()+250;
            }
#endif
            if (wait==WAIT_OBJECT_0&&!reaped_at) reaped_at=now;
            if (!cause&&reaped_at&&count&&now-reaped_at>=100) cause="descendants_remaining";
            if (cause) { reason=cause;terminating=TRUE;cleanup_end=now+CLEANUP_MS;if (!TerminateJobObject(job,TERMINATE_CODE)) { reason="terminate_failed";goto done; } }
        }
        if (wait==WAIT_OBJECT_0&&count==0&&out.eof&&err.eof) {
            if (!GetExitCodeProcess(pi.hProcess,&code)) { reason="exit_query_failed";goto done; }
            if (!FlushFileBuffers(out.file)||!FlushFileBuffers(err.file)) { reason="log_flush_failed";goto done; }
#ifdef BUGU_PRIVATE_SUPERVISOR_V1
            if(!bugu_workspace_matches(&root,argv[6])||!bugu_workspace_matches(&cwd_chain,argv[8])||
               !bugu_workspace_private_child(&policy,&root,&cwd_chain)||!bugu_workspace_check(&exe_chain)){
                reason="workspace_changed";goto done;
            }
            const char *final_scan=scan_reason(bugu_workspace_scan(&policy,&root,work_cap,NULL));
            if(final_scan&&!terminating){reason=final_scan;terminating=TRUE;}
#endif
            status=terminating?"interrupted":"normal";if (!terminating) reason="completed";terminal=TRUE;break;
        }
        if (terminating&&now>=cleanup_end) { reason="cleanup_timeout";goto done; }
        Sleep(5);
    }
done:
    /* On uncertainty, the unnamed job's last-handle close remains the fail-safe;
     * do not report known cleanup merely because close succeeded. */
    if (assigned&&!terminal) TerminateJobObject(job,TERMINATE_CODE);
    close_one(&job);close_one(&pi.hProcess);close_one(&pi.hThread);close_one(&pin);close_one(&nul);
    close_one(&out.write);close_one(&err.write);close_one(&out.read);close_one(&err.read);close_one(&out.file);close_one(&err.file);
#ifdef BUGU_PRIVATE_SUPERVISOR_V1
    close_one(&self_pin);
    if(!bugu_workspace_close(&self_chain))close_ok=FALSE;
    if(!bugu_workspace_close(&exe_chain))close_ok=FALSE;
    if(!bugu_workspace_close(&cwd_chain))close_ok=FALSE;
    if(!bugu_workspace_close(&root))close_ok=FALSE;
#endif
    if (attrs_initialized) DeleteProcThreadAttributeList(startup.lpAttributeList);
    if (startup.lpAttributeList) HeapFree(GetProcessHeap(),0,startup.lpAttributeList);
    if (!close_ok) { status="unknown";reason="handle_close_failed";terminal=FALSE; }
    return report(status,reason,pid,code,count,out.bytes,err.bytes)&&terminal?0:2;
}
