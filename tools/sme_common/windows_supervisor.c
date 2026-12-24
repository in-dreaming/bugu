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
static BOOL drive_absolute(const wchar_t *p) { return p && ((p[0]>=L'A'&&p[0]<=L'Z')||(p[0]>=L'a'&&p[0]<=L'z')) && p[1]==L':' && p[2]==L'\\' && !wcschr(p+2,L':') && !wcschr(p,L'/'); }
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
static BOOL ordinary_file(HANDLE h) {
    FILE_ATTRIBUTE_TAG_INFO tag;
    return GetFileType(h)==FILE_TYPE_DISK && GetFileInformationByHandleEx(h,FileAttributeTagInfo,&tag,sizeof(tag)) && !(tag.FileAttributes&(FILE_ATTRIBUTE_DIRECTORY|FILE_ATTRIBUTE_REPARSE_POINT));
}
static BOOL create_output(Output *o,const wchar_t *path,SECURITY_ATTRIBUTES *sa) {
    o->file=CreateFileW(path,GENERIC_WRITE,FILE_SHARE_READ,NULL,CREATE_NEW,FILE_ATTRIBUTE_NORMAL|FILE_FLAG_OPEN_REPARSE_POINT,NULL);
    if (o->file==INVALID_HANDLE_VALUE||!ordinary_file(o->file)) return FALSE;
    return CreatePipe(&o->read,&o->write,sa,0)&&SetHandleInformation(o->read,HANDLE_FLAG_INHERIT,0);
}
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
    if (argc<8||!number(argv[1],1,300000,&timeout)||!number(argv[2],1,8u*1024u*1024u,&cap)||
        !drive_absolute(argv[3])||!drive_absolute(argv[4])||!drive_absolute(argv[5])||!drive_absolute(argv[7])||
        GetFileType(control)!=FILE_TYPE_PIPE||GetFileType(GetStdHandle(STD_OUTPUT_HANDLE))!=FILE_TYPE_PIPE) goto done;
    /* Hold exact leaf across launch, reject final reparse and writes/deletes.
     * Does not establish secure ancestor custody; caller still private-gated. */
    pin=CreateFileW(argv[7],GENERIC_READ,FILE_SHARE_READ,NULL,OPEN_EXISTING,FILE_FLAG_OPEN_REPARSE_POINT,NULL);
    if (pin==INVALID_HANDLE_VALUE||!ordinary_file(pin)||!sha_pin(pin,argv[6])) { reason="pin_rejected"; goto done; }
    for (int i=7;i<argc;++i) if (!argument(cmd,&length,argv[i])) { reason="argv_limit"; goto done; } cmd[length]=0;
    if (!create_output(&out,argv[3],&sa)||!create_output(&err,argv[4],&sa)) { reason="log_open_failed"; goto done; }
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
    if (!CreateProcessW(argv[7],cmd,NULL,NULL,TRUE,CREATE_SUSPENDED|EXTENDED_STARTUPINFO_PRESENT|CREATE_NO_WINDOW,NULL,argv[5],&startup.StartupInfo,&pi)) { reason="spawn_failed"; goto done; }
    pid=pi.dwProcessId; BOOL yes=FALSE;
    if (!IsProcessInJob(pi.hProcess,job,&yes)||!yes) { reason="membership_failed"; TerminateProcess(pi.hProcess,TERMINATE_CODE); WaitForSingleObject(pi.hProcess,CLEANUP_MS); goto done; }
    assigned=TRUE; close_one(&out.write);close_one(&err.write);close_one(&nul);
    if (ResumeThread(pi.hThread)!=1) { reason="resume_failed"; goto done; }
    close_one(&pi.hThread); close_one(&pin); deadline=GetTickCount64()+timeout;
    for (;;) {
        ctrl=control_reason(control);
        const char *oerr=drain(&out,&total,cap),*eerr=drain(&err,&total,cap);
        ULONGLONG now=GetTickCount64(); DWORD wait=WaitForSingleObject(pi.hProcess,0);
        if (!active(job,&count)||wait==WAIT_FAILED||!close_ok) { reason="observe_failed"; goto done; }
        if (!terminating) {
            const char *cause=ctrl?ctrl:oerr?oerr:eerr?eerr:now>=deadline?"timeout":NULL;
            if (wait==WAIT_OBJECT_0&&!reaped_at) reaped_at=now;
            if (!cause&&reaped_at&&count&&now-reaped_at>=100) cause="descendants_remaining";
            if (cause) { reason=cause;terminating=TRUE;cleanup_end=now+CLEANUP_MS;if (!TerminateJobObject(job,TERMINATE_CODE)) { reason="terminate_failed";goto done; } }
        }
        if (wait==WAIT_OBJECT_0&&count==0&&out.eof&&err.eof) {
            if (!GetExitCodeProcess(pi.hProcess,&code)) { reason="exit_query_failed";goto done; }
            if (!FlushFileBuffers(out.file)||!FlushFileBuffers(err.file)) { reason="log_flush_failed";goto done; }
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
    if (attrs_initialized) DeleteProcThreadAttributeList(startup.lpAttributeList);
    if (startup.lpAttributeList) HeapFree(GetProcessHeap(),0,startup.lpAttributeList);
    if (!close_ok) { status="unknown";reason="handle_close_failed";terminal=FALSE; }
    return report(status,reason,pid,code,count,out.bytes,err.bytes)&&terminal?0:2;
}
